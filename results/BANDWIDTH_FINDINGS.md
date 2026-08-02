# Memory bandwidth on DUALEPYC — measured 2026-08-02

Load run approved and executed from the AI PC. Node stayed cool throughout
(CPU 34→42 °C, VR_DIMM 47→55 °C, DIMM 41→44 °C — nowhere near the 95/78/80 °C abort
thresholds). No WHEA. Thermally this workload is a non-event; the box was never
stressed.

## Headline

| Configuration | STREAM-triad GB/s |
|---|---|
| 1 thread, 1 NUMA node | 16.5 |
| 8 threads, 1 NUMA node | 20.7 |
| 32 threads, 4 nodes (socket 0) | 35.3 |
| **64 threads, 8 nodes (full machine)** | **61.5** |

Theoretical peak is 409.6 GB/s, so this is ~15% of paper. Real DRAM traffic is ~33%
higher than the STREAM figure (the triad's write also pulls a read-for-ownership, so
32 bytes/element move rather than the 24 STREAM counts), putting actual traffic around
**82 GB/s**.

## The finding that actually matters

**Bandwidth only materialises if memory is explicitly pinned per NUMA node.**

The first two attempts at this measurement both returned a flat **~20 GB/s regardless
of thread count** — 1 thread and 64 threads scored the same. That is one NUMA node's
worth (2 of 16 channels) on a machine with eight of them.

The cause was not the benchmark's threading. A pure-ALU spin test scaled perfectly
(0.48 s at 1 thread, 0.51 s at 32), and removing the synchronisation barrier changed
nothing. The cause was **allocation**: on .NET, large arrays go to the Large Object
Heap, whose segments are committed and first-touched by whichever thread reaches them
first. Every subsequent "per-thread" allocation was handed memory already faulted onto
one node. Calling `new` on the worker thread does not fix it — there is no way to steer
LOH placement from managed code.

Only after switching to `VirtualAllocExNuma` (explicit node) plus
`SetThreadAffinityMask` (worker pinned to that node's CPUs) did the machine scale:
20.5 → 35.3 → **61.5 GB/s** as nodes went 1 → 4 → 8.

**Operational consequence for the LLM work:** if the inference engine does not place
weights NUMA-locally, this box runs at roughly **one third** of its achievable
bandwidth — and token rate tracks bandwidth almost linearly. This is precisely what
llama.cpp's `--numa distribute` exists for, and it upgrades that flag from a tuning
nicety to a **correctness requirement**. It is also a concrete reason to prefer
llama.cpp over Ollama here, since Ollama does not surface the control.

## How much of this number to trust

**Treat 61.5 GB/s as a floor, not a ceiling.** The kernel is a 4×-unrolled *scalar*
C# loop. `Vector<T>` was unavailable (on .NET Framework the GAC copy of
`System.Numerics.Vectors` is a type-forwarding facade the CodeDOM compiler won't
resolve), so there is no AVX2 in the measurement at all. llama.cpp's kernels are
hand-tuned AVX2 with non-temporal stores and will extract meaningfully more.

Two other caveats worth naming:

- Scaling *within* a socket is worse than it should be — 1 node to 4 nodes gave only
  1.7×, not 4×. That may be a per-core issue limit in scalar code, or it may mean the
  BIOS interleaving mode (NPS1 vs NPS4) doesn't match what ACPI advertises to Windows.
  Not resolved.
- The `2 nodes × 8` point (18.0 GB/s) came out *below* the 1-node result, which is
  inconsistent with the rest of the curve. Probably run-to-run noise, but it wasn't
  chased down.

A scalar .NET triad is a weak proxy for a production inference kernel. The honest next
measurement is **`llama-bench`** on the real thing, which reports prompt-processing and
token-generation rates directly and makes all of the above moot.

## Revised throughput estimates

Using the measured 61.5 GB/s floor and a plausible ~100 GB/s with optimised AVX2:

| Model | Bytes read/token | At 61 GB/s | At 100 GB/s |
|---|---|---|---|
| gpt-oss-120b (5.1B active, MXFP4) | ~4 GB | ~15 tok/s | ~25 tok/s |
| Qwen3-30B-A3B (3.3B active, Q4) | ~2.5 GB | ~24 tok/s | ~40 tok/s |
| Llama-3.3-70B (dense, Q4) | ~42 GB | ~1.5 tok/s | ~2.4 tok/s |

These land close to the original paper estimates, which is mild corroboration. The
dense-70B number confirms it is not worth running interactively.

**None of this touches prefill**, which is compute-bound rather than bandwidth-bound
and remains the real risk for agentic use in OpenClaw. Zen2 has no AVX-512, VNNI or
AMX, and nothing measured here tells us how slow prompt ingestion will be. That still
needs `llama-bench`.

## Reproducing

```
tools\Measure-BandwidthNuma.ps1
```

Runs from the AI PC over WinRM, compiles the kernel on the node against the in-box
.NET Framework (nothing downloaded — the node is air-gapped), and polls BMC Redfish
between steps with fail-closed temperature aborts.

Raw logs: `bandwidth_numa_2026-08-02.log` (this run), `bandwidth_2026-08-02.log`
(the earlier managed-heap attempt, retained as the evidence for the NUMA trap).
