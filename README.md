# epyc-ai-node — 2026-12-22 STATUS (read first)

**Live ground truth (2026-12-22):** DUALEPYC `10.55.0.3` (1 RTX 3090), 9950X-DDR5 `10.55.0.2` (RTX 3090 + Quadro RTX 4000, llama 128K), EPYC7742 `10.55.0.6` Windows / `10.55.0.4` Ubuntu (RTX 3090 + Quadro RTX 4000, BMC `10.55.0.14`). The 2026-08-12 Qwen3.6-27B Q5_K_M / GTX 1080 Ti / 32K setup below is **historical**. Verify the live llama-server before relying on any model, context, or GPU claim below.


# epyc-ai-node

Run local LLMs on the dual-EPYC CFD node (`DUALEPYC`, 10.55.0.3) while it isn't solving
CFD, and use it from OpenClaw on the AI PC.

**Historical status (2026-08-12): Qwen3.6-27B Q5_K_M was deployed with GTX 1080 Ti
offload and is self-managing.**
The former `gpt-oss-120b` service/model was intentionally retired and deleted. OpenClaw
can opt into `epyc/qwen3.6-27b-q5-k-m`; its default local IQ3 model remains unchanged.
**Node storage policy: use C: only. Do not place or run AI models, logs, or service files
from D:.** The watchdog rejects a model path whose drive root is not `C:\`.

---

## The answer

**Run Qwen3.6-27B Q5_K_M with this command.**

```bash
C:\AI\llamacpp-b10375-cuda12.4\llama-server.exe -m C:\AI\models\qwen36-27b-Q5_K_M.gguf --alias qwen3.6-27b-q5-k-m -c 32768 --parallel 1 --threads 8 --threads-batch 48 --fit-target 768 --fit-ctx 32768 --jinja --metrics --host 0.0.0.0 --port 8080
```

The production-sized 32k smoke test auto-fit **25/65 layers** to the GTX 1080 Ti and
measured **2.70 tok/s decode** with a visible non-thinking chat response. It used 8,549 MiB
peak VRAM and peaked at 52 C / 205 W / 27% fan. The fixed `-ngl 32` short-context test was
slightly faster at 2.918 tok/s, but is not deployed because it leaves too little VRAM for
the real 32k context. The older CPU and 120B measurements remain historical evidence.

⚠ **Thread counts are model-specific.** The Q5 measurements support 8 decode threads and
48 batch/prefill threads. Keep one parallel slot and the 768 MiB auto-fit reserve together;
do not deploy the short-context `-ngl 32` result or carry old 120B settings into this service.

**This is deployed and self-managing** — see [Deployment](#deployment) below. It's currently
running; `Deploy-AiServer.ps1 -Status` shows state.

OpenClaw runs on J_DESKTOP and uses the loopback wake proxy at
`http://127.0.0.1:8081/v1`, which forwards only to the air-gapped node service.

Use the dedicated lean worker for quality-first background tasks:

```powershell
openclaw agent --local --agent epyc --message "your task" --thinking off --json --timeout 1800
```

For a long prompt, save it as UTF-8 text and replace `--message` with
`--message-file C:\path\to\task.txt`. In the OpenClaw UI, choose the agent named
**EPYC Q5 lean worker**. The default IQ3 model remains unchanged.

The EPYC provider is deliberately read-only: status, file reading, memory lookup, web
research, and activity-log tools only. It has no shell, file-write, scheduler, or subagent
tools. Use it for research, synthesis, log triage, and long analysis; return implementation
work to Codex or the normal local agent.

### One integration detail for OpenClaw

Qwen3.6 may emit reasoning into a **separate `reasoning_content` field**, and those tokens
count against `max_tokens`. A request capped at 24 tokens returned an **empty `content`**
because reasoning consumed the whole budget. Give it generous `max_tokens`, and read
`reasoning_content` separately if you want the chain of thought.

---

## Measured results

### Models

