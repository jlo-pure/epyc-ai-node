# llama-bench on DUALEPYC — gpt-oss-20b, measured 2026-08-02

Real inference numbers, replacing the derived estimates. Engine: llama.cpp **b10235**
(build 221f0f635), CPU backend, auto-selected `ggml-cpu-haswell.dll` — the AVX2 path,
correct for Zen2. Model: `gpt-oss-20b-MXFP4.gguf`, 11.27 GiB, 20.91 B total params
(~3.6 B active).

Node stayed well inside limits throughout: CPU peaked 68 °C, VR_DIMM 62 °C, DIMM 52 °C
against abort thresholds of 80/95/78 °C. No WHEA, no throttling observed.

## Thread ramp

| Threads | pp512 (prefill) | tg128 (decode) |
|---|---|---|
| 16 | 65.2 tok/s | 13.15 tok/s |
| 32 | 107.1 tok/s | 11.16 tok/s |
| 48 | 136.2 tok/s | 10.88 tok/s |
| 64 | **151.5 tok/s** | 10.83 tok/s |

## Decode sweep — the peak is at 8 threads, which is exactly one NUMA node

| Threads | 2 | 4 | 6 | **8** | 12 | 16 | 20 | 24 | 32 |
|---|---|---|---|---|---|---|---|---|---|
| tg128 tok/s | 7.70 | 11.70 | 13.91 | **14.59** | 13.64 | 13.08 | 12.25 | 11.65 | 10.96 |

A clean inverted-U peaking at **8 threads = 14.59 tok/s**. This box has **8 logical
processors per NUMA node**, so the decode optimum lands precisely at "one NUMA node's
worth of threads". Beyond that, every added thread pulls weights across the fabric and
costs more than the extra core contributes.

Explicit CPU pinning confirms the mechanism:

| Configuration | tg128 |
|---|---|
| 8 threads, unpinned | 13.10 ± 0.52 |
| **8 threads pinned to node 0** (`-C 0xFF --cpu-strict 1`) | **14.73 ± 0.93** |
| 16 threads pinned across nodes 0–1 (`-C 0xFFFF`) | 10.60 ± 0.28 |

Confining the work to a single NUMA node is the best single-stream configuration.
Spreading over two nodes costs ~28%. (Run-to-run variance is real here — the unpinned
8-thread figure came out 14.59 in the sweep and 13.10 in this run — so read the pinned
advantage as "worth having", not as a precise 12%.)

**Single-stream decode on this box tops out around 14.5–15 tok/s for a 3.6 B-active
model, using ~8 of its 64 threads.** The other 56 threads contribute nothing to a single
generation stream.

## The central finding: prefill and decode want opposite thread counts

**Prefill scales with cores** (65 → 151 tok/s, 2.3× from 16 → 64 threads). It is
compute-bound, so more cores help.

**Decode gets **worse** with cores** (13.15 → 10.83 tok/s, a 21% *loss* going 16 → 64).
It is memory-bound, and past the point where the memory controllers saturate, extra
threads only add cross-socket coherence traffic and contention. This is the same
NUMA-contention effect the synthetic bandwidth test exposed, now visible in the real
engine.

Implication for deployment: **do not run `llama-server` with a single thread count.**
It takes `--threads` (decode) and `--threads-batch` (prefill) separately, so the correct
configuration for this box is:

```
llama-server --threads 8 --threads-batch 64 --cache-reuse 256
```

Using 64 for both costs ~35% of decode speed; using 8 for both costs ~55% of prefill
speed. This is the highest-value tuning knob found, and it is free.

## `--numa distribute` is a no-op on Windows

At 16 threads: 13.47 tok/s with the flag vs 13.15 without — inside run-to-run noise
(σ ≈ 0.5). llama.cpp's NUMA support is Linux-centric (`libnuma` / `sched_setaffinity`)
and does nothing here.

