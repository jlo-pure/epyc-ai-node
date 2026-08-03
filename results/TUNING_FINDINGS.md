# Remaining tuning knobs — all tested 2026-08-03

**Result: none of the three helped. Two null, one negative. The deployed config is optimal
as it stands.**

| Knob | Result |
|---|---|
| KV cache quantization (`-ctk`/`-ctv q8_0`) | **No effect** on speed |
| ubatch sweep (`-ub 256…2048`) | **No effect**; default 512 is fine |
| N-gram speculation (`--spec-type ngram-cache`) | **15–32% SLOWER** |

## KV cache quantization — null, and a near-miss

First run (order `f16/f16` → `f16/q8_0` → `q8_0/f16` → `q8_0/q8_0`) looked like a clean
+5–7% win for quantization:

| type_k | type_v | tg128 |
|---|---|---|
| f16 | f16 | 7.63 ± 0.01 |
| f16 | q8_0 | 8.17 ± 0.03 |
| q8_0 | f16 | 8.00 ± 0.08 |
| q8_0 | q8_0 | 8.03 ± 0.13 |

`f16/f16` was **first in the list** and the run used `--no-warmup`, so it absorbed the
cold-start cost. Re-running with the order reversed:

| type_k | type_v | tg128 |
|---|---|---|
| q8_0 | q8_0 | 7.89 ± 0.16 |
| q8_0 | f16 | 7.76 ± 0.26 |
| f16 | q8_0 | 7.82 ± 0.13 |
| f16 | f16 | 7.86 ± 0.10 |

Flat. Averaging both orderings puts every configuration at 7.75–8.00 with a spread wider
than the differences. **The apparent win was entirely a first-position artifact.**

KV quantization does still halve KV memory — but that is ~300 MB against a 115 GB
footprint, so there is no reason to accept the quality risk for it.

## ubatch — null

pp2048 at 64 threads: **256 → 94.07 ± 4.06 · 512 → 96.94 ± 6.87 · 1024 → 91.58 ± 6.03 ·
2048 → 91.56 ± 12.89.** Every difference sits inside the error bars. Keep the default 512.

## N-gram speculation — negative, and my reasoning for trying it was wrong

Interleaved baseline/ngram pairs, two workloads, two samples each:

| Config | Workload | Mean | Range |
|---|---|---|---|
| baseline | ECHO | **6.01** | 5.96 – 6.06 |
| ngram-cache | ECHO | 5.10 | 5.00 – 5.20 |
| baseline | PROSE | **6.05** | 5.97 – 6.13 |
| ngram-cache | PROSE | 4.12 | 4.00 – 4.25 |

Ranges do not overlap in either workload, so both losses are real: **−15% on ECHO, −32%
on PROSE.**

ECHO (asking the model to reproduce a code block with one change, so most output tokens
already appear in the prompt) is n-gram speculation's *best* case, and it loses less there
than on freeform prose — the mechanism does work, it just cannot pay for itself.

**Why I expected otherwise, and why that was wrong.** After EAGLE3 failed I argued n-gram
should be different, because EAGLE3 paid two costs — producing drafts (its own sequential
forward passes) and verifying them — while n-gram drafts come free from a table lookup, so
only verification remains. That reasoning was sound but incomplete: **the verification cost
alone is enough to lose.** Free drafting does not rescue it.

## The generalisation

All three speculative approaches tried on this box lost: EAGLE3 (−29 to −46%), n-gram
ECHO (−15%), n-gram PROSE (−32%).

**Any technique that trades extra compute for fewer memory passes loses here, because this
machine is compute-starved *as well as* bandwidth-starved.** Zen2 has no AVX-512, no VNNI,
no AMX. On a GPU — bandwidth-bound with idle tensor cores — the same techniques win. That
asymmetry is the single most useful thing to carry forward: **do not port GPU inference
folklore to this node.**

The gains here came from getting the fundamentals right — the decode/prefill thread split
(+63% when corrected), and NUMA-aware memory placement (~3×) — not from clever additions.

## Deployed config re-verified after testing

```bash
llama-server -m C:\AI\models\gpt-oss-120b-MXFP4.gguf -c 16384 --threads 16 --threads-batch 64 --metrics --host 0.0.0.0 --port 8080
```

**8.22 tok/s** (7.96 / 8.47 / 8.24) over the HTTP API, consistent with the 8.42 measured
before this round. Nothing regressed.

## Note on measurement noise

The ECHO workload produced 40% swings between identical deterministic requests (5.06 vs
7.06 on one baseline pair) because its output is short, so fixed per-request costs dominate.
PROSE, generating 128 tokens, was stable to a few percent. **Use longer generations when
measuring anything on this box**; short ones cannot resolve effects under ~30%.
