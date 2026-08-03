# Windows power plan on DUALEPYC — measured 2026-08-02

**Result: leave it on Balanced. High Performance is 8.6% SLOWER for decode.**

This reverses the intuition, and it reversed my own initial claim — see the correction
at the bottom, which is the more useful part of this document.

## The measurement that counts

Three **interleaved** Balanced/HighPerformance pairs, 5 repetitions each, gpt-oss-120b,
decode at 16 threads and prefill at 64. Interleaving matters: CPU temperature drifted
upward across the session (45→57 °C) and page-cache state changes as runs accumulate, so
a sequential A-then-B design confounds the plan with time.

| Mode | Runs | Decode mean | Decode range | Prefill mean |
|---|---|---|---|---|
| **Balanced** | 3 | **7.80 tok/s** | 7.72 – 7.90 | 109.82 tok/s |
| High Performance | 3 | 7.13 tok/s | 6.91 – 7.30 | 111.18 tok/s |

**Decode: Balanced +8.6%. Prefill: High Performance +1.2%.** Both differences have
non-overlapping ranges across the three pairs, so both are real — but decode is the
metric that matters for interactive use, and its effect is 7× larger.

## Why Balanced wins

The EPYC 7F52 is a 240 W-per-socket part. Decode uses **16 of 64 threads**, so most of
the machine is idle.

- Under **Balanced**, `CPMINCORES = 10%` lets Windows park idle cores and
  `PROCTHROTTLEMIN = 5%` drops their clocks. Idle clocks sit at 2517 MHz.
- Under **High Performance**, `CPMINCORES = 100%` and `PROCTHROTTLEMIN = 100%` pin all 64
  threads at 3500 MHz whether they are working or not.

Keeping ~48 idle cores clocked at full speed burns package power budget that the working
cores would otherwise get as boost headroom. Measured temperatures agree: High
Performance ran consistently hotter (51/57 °C vs 48/52 °C) for *less* decode throughput.

Prefill flips the sign, consistently with this explanation — it uses all 64 threads, so
nothing is idle, nothing is parked, and High Performance's marginal edge comes from not
having to ramp clocks at the start of each batch.

**Note `PROCTHROTTLEMAX` is 100% on both plans** — the old 70% cap from the power-limited
era is long gone. That is unrelated to plan choice and should stay at 100.

## ⚠ Correction — I got this wrong twice before getting it right

This is worth recording because the failure mode is generic.

1. **First claim: "High Performance is a free +12% decode win."** Based on one Balanced
   run (7.21) versus one High Performance run (8.06). I reported it as a finding.
2. **Then MaxPerf measured 7.33 — with settings *identical* to High Performance's 8.06.**
   Two runs of the same configuration differing by ~10% meant the entire "+12%" was
   inside the noise floor. (Incidentally: the High Performance plan already sets
   `CPMINCORES=100`, so the "MaxPerf" tier I invented was a no-op.)
3. **Properly interleaved, the true effect is −8.6% — the opposite direction.**

The lesson: **on this box, single-pair A/B comparisons of anything under ~10% are
worthless.** Run-to-run variance for decode is roughly that large, driven by page-cache
state and thermal drift. Interleave configurations and repeat, or don't make the claim.

Ironically, the correct explanation was already written into `Compare-PowerModes.ps1`'s
own header comment as the counter-hypothesis — "forcing 48 idle cores to stay clocked up
could steal package power" — and I discounted it in favour of the parking story before
the data came in.

## Reproducing

```
tools\Compare-PowerModes.ps1 -Modes Balanced,HighPerformance,Balanced,HighPerformance -Reps 5
```

Repeat the mode names to interleave. `tools\Set-NodePowerMode.ps1 -Mode Report` shows
current state; it also unhides the normally-hidden core-parking attributes
(`CPMINCORES`, `CPMAXCORES`, `PERFBOOSTMODE`) so they can be inspected at all.

Node was restored to **Balanced** after testing.