This matters because the synthetic test showed correct NUMA placement is worth ~3× on
this box. **We are not getting it**, and the flag intended to provide it is inert on
this OS. Back-solving from decode: 13.15 tok/s × ~2.5 GB read/token ≈ **33 GB/s
effective**, roughly half the 61.5 GB/s the machine demonstrably can do. Recovering that
would need one `llama-server` per socket (each affinitised, with its own model copy)
behind a small router — worth trying, but it is a real piece of work, not a flag.

## Prefill vs context length — the OpenClaw question, answered

At **64 threads** (the correct setting for prefill):

| Context | Rate | Time to first token |
|---|---|---|
| pp2048 | 168.3 tok/s | **12 s** |
| pp8192 | 163.6 tok/s | **50 s** |
| pp16384 | 139.6 tok/s | **117 s** |

For comparison, the same scan mistakenly run at 16 threads gave 32 s / 141 s / 345 s —
**2.6–2.9× worse**. That was a harness bug (the stage inherited the *decode* winner,
which is the wrong end of the ramp for prefill); it has been fixed, and the table above
is the real result.

Prefill rate holds up well to 8k and only decays at 16k (168 → 164 → 140 tok/s) as
attention cost starts to bite, so time-to-first-token grows slightly faster than
linearly.

**Verdict: prefill is slower than a GPU but not a dealbreaker.** A cold 16k agentic
context costs ~2 minutes before the first token, 8k costs ~50 s. That is tolerable for
considered work and painful for rapid iteration. Crucially, `llama-server` caches the
prompt prefix, so within a conversation only *new* tokens are prefilled — the 2-minute
figure is the cold-start cost, not a per-turn cost. Keeping `--cache-reuse` on matters
a great deal here.

## Can the other 56 threads be recovered? Only for small models

Since one generation stream saturates at one NUMA node, the obvious move is **8
independent `llama-server` instances, one pinned per node**, behind a small router —
turning 56 idle threads into ~8× the *concurrent* throughput (~115 tok/s aggregate,
still ~14.6 tok/s each). Single-request latency does not improve.

The catch is memory, and it rules this out for the model we actually care about:

- Each instance needs its **own private copy** of the weights. Sharing one `mmap`ed copy
  puts all the pages on whichever node faulted them first, which reinstates exactly the
  cross-node penalty we are trying to escape. Private copies mean `--load-mode none`
  (or `mlock`), not the default `mmap`.
- **gpt-oss-20b**: 11.27 GiB × 8 = ~90 GB. Fits in 128 GB. Viable.
- **gpt-oss-120b**: ~63 GB × 2 = 126 GB. **Only one instance fits.** No aggregate win.

So the fan-out trick works for the small model and not the large one — which is the
opposite of what would be useful, since the large model is the only reason to prefer
this box over the RTX 4080 SUPER.

## What this means for the project

For **gpt-oss-20b** the node delivers **~14.6 tok/s decode and ~140–168 tok/s prefill**.
Decode is well under the 25–45 tok/s I projected from the bandwidth model — that
estimate assumed the engine would reach the full 61.5 GB/s, and it reaches about half.
Prefill turned out *better* than feared.

Extrapolating to the real target, **gpt-oss-120b** (5.1 B active vs 3.6 B):

- **Decode ~9–10 tok/s.** Bytes-per-token scales with active params, so this is a fairly
  safe extrapolation from a measured number.
- **Prefill: genuinely uncertain, and probably much worse than a 1.4× scaling suggests.**
  During batched prefill many tokens route to *different* experts, so a large fraction of
  the full 117 B parameters get touched per batch — prefill on an MoE behaves far closer
  to a dense model of the total size than the active-param count implies. This does not
  extrapolate cleanly and **must be measured**.

So the honest state: decode for the target model is predictable and modest; prefill is
the open risk, and it is the half that decides OpenClaw usability.

## Caveats

- All numbers are single-stream with an otherwise idle box. Concurrent CFD load would
  degrade them badly — both workloads contend for the same memory bandwidth.
- Run-to-run variance on decode is a few percent (the unpinned 8-thread figure came out
  14.59 and 13.10 in two different runs). Treat single-decimal precision as false.
- `-r 2` or `-r 3` repetitions only; these are indicative, not tightly bounded.
- Nothing here tests output quality, only speed.