| | gpt-oss-20b | **gpt-oss-120b** ✅ | Qwen3-Next-80B-A3B |
|---|---|---|---|
| Active / total params | 3.6 B / 21 B | 5.1 B / 117 B | 3.0 B / 80 B |
| File size | 11.3 GB | 59.0 GB | 45.4 GB |
| **Decode (peak)** | 14.6 tok/s @ 8 thr | **8.14 tok/s @ 16 thr** | 7.28 tok/s @ 16 thr |
| pp512 | 151 tok/s | 65.6 tok/s | 60.5 tok/s |
| pp8192 | 163.6 tok/s (50 s) | **103.9 tok/s (79 s)** | 72.7 tok/s (113 s) |
| Resident (sustained) | ~34 GB | **~115 GB of 128** | not measured |
| Fits the 16 GB RTX 4080? | **yes** | no | no |

- **gpt-oss-20b is faster but pointless here** — it fits the AI PC's GPU, where it runs
  several times quicker. This node exists for what the 4080 *can't* hold.
- **Qwen3-Next lost on both axes** despite 41% fewer active params — its Gated DeltaNet
  linear attention has immature CPU kernels, and AVX2-only hardware gives an
  under-vectorised kernel nowhere to hide.
  → [QWEN3NEXT_FINDINGS](results/QWEN3NEXT_FINDINGS.md)

### Hardware

**Memory bandwidth: 61.5 GB/s measured** (8 NUMA nodes, 64 threads) — 15% of the
409.6 GB/s theoretical. Critically, that only materialises with **explicit per-node
memory placement**; default allocation collapses to **~20 GB/s** (one node, 2 of 16
channels) regardless of thread count.
→ [BANDWIDTH_FINDINGS](results/BANDWIDTH_FINDINGS.md)

Node: 2× EPYC 7F52 (32C/64T, Zen2, **no AVX-512/VNNI/AMX**), 128 GB DDR4-3200 across
16 channels, **8 NUMA nodes**, no GPU, 1 Windows processor group.
→ [NODE_HARDWARE](docs/NODE_HARDWARE_2026-08-02.md)

---

## The two rules that govern this box

