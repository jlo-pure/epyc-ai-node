# epyc-ai-node

Use the dual-EPYC CFD node (`DUALEPYC`, 10.55.0.3) as a **CPU-only LLM inference
server** during the hours it isn't solving CFD, and consume it from OpenClaw.

**Status: node scanned, llama.cpp + gpt-oss-20b deployed and benchmarked (2026-08-02).**
Real inference numbers are in. Nothing is running as a service yet, and the target model
(gpt-oss-120b) has not been downloaded.

On the node: `C:\AI\llamacpp` (llama.cpp b10235, CPU/AVX2), `C:\AI\models\gpt-oss-20b-MXFP4.gguf`.

## Docs

| Doc | What's in it |
|---|---|
| [NODE_HARDWARE_2026-08-02.md](docs/NODE_HARDWARE_2026-08-02.md) | Live hardware scan + three things that changed since the last recorded state |
| [MODEL_PLAN.md](docs/MODEL_PLAN.md) | Which models are worth running, expected throughput, benchmark ladder |
| [ACCESS_ARCHITECTURE.md](docs/ACCESS_ARCHITECTURE.md) | Network reality, OpenClaw wiring, the two operational blockers |
| [results/BANDWIDTH_FINDINGS.md](results/BANDWIDTH_FINDINGS.md) | Measured memory bandwidth + the NUMA-placement trap that costs 3× |
| [results/LLAMABENCH_FINDINGS.md](results/LLAMABENCH_FINDINGS.md) | **Real inference numbers** — decode, prefill, and the thread-count split |

## The short version

**The box is a good MoE inference host and a bad dense one.** 128 GB of DDR4-3200
across 16 channels, 32C/64T, no GPU. Measured **61.5 GB/s** of usable memory bandwidth
(a floor — the test kernel had no AVX2). Memory bandwidth sets the token rate, so
Mixture-of-Experts models — which only read a few billion active params per token —
are the only ones that stay interactive.

**NUMA placement is a correctness requirement, not a tuning knob.** Under default
allocation the box delivers a flat **~20 GB/s** — one node, 2 of 16 channels — no matter
how many threads run. Explicit per-node placement is what unlocks the other 3×.

**Target model: `gpt-oss-120b`** (117B total / 5.1B active, ~63 GB at native MXFP4).
It fits in 128 GB, cannot fit the AI PC's 16 GB RTX 4080 SUPER, and should decode at a
usable rate. That combination is the entire justification for the project — for
anything under ~15 GB, the 4080 is simply faster.

**The likely dealbreaker is prefill, not decode.** Zen2 has AVX2 but no AVX-512, no
VNNI and no AMX, so prompt *ingestion* is slow — a 20k-token agentic context could
take minutes before the first token. Benchmark that first; it decides whether this is
useful for OpenClaw coding work or only for long-form generation.

**Engine: llama.cpp `llama-server`**, not Ollama — it exposes the NUMA controls this
8-NUMA-node box needs, and it's a plain zip, which matters on an air-gapped host.

## Three corrections this scan turned up

1. **The RAM was replaced.** All 16 DIMMs are now branded Micron/Kingston with valid
   SPD, running at **DDR4-3200** with 0 WHEA over 388 h uptime. The recorded
   "11 unbranded Nemix sticks, pinned to 2933" state is obsolete.
2. **The 70% CPU cap is gone** — `PROCTHROTTLEMAX` is back to 100%.
3. **The node is not on the main LAN.** Its `192.168.104.50` address is a leftover with
   no path; the NIC is cabled to the air-gapped cluster switch. Only J_DESKTOP can
   reach it, so OpenClaw access from any other machine has to proxy through J_DESKTOP.

Also: the `GTX 1080 Ti` still in the PnP tree is a stale entry for a card that has been
physically removed. CPU-only.

## Constraints inherited from the node

- **Air-gapped.** No internet, ever. Weights are downloaded on the AI PC and copied in
  over the 1 GbE cluster link (~10–15 min for a 63 GB model).
- **Thermal ramp.** Step thread counts up gradually; govern on `VR_DIMMG1_TEMP` and
  `DIMMG1_TEMP` via BMC Redfish, not CPU temp — bandwidth-bound load heats the memory
  VRM while the CPUs still look cool.
- **Explicit go before every load run.**
- **CFD wins.** The inference server must yield when a solver starts.

## Measured

| | gpt-oss-20b | **gpt-oss-120b** (the target) |
|---|---|---|
| Decode | **14.6 tok/s** (8 threads) | **8.1 tok/s** (16 threads) |
| Prefill @512 | 151 tok/s | 65.6 tok/s |
| Prefill @8k | 163.6 tok/s → 50 s to first token | 103.9 tok/s → **79 s** |
| Prefill @16k | 139.6 tok/s → 117 s | — |
| Memory (repacked) | ~22 GB | **~115 GB of 128** |
| Fits the 16 GB RTX 4080 SUPER? | **yes** | no |

Details: [gpt-oss-120b](results/GPTOSS120B_FINDINGS.md) · [gpt-oss-20b](results/LLAMABENCH_FINDINGS.md) ·
[speculative decoding](results/SPECULATIVE_FINDINGS.md)

**Speculative decoding (EAGLE3) was tested and it makes things worse** — −29% at n-max=3,
−46% at n-max=6, despite healthy draft acceptance (~0.48). Speculation wins when you are
bandwidth-starved but *compute-rich*; Zen2 with no AVX-512/VNNI/AMX is starved on both, so
batched verification costs real time instead of riding along free. Don't use it here.

**The 120b is the only one worth running here.** It's ~55% the speed of the 20b for a
much stronger model — and the 20b fits the AI PC's GPU, where it runs several times
faster than either number above. That was the project's premise and the numbers hold it up.

**Prefill was the feared dealbreaker and it isn't one.** I expected MoE prefill to
degenerate toward dense-117B cost, since batched prefill routes tokens across most
experts. It didn't: the 120b is only 1.6× slower than the 20b at 8k despite 5.6× the
parameters. An 8k cold context costs ~79 s, and `--cache-reuse` means that's a
cold-start cost, not a per-turn one.

⚠ **Memory is the real constraint.** Under sustained load the 120b occupies **~115 GB of
128 GB** — confirmed twice, with only ~6 GB spare. No room for a second instance or a
much larger context. The *cause* is unexplained: that's nearly double the 59 GB model and
KV cache accounts for only ~600 MB. My repack hypothesis was tested and **refuted**
(`--no-repack` changed neither speed nor residency — MXFP4 tensors appear not to be
repackable).

**Prefill and decode want opposite thread counts**, so the server must set them
separately — this is the single highest-value tuning knob and it is free:

```bash
llama-server -m C:\AI\models\gpt-oss-20b-MXFP4.gguf --threads 8 --threads-batch 64 --cache-reuse 256 --host 10.55.0.3 --port 8080
```

`--numa distribute` is a **no-op on Windows** (Linux-only code path). Decode therefore
runs at ~33 GB/s effective against the 61.5 GB/s the box can do, and one generation
stream saturates a single NUMA node — the other 56 threads do nothing for it.

## Next step

Download `gpt-oss-120b` (~63 GB) and benchmark it. Decode should land near 9–10 tok/s
(safe extrapolation), but **prefill does not extrapolate** — in batched prefill an MoE
touches most of its experts, so a 117 B model behaves far closer to dense than its 5.1 B
active count suggests. That measurement decides whether this node is genuinely useful
for OpenClaw. Needs a go (63 GB download).
