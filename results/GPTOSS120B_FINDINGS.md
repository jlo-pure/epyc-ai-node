# gpt-oss-120b on DUALEPYC — measured 2026-08-02

The target model, benchmarked. 63.4 GB MXFP4, 117 B total / 5.1 B active, llama.cpp
b10235 CPU/AVX2. Downloaded on the AI PC and copied over SMB at 113 MB/s in 8.9 min,
byte-verified.

Node stayed cool: CPU peaked 54 °C, VR_DIMM 66 °C, DIMM 56 °C, against 80/95/78 °C
aborts. Nowhere near thermal limits.

## Results

**Decode** (tg128):

| Threads | 4 | 8 | 12 | **16** | 24 |
|---|---|---|---|---|---|
| tok/s | 6.52 | 7.95 | 7.93 | **8.14** | 7.85 |

**Prefill** (64 threads):

| Context | Rate | Time to first token |
|---|---|---|
| pp512 | 65.6 tok/s | 7.8 s |
| pp2048 | 108.3 tok/s | 18.9 s |
| pp8192 | 103.9 tok/s | **78.8 s** |

## Prefill held up far better than predicted

I warned that MoE prefill might be *much* worse than a naive scaling from active
parameters, because batched prefill routes different tokens to different experts and
therefore touches a large fraction of all 117 B weights. That concern was **largely
wrong in magnitude**.

At pp8192, the 120b runs at 103.9 tok/s vs the 20b's 163.6 — only **1.6× slower**,
despite having **5.6× the total parameters**. So prefill cost tracks *active* parameters
far more closely than total, and llama.cpp's expert routing is evidently efficient in
batch. Good news: an 8k context costs ~79 s to first token, not the many minutes a
dense-117B extrapolation would have implied.

Decode landed at 8.14 tok/s against my 9–10 tok/s projection — slightly under, but the
extrapolation method was sound.

## Decode peaks at 16 threads, not 8

The 20b peaked at 8 threads (exactly one NUMA node). The 120b peaks at **16**, and the
curve is much flatter (7.85–8.14 across 8–24 threads). With ~1.4× more active weight to
stream per token, there is more work to overlap before memory saturation bites, so the
optimum shifts up. The practical read: anything in 8–24 is within a few percent; 16 is
the pick.

## ⚠ Memory: the model needs ~115 GB, not 63 GB

During the benchmark `llama-bench` showed a **115.2 GB working set** and free RAM fell
from 120.6 GB to **6.2 GB**.

The cause is llama.cpp's **weight repacking** — enabled by default, it builds an
AVX2-friendly copy of the quantized tensors alongside the mmap'd originals, roughly
doubling residency. Confirmed in the build: `--repack, -nr, --no-repack (default:
enabled)`.

Consequences:

- **The real memory cost of gpt-oss-120b here is ~115 GB of 128 GB.** It fits, but with
  ~6 GB of headroom — too thin to comfortably run a persistent server with a large KV
  cache on top.
- This also **kills the multi-instance fan-out idea for the 20b**, which assumed 11 GB
  per instance. Repacked it is ~22 GB, so ~5 instances fit rather than 8 — and the RAM
  is better spent elsewhere.
- `--no-repack` should roughly halve residency at some throughput cost. Being measured
  separately (`tools\Test-ServerConfig.ps1`); that trade-off decides the deployable
  configuration.

## 20b vs 120b — the actual choice

| | gpt-oss-20b | gpt-oss-120b |
|---|---|---|
| Decode | 14.6 tok/s | 8.1 tok/s |
| Prefill @8k | 163.6 tok/s (50 s) | 103.9 tok/s (79 s) |
| Memory (repacked) | ~22 GB | ~115 GB |
| Fits the RTX 4080 SUPER? | **yes** | no |

The 120b runs at ~55% the speed of the 20b for a substantially stronger model. Since the
20b fits in the AI PC's 16 GB of VRAM — where it would run several times faster than
either figure here — **the 120b is the only one of the two worth running on this node.**
That was the project's premise and it survives contact with the numbers.

## Verdict

8 tok/s is roughly comfortable reading pace, so this is usable for considered,
long-form work: drafting, analysis, review. It is slow for interactive chat and poor
for tight agentic loops, where each tool call re-runs prefill — though `--cache-reuse`
means only new tokens are prefilled within a conversation, so the 79 s figure is a
cold-start cost, not a per-turn one.

As a background use of an otherwise-idle CFD node, that is a reasonable deal. As a
primary coding assistant, it is not competitive with the 4080 running a smaller model.
