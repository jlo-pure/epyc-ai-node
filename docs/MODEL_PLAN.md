# What to run on DUALEPYC, and what to expect

## The one thing that decides everything: MoE, not dense

CPU decode is **memory-bandwidth-bound**. Tokens per second is approximately:

```
tok/s  ≈  effective_memory_bandwidth  /  bytes_read_per_token
```

For a **dense** model, `bytes_read_per_token` = the whole model. For a **Mixture-of-
Experts** model, it is only the *active* experts — typically 5–15% of the weights.
On a 128 GB / ~150 GB/s box with no GPU, that difference is the difference between
2 tok/s and 30 tok/s.

**So: MoE models only, for anything interactive.** Dense 70B is a batch-job curiosity
here, not a chat model.

## The other thing: this box is not the fastest option for small models

The AI PC already has an **RTX 4080 SUPER (16 GB)**. Anything that fits in ~15 GB of
VRAM will run several times faster there than on the EPYC. The EPYC's unique value is
**models too large for 16 GB of VRAM** — that is the whole point of pointing OpenClaw
at it.

Concretely: don't move your 8B/14B/30B-class work to the EPYC. Move the **100B+ MoE**
work there, which the 4080 simply cannot hold.

## Shortlist

Sizes are approximate GGUF/MXFP4 on-disk. Throughput is **estimated** from the
bandwidth model above, now anchored on the **measured 61.5 GB/s floor** (2026-08-02,
see [../results/BANDWIDTH_FINDINGS.md](../results/BANDWIDTH_FINDINGS.md)) with ~100 GB/s
as the optimistic case for tuned AVX2 kernels. The bandwidth is real; the **token rates
below are still derived, not observed** — they need `llama-bench` to confirm.

### Tier 1 — the flagship for this box

| Model | Total / active | Quant | Size | Est. decode | Notes |
|---|---|---|---|---|---|
| **gpt-oss-120b** | 117B / 5.1B | MXFP4 (native) | **~63 GB** | **~15–25 tok/s** | Ships natively at 4-bit; fits 128 GB with room for KV cache. Strong reasoning + tool use. **Primary candidate.** |

This is the model that justifies the project. It cannot run on the 4080, it fits here
comfortably, and only ~5B params are active per token so it stays interactive.

### Tier 2 — fast daily driver / fallback

| Model | Total / active | Quant | Size | Est. decode | Notes |
|---|---|---|---|---|---|
| **Qwen3-30B-A3B** (or **Qwen3-Coder-30B-A3B**) | 30B / 3.3B | Q4_K_M | ~18 GB | **~20–40 tok/s** | Fastest good option. But it also fits the 4080 — use as a *speed baseline*, not the target. |
| **gpt-oss-20b** | 21B / 3.6B | MXFP4 | ~12 GB | **~25–45 tok/s** | Smallest sane MoE; good for smoke-testing the whole pipeline first. |

### Tier 3 — stretch, only if Tier 1 goes well

| Model | Total / active | Quant | Size | Est. decode | Notes |
|---|---|---|---|---|---|
| **Qwen3-235B-A22B** | 235B / 22B | Q3_K_M | ~100–110 GB | **~8–12 tok/s** | Fits, but *barely* — leaves ~20 GB for KV + OS. 22B active makes it 4× slower per token than gpt-oss-120b. High risk, try last. |
| **Llama-4-Scout** | 109B / 17B | Q4_K_M | ~60 GB | **~8–14 tok/s** | Fits fine; 17B active is the cost. Alternative to 235B. |

### Tier 4 — dense, for a reference point only

| Model | Quant | Size | Est. decode | Verdict |
|---|---|---|---|---|
| Llama-3.3-70B | Q4_K_M | ~42 GB | **~2–4 tok/s** | Too slow to chat with. Run once to publish an honest dense-vs-MoE number. |

## ⚠ The real limitation: prefill, not decode

