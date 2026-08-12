# What to run on DUALEPYC — plan and measured results

> **Deployment update (2026-08-12):** the active quality-first service is
> Qwen3.6-27B Q5_K_M at `C:\AI\models\qwen36-27b-Q5_K_M.gguf`, using 8 decode
> threads, 48 batch threads, a 32k context, one parallel slot, and GTX 1080 Ti auto-fit
> with a 768 MiB reserve. The production-sized smoke selected 25/65 GPU layers and measured
> 2.70 tok/s decode at 8,549 MiB peak VRAM. The former 120B model was intentionally retired
> and deleted. The tables below preserve the earlier comparison history.
> Node AI storage is C:-only; D: is not an allowed model or service location.
>
> Superseded the original estimate-based plan. Everything below marked **measured** is
> from a real run on the node; see `results/` for the raw logs.

## The rule that governs everything

CPU decode is **memory-bandwidth-bound**: `tok/s ≈ effective bandwidth / bytes read per
token`. For a **dense** model that is the whole model; for **MoE** it is only the active
experts. On this box that is the difference between 2 tok/s and 14 tok/s, so **MoE only**.

Measured bandwidth: **61.5 GB/s** (and only with explicit NUMA placement — default
allocation collapses to ~20 GB/s). See [BANDWIDTH_FINDINGS](../results/BANDWIDTH_FINDINGS.md).

Second rule: this box is only worth using for models that **don't fit the AI PC's 16 GB
RTX 4080 SUPER**, which is several times faster on anything that does.

## Measured

| Model | Active | Decode | Prefill @8k | Working set | Verdict |
|---|---|---|---|---|---|
| gpt-oss-20b | 3.6 B | 14.6 tok/s | 163.6 tok/s (50 s) | ~34 GB | fits the 4080 — run it there instead |
| **gpt-oss-120b** | 5.1 B | **8.1 tok/s** | **103.9 tok/s (79 s)** | **~115 GB** | current best for this node |
| Qwen3-Next-80B-A3B | 3.0 B | 7.28 tok/s | 72.7 tok/s (113 s) | n/a | **rejected** — slower on both axes |

Thread counts differ by phase and this is the highest-value free tuning available:
**decode peaks low** (8 threads for the 20b — exactly one NUMA node; 16 for the 120b),
**prefill wants all 64**. `llama-server` takes them separately:

```bash
llama-server -m <model> --threads 16 --threads-batch 64 --host 0.0.0.0 --port 8080   # 16 for the 120b, 8 for the 20b
```

## Settings: tested and rejected

- **EAGLE3 speculative decoding — 29–46% SLOWER.** Speculation needs spare compute to
  make batched verification cheap; Zen2 has no AVX-512/VNNI/AMX and is starved on both
  bandwidth *and* compute. Deeper drafting made it monotonically worse, which is the
  proof. Acceptance itself was healthy (~0.48). See
  [SPECULATIVE_FINDINGS](../results/SPECULATIVE_FINDINGS.md).
- **`--numa distribute` — inert on Windows.** Linux-only code path.
- **`--repack` / `--no-repack` — no effect either way.** MXFP4 tensors appear not to be
  repackable. (This refuted my hypothesis for the 115 GB working set, which remains
  unexplained.)
- **`--cache-reuse` — unsupported for gpt-oss-120b**, logged as disabled at startup.

## Settings still untested

- **N-gram speculation** (`--spec-type ngram-cache` / `ngram-simple`). Not ruled out by
  the EAGLE3 result: n-gram drafts are free to *produce*, so only the verification cost
  applies. Expect a small effect, workload-dependent — good on code edits where output
  echoes input, useless on prose.
- **KV cache quantization** (`-ctk q8_0 -ctv q8_0`) — halves KV memory, matters most
  wherever headroom is thin.
- **`-ub` / `-b` sweep** — CPU prefill is often sensitive to ubatch; cheap to test.
- **CPU pinning** (`-C` / `--cpu-strict`) — worth ~12% on the 20b decode.

## Qwen3-Next-80B-A3B — tested and rejected

Predicted 12–16 tok/s by interpolating active-param count (3.0 B vs the 120b's 5.1 B).
**Measured 7.28 tok/s — slower than the 120b, and ~30% slower on prefill too.**

Its Gated DeltaNet linear attention has much newer, less optimised CPU kernels than the
standard attention path, and AVX2-only hardware gives an under-vectorised kernel nowhere
to hide. Prefill being depressed as well proves it is broad kernel immaturity rather than
one pathological operation.

**The rule that came out of it: interpolate active-params → tok/s freely *within* an
architecture family, never *across* one.** Within gpt-oss the interpolation was nearly
linear. A novel attention mechanism is a step change in kernel maturity, and on this box
that dominates whatever the parameter arithmetic says. **Prefer boring, well-trodden
attention (GQA).**

→ [QWEN3NEXT_FINDINGS](../results/QWEN3NEXT_FINDINGS.md)

## Not worth trying

| Model | Why not |
|---|---|
| Qwen3-235B-A22B | 22 B active → ~2 tok/s, and won't fit |
| Llama-4-Scout | 17 B active → ~3 tok/s |
| Llama-3.3-70B (dense) | ~2–4 tok/s; dense is the wrong shape entirely |
| Anything under ~15 GB | the 4080 does it several times faster |
