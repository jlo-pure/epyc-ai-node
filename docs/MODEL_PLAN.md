# What to run on DUALEPYC — plan and measured results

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
| Qwen3-Next-80B-A3B | 3.0 B | *testing* | *testing* | *testing* | see below |

Thread counts differ by phase and this is the highest-value free tuning available:
**decode peaks low** (8 threads for the 20b — exactly one NUMA node; 16 for the 120b),
**prefill wants all 64**. `llama-server` takes them separately:

```bash
llama-server -m <model> --threads 16 --threads-batch 64 --host 0.0.0.0 --port 8080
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

## Qwen3-Next-80B-A3B — in progress

**Why it's the best remaining lever.** 3.0 B active vs the 120b's 5.1 B. Interpolating
from the two measured points (3.6 B → 14.6 tok/s, 5.1 B → 8.14 tok/s) predicts roughly
**12–16 tok/s**, about 2× the 120b.

**Memory may matter more than speed.** Q4_K_M is ~48 GB; applying the ~1.96× inflation
actually observed on the 120b (59 GB file → 115.6 GB resident) lands near **~90 GB**,
leaving 35–40 GB free instead of 6 GB. That would finally permit a much larger context,
or a real test of the two-instance-per-socket idea. Its **hybrid attention** (Gated
DeltaNet linear attention with periodic full attention) also means KV grows far more
slowly with context.

**The risk is that same hybrid architecture.** llama.cpp's linear-attention CPU kernels
are newer and less exercised — exactly where this box is weakest. Support is confirmed
present (`qwen3next` arch and `ggml_gated_delta_net` are both in the binaries), but
*present* is not *well-vectorized for AVX2*. If that path falls back to scalar it could
land well under prediction. There is no cheap probe — the family is 80B-A3B only — so
it's a 48 GB download to find out.

**Instruct, not Thinking.** At ~12 tok/s a model emitting 2000 reasoning tokens costs
~3 minutes before the first word of the actual answer. Reasoning tokens are far more
expensive here than on a GPU.

**This only measures speed.** gpt-oss-120b is notably strong at agentic tool-calling,
which is what OpenClaw leans on hardest. Keep both on disk and compare on real tasks
rather than assuming the faster model wins.

## Not worth trying

| Model | Why not |
|---|---|
| Qwen3-235B-A22B | 22 B active → ~2 tok/s, and won't fit |
| Llama-4-Scout | 17 B active → ~3 tok/s |
| Llama-3.3-70B (dense) | ~2–4 tok/s; dense is the wrong shape entirely |
| Anything under ~15 GB | the 4080 does it several times faster |