**1. Decode and prefill want opposite thread counts.** Decode is memory-bound and peaks
*low* — 8 threads for the 20b (exactly one NUMA node's worth), 16 for the 120b — then
degrades as extra threads add cross-socket traffic. Prefill is compute-bound and scales
to all 64. `llama-server` sets them separately (`--threads` / `--threads-batch`); using
one value for both costs ~35% of decode or ~55% of prefill.

**2. MoE only.** `tok/s ≈ bandwidth / bytes-read-per-token`. Dense models read every
weight per token — a dense 70B lands at 2–4 tok/s here. MoE reads only active experts.

---

## Tested and rejected — don't re-litigate these

| Thing | Result |
|---|---|
| **EAGLE3 speculative decoding** | **29–46% SLOWER.** Speculation needs spare *compute* so batched verification is cheap; Zen2 is starved on compute *and* bandwidth. Deeper drafting made it monotonically worse — that's the proof. Draft acceptance itself was healthy (~0.48). → [SPECULATIVE_FINDINGS](results/SPECULATIVE_FINDINGS.md) |
| `--numa distribute` | **Inert on Windows** (Linux-only code path), despite NUMA placement being worth ~3× here |
| `--repack` / `--no-repack` | **No effect** on speed or memory — MXFP4 tensors appear not to be repackable |
| `--cache-reuse` | **Unsupported** for gpt-oss-120b; logged as disabled at startup |
| Qwen3-Next-80B-A3B | Slower on both axes (above) |
| **Muse Glimmer 30B** (dense) | **2.16 tok/s — 3.8× slower than the 120b despite being 3.5× smaller.** Tested because it scores 35 on the AA Intelligence Index vs gpt-oss-120b's 24; the dense penalty erased the gain. Prefill 8.7 tok/s (~15 min to first token at 8k). Needs llama.cpp ≥ b10362 to load at all. → [GLIMMER_FINDINGS](results/GLIMMER_FINDINGS.md) |
| Multi-instance fan-out | Dead for the 120b — at ~115 GB resident, only one instance fits |
| **High Performance power plan** | **8.6% slower** for decode than Balanced. Pinning 64 cores at 3500 MHz burns package power the 16 working cores want as boost headroom; it also ran hotter for less throughput. Prefill gains a marginal 1.2% (all 64 threads busy, nothing parked). **Stay on Balanced.** → [POWERMODE_FINDINGS](results/POWERMODE_FINDINGS.md) |

| **N-gram speculation** (`--spec-type ngram-cache`) | **15–32% slower.** Tested because n-gram drafts are free to *produce*, unlike EAGLE3's. That reasoning was incomplete — the **verification cost alone** is enough to lose. |
| KV cache quantisation (`-ctk`/`-ctv q8_0`) | **No speed effect.** An apparent +5–7% was a first-position warmup artifact; reversing the test order flattened it. |
| `-ub` sweep (256 → 2048) | **No effect**, all inside error bars. Keep the default 512. |

→ [TUNING_FINDINGS](results/TUNING_FINDINGS.md)

**The generalisation, now tested three ways:** *any* technique that trades extra compute
for fewer memory passes loses on this box, because it is compute-starved **as well as**
bandwidth-starved (no AVX-512/VNNI/AMX). On a GPU — bandwidth-bound with idle tensor
cores — the same techniques win. **Do not port GPU inference folklore to this node.**
The gains here came from fundamentals: the decode/prefill thread split (+63%) and
NUMA-aware placement (~3×).

---

## Deployment

`AI-Watchdog.ps1` runs on the node as a SYSTEM scheduled task (every 2 min + at startup),
installed via `tools\Deploy-AiServer.ps1`. It solves the two things that made this unsafe
to leave running:

**1. CFD wins, automatically.** A solver and the LLM contend for the same memory bandwidth,
so the inference service must never compete with a production solve.
The watchdog stops `llama-server` the moment any of `fluent`, `fl_mpi`, `fl_process`,
`cfx5solve`, `ansyswbu`, `starccm+`, `starccmw` appears, and restarts it 5 min after the
solver exits. **Tested with a fake `fluent.exe`: yielded in seconds, restarted cleanly.**

**2. The node can still power itself down.** powerctl treats the node as busy while
`NO_SHUTDOWN.flag` exists. Simply adding `llama-server` to `solver_processes` would pin it
awake forever and defeat idle power management. Instead the watchdog gates on **recent
request activity** (via llama-server's `/metrics` token counters): pin on while the model
is being used, pin off after 20 min of no requests, so the node still sleeps overnight.
The flag it writes is stamped `auto:llm`, so it never clobbers a manual pin.

Server start is gated on `C:\AI\AI_ENABLED.flag` — **opt-in by design**, because the node
may be woken for CFD and inference must yield before a production solve begins.

```bash
Deploy-AiServer.ps1            # install / update the watchdog
Deploy-AiServer.ps1 -Enable    # allow the server to run
Deploy-AiServer.ps1 -Status    # task state, server state, power pin, recent log
Deploy-AiServer.ps1 -Disable   # stop the server and keep it off
Deploy-AiServer.ps1 -Remove    # uninstall
```

### Waking the node — every caller, not just this project

The node now powers itself off when idle, which means **anything** that uses it can find it
gone: this project, the `ansys-prop-cfd` agent, a manual file copy. The wake step therefore
lives in shared infrastructure rather than here:

```powershell
powershell -NoProfile -File C:\AI_projects\_tools\powerctl\tools\Ensure-NodeUp.ps1 -Node epyc-dual-7f52
```

Idempotent, ~0.4 s when already up, so call it unconditionally at the start of any workflow.
`-RequirePort 8080` also waits for the inference server. Readiness is judged on TCP 5985/22 —
**never ping**, which is firewalled here and always fails.

`ansys-prop-cfd`'s `AGENTS.md` has been updated with the same instruction, so that agent picks
it up without anyone having to remember to tell it.

**Measured cold-wake budget** (2026-08-03, from a real BMC power-off — not an estimate):

| Milestone | Elapsed from power-on |
|---|---|
| BMC accepts power-on | ~2 s |
| OS serviceable (WinRM/SSH answering) | **2 min 57 s** |
| `llama-server` returning 200 | **5 min 47 s** |

Budget against the second number if you need inference; the first is enough for file staging
or a CFD solve launch. The earlier "~5–8 min" in these docs was a guess, and `Ensure-NodeUp`
itself under-reported wake time until 2026-08-03 because it counted only its own sleeps and
ignored the socket-timeout time each probe burns against a dead host.

#### The hole this left, and the proxy that plugs it

The above is a **manual-call** contract. Scripted callers were taught to honour it; OpenClaw
was not, because it is a plain OpenAI-compatible HTTP client pointed at the node. With the
node asleep its requests simply failed with a connection error and nothing woke anything —
the gap sat exactly where the human sits.

`tools\wake_proxy.py` (stdlib only) closes it. Run it on J_DESKTOP and point OpenClaw at
`http://127.0.0.1:8081/v1`:

```powershell
python C:\AI_projects\epyc-ai-node\tools\wake_proxy.py
```

| Node state | Proxy behaviour |
|---|---|
| Serving | Transparent pass-through, streaming preserved |
| Powered off | Starts `Ensure-NodeUp` in the background, returns `503 node_waking` **with an ETA** |
| Booted, model still loading | Returns `503 model_loading` — and deliberately does *not* re-trigger a wake |

It returns 503-and-retry rather than blocking, because no HTTP client waits ~6 minutes: the
request would time out mid-wake and the user would see a generic failure while the node quietly
finished booting. Failing fast with an honest message keeps the wake running in the background,
so the next attempt succeeds. Concurrent requests against a sleeping node are collapsed to a
single wake under a lock. `GET /_proxy/health` reports proxy liveness without touching the node,
so "proxy dead" is distinguishable from "node asleep".

**The proxy costs nothing measurable** (interleaved A/B, 3 rounds, 400-token generations):
direct avg **8.67 tok/s** (range 8.31–9.00) vs proxy avg **8.72** (range 8.62–8.87) — **+0.5%**,
ranges heavily overlapping, i.e. no resolvable difference. Expected: both paths cross the same
1 GbE cluster link and the proxy adds only a loopback hop.

⚠ **A single-shot comparison said the proxy cost 28%** (5.17 vs 7.17 tok/s) and it was entirely
an artifact of 60-token generations — the same trap already documented below under measurement
rules. Do not compare endpoints on short outputs. Note also that the 400-token figures are
*higher* than every earlier single-shot number here (8.67 vs 7.17/8.42) for the same reason:
fixed per-request cost stops dominating once the generation is long enough.

Install it as a logon task so OpenClaw never finds a dead local port:

```powershell
powershell -NoProfile -File C:\AI_projects\epyc-ai-node\tools\Install-WakeProxy.ps1 -Install
powershell -NoProfile -File C:\AI_projects\epyc-ai-node\tools\Install-WakeProxy.ps1 -Status
```

`-Status` checks the live `/_proxy/health` endpoint as well as the task state, because a task
sitting at "Ready" can still have a dead process behind it.

### Power-pin ownership

The temporary manual installation pin was removed after a live request advanced the token
counter. The watchdog then created its stamped `auto:llm` pin successfully. Do not delete a
future pin blindly: inspect its contents, leave foreign/manual pins untouched, and remove
only a known temporary marker. The `auto:llm` pin clears after 20 minutes without request
activity. An active RDP session can also keep the node awake through `respect_sessions`.

---

## Unexplained

**Why gpt-oss-120b occupies ~115 GB when the file is 59 GB.** Reproduced twice under
sustained load (a short 96-token run only reaches 34 GB, because MoE routing hasn't
touched most experts yet). KV cache at ctx 8192 accounts for only ~600 MB. My hypothesis
that llama.cpp's weight repacking made a second copy was **tested and refuted**. The
excess remains unaccounted for. Operationally it doesn't block anything — it fits — but
it forecloses a second instance or a much larger context.

**It has a measurable consequence.** The node's pagefile grew from 19 GB to **57.6 GB**,
with peak usage matching, i.e. Windows expanded and heavily used swap to absorb the
pressure. That is the physical manifestation of running a ~115 GB working set on a 128 GB
machine. Disk is still comfortable (~114 GB free) and Windows is managing it correctly, so
no action is needed — but it confirms this model sits at the edge of what this box holds,
and is a reason to be sceptical of pushing context much beyond the current 32k.

---

## Infrastructure changed along the way

- **J_DESKTOP is now an NTP server** for the cluster (`AnnounceFlags=5`, UDP 123 inbound
  scoped to LocalAddress 10.55.0.1 + RemoteAddress 10.55.0.0/24 — cluster-only by design,
  **don't widen it**). The node was drifting ~8 min/day with no reachable time source;
  it now holds Stratum 4 off 10.55.0.1. Node clock also set, 12-hour display applied.
- **Node firewall**: TCP 8080 inbound allowed from `10.55.0.0/24` only, for the API.
- Node conventions: `C:\AI\llamacpp`, `C:\AI\models`, `C:\AI\logs`.
- **A second llama.cpp lives at `C:\AI\llamacpp-b10362`** (2026-08-11), installed side-by-side
  for the Glimmer test because architectures newer than the original **b10235** will not load on
  it. `C:\AI\llamacpp` is untouched and still serves gpt-oss-120b — deliberately, so a build
  upgrade can never take the running service down. Point new experiments at the newer path.

---

## Tools

| Script | Purpose |
|---|---|
| `Measure-BandwidthNuma.ps1` | STREAM triad with `VirtualAllocExNuma` node pinning — the *correct* bandwidth test |
| `Measure-Bandwidth.ps1` | **Superseded**, kept as the evidence trail for the NUMA trap |
| `Run-LlamaBench.ps1` | Thread ramp + prefill scan, temp-governed |
| `Bench-120b.ps1` | Large-model variant; checks RAM headroom first. Takes `-Model`, works for any model |
| `Find-DecodeSweetSpot.ps1` | Decode-only thread sweep |
| `Test-ServerConfig.ps1` | Real `llama-server` over the OpenAI API, with warmup |
| `Test-Speculative.ps1` | Rigorous speculative-decoding A/B with long warmup + acceptance stats |
| `Set-NodePowerMode.ps1` / `Compare-PowerModes.ps1` | Windows power-plan control and A/B |
| `Enable-ClusterNtpServer.ps1` | Makes J_DESKTOP an NTP server for the air-gapped cluster |

All run from the AI PC over WinRM, read BMC temps between steps, and **fail closed** if
sensors are unreadable — no load runs blind.

### Methodology notes that cost real time

- **Warm up before timing.** With mmap the weights fault in lazily; an unwarmed 120b run
  measured 2.80 tok/s versus 7.04 warmed. It was measuring NVMe, not inference. A
  400-token warmup is needed for MoE so routing touches most experts.
- **`Add-Type` compiles unoptimised by default.** Pass `/optimize+` via
  `CompilerParameters` or a benchmark kernel runs as a debug build (~20 GB/s artifact).
- **Don't NUMA-benchmark from the .NET heap.** The LOH commits and first-touches segments
  on whichever thread arrives first, so `new` on a worker thread does *not* give locality.
  Only `VirtualAllocExNuma` + `SetThreadAffinityMask` does.
- **Mirrors vary wildly.** The official Qwen HF repo served at 3 MiB/s (8-hour ETA);
  bartowski served the same quant at 41–86 MiB/s. Probe with a ranged read before
  committing to a large download.
- **Single-pair A/B is worthless here.** Decode run-to-run variance is ~10%, driven by
  page-cache state and thermal drift. A one-run-each comparison produced a confident
  "+12% for High Performance" that turned out to be **−8.6%** once interleaved and
  repeated. Interleave configurations and repeat, or don't make the claim.