Decode (generating tokens) is bandwidth-bound and this box is fine at it.
**Prefill** (ingesting your prompt) is *compute*-bound, and Zen2 is weak there:
AVX2 + FMA only, **no AVX-512, no VNNI, no AMX**. A modern Xeon with AMX is roughly
an order of magnitude faster per core at this specific job.

Expect **tens of tokens/sec of prompt ingestion**, not thousands. Practical impact for
agentic use in OpenClaw, where contexts are large:

- a 2k-token prompt → a few seconds, fine
- a **20k-token** coding context → plausibly **2–8 minutes** before the first token

This is the finding most likely to kill the use case, so **measure prefill first**, not
decode. Mitigations if it hurts: enable prompt caching / KV reuse in `llama-server`
(`--cache-reuse`), keep contexts tight, and prefer the smaller-active-param models.

## Engine choice: llama.cpp, not Ollama

Recommend **`llama.cpp` / `llama-server`** on the node rather than Ollama:

- Exposes the **NUMA controls that matter here** (`--numa distribute`) — with 8 NUMA
  nodes, default allocation will scatter weights and cost a large fraction of
  achievable bandwidth. Ollama does not surface this well.
- Explicit thread and thread-batch control (`-t` / `-tb`), needed for the stepped
  thermal ramp.
- Serves an **OpenAI-compatible `/v1`** API directly, which is what OpenClaw wants.
- Plain zip, no installer — much easier to stage onto an **air-gapped** box.

Ollama stays on the **AI PC** (already installed, on 127.0.0.1:11434) for GPU work.

## Benchmark plan

Everything below is a load run on a node governed by the thermal-ramp rule, so it is
sequenced as a ramp and needs an explicit go before each stage.

**Step 0 — bandwidth truth. ✅ DONE 2026-08-02: 61.5 GB/s** across 8 NUMA nodes, and the
discovery that default (non-NUMA-pinned) allocation collapses it to ~20 GB/s. Thermally
a non-event — CPU peaked 42 °C, VR_DIMM 55 °C, far below the abort thresholds.
See [../results/BANDWIDTH_FINDINGS.md](../results/BANDWIDTH_FINDINGS.md).

**Step 1 — pipeline smoke test.** `gpt-oss-20b` (~12 GB). Confirms the runtime, the
API, and the OpenClaw wiring end to end on a model small enough that nothing can go
wrong. Low thermal load.

**Step 2 — the real question.** `gpt-oss-120b` (~63 GB). Measure prefill tok/s and
decode tok/s at 16 / 24 / 32 / 48 / 64 threads, with `--numa distribute` on and off.
This is the decision point for the whole project.

**Step 3 — baselines.** `Qwen3-30B-A3B` (MoE speed ceiling) and `Llama-3.3-70B`
(dense floor), for context.

**Step 4 — stretch.** Only if step 2 is good: `Qwen3-235B-A22B` Q3 or `Llama-4-Scout`.

Throughout, poll BMC Redfish for **`VR_DIMMG1_TEMP` and `DIMMG1_TEMP`** (the real
hotspots for bandwidth-bound load — CPU temp will look deceptively cool) with
back-off thresholds, reusing the pattern already in
`dualepyc_ref\tools\fan_validate_step.ps1`.

## Getting the weights onto an air-gapped box

The node has **no internet** — this is a hard rule, not an obstacle to route around.
Staging path:

1. Download GGUF/MXFP4 weights **on the AI PC** (which has internet).
2. Copy over the cluster link to the node. That link is **1 GbE** (the AI PC's USB
   adapter is the cap), so ~63 GB ≈ **10–15 min** at line rate. Use the existing
   `C$` admin share or SSH/SCP.
3. Nothing is ever downloaded or activated on the node itself.

Disk: C: has ~200 GB free. The full shortlist (12 + 18 + 63 + 42 GB ≈ 135 GB) fits,
but not with the 235B stretch model on top. Keep hot models on C: and archive
cold GGUFs to D: (5.1 TB).
