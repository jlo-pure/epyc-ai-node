# Qwen3-Next-80B-A3B-Instruct on DUALEPYC — measured 2026-08-02

**Result: slower than gpt-oss-120b on *both* decode and prefill, despite having 41%
fewer active parameters. Not worth keeping.**

`Qwen_Qwen3-Next-80B-A3B-Instruct-Q4_K_M.gguf`, 45.4 GB, llama.cpp b10235, same matrix
as the 120b.

## Head to head

| | gpt-oss-120b | Qwen3-Next-80B-A3B |
|---|---|---|
| Active params | 5.1 B | **3.0 B** |
| File size | 59.0 GB | 45.4 GB |
| **Decode (peak)** | **8.14 tok/s** (16 thr) | **7.28 tok/s** (16 thr) |
| pp512 | 65.6 tok/s | 60.5 tok/s |
| pp2048 | 108.3 tok/s | 79.2 tok/s |
| pp8192 | **103.9 tok/s** (78.8 s) | 72.7 tok/s (112.7 s) |

Decode by thread count: 4→5.29, 8→7.27, 12→7.28, **16→7.28**, 24→7.09, 32→7.09. Same
flat-topped shape as the 120b, same optimum at 16 threads.

## The prediction and why it missed

Predicted **12–16 tok/s** decode, by interpolating the two measured gpt-oss points
(3.6 B active → 14.6 tok/s; 5.1 B active → 8.14 tok/s) down to 3.0 B active. Since
decode is bandwidth-bound and bytes-read-per-token tracks active parameters, that should
have made it ~1.7× faster than the 120b.

It came in at **0.9×** — roughly a 2× shortfall.

**The bandwidth model was not wrong; it just doesn't cross architectures.** Within the
gpt-oss family the interpolation was nearly linear and would have predicted the 120b well.
Qwen3-Next uses **hybrid attention** — Gated DeltaNet linear attention with periodic full
attention — and llama.cpp's linear-attention CPU kernels are much newer and less optimised
than the standard attention path. On a machine with **no AVX-512, VNNI, or AMX**, an
under-vectorised kernel has nowhere to hide.

**Prefill confirms it is general, not specific.** Had only decode been depressed, the
culprit would have been the sequential recurrent state update. But prefill is ~30% slower
too at 8k, so it is broad kernel immaturity for this architecture on AVX2, not one
pathological operation.

## The memory upside couldn't rescue it

Part of the case for this model was headroom: ~45 GB on disk and, if the ~1.96× inflation
seen on the 120b applied, ~90 GB resident instead of 115 GB — enough for much larger
contexts or a two-instance-per-socket experiment. Its hybrid attention should also keep
KV growth flat with context.

That case collapses once it loses on speed. Headroom is only worth having if you would
trade throughput for context; here you would be trading away throughput on *both* axes to
get it. Not a trade worth making, so the long-context KV-scaling probe was not run.

## Takeaway for future model selection

The useful boundary: **interpolate freely within an architecture family, never across
one.** Active-parameter count predicts decode well when the attention implementation is
the same mature code path. A novel attention mechanism is a step change in kernel
maturity, and on AVX2-only hardware that dominates whatever the parameter arithmetic says.

Practical rule for this node: **prefer architectures with boring, well-trodden attention.**
gpt-oss-120b's conventional GQA is a feature here, not a limitation.
