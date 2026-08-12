# Muse Glimmer 30B on DUALEPYC — measured 2026-08-11

Meta's first open-weights release since Llama 4 (2026-08-10, Apache 2.0). Tested because it
scores **35 on the Artificial Analysis Intelligence Index against gpt-oss-120b's 24** — the
first candidate that promised to be meaningfully *smarter* than the incumbent while fitting
the node with room to spare. 17.9 GB at UD-Q5_K_M, dense 30 B, all parameters active.

**Rejected: 2.16 tok/s.** Smarter and 3.8× slower is not a trade worth making.

## Results

**Decode** (tg128, llama-bench):

| Threads | 8 | 16 | 24 |
|---|---|---|---|
| tok/s | **2.16** | 2.13 | 1.96 |

Prefill measured incidentally through `llama-cli`: **8.7–8.9 tok/s**, i.e. an 8k context would
take ~15 minutes to first token. That alone disqualifies it.

Node stayed cold — 31/33 °C baseline, 63/74 °C peak against the 78 °C warn line. Thermals were
never the constraint; bandwidth was.

## This is the MoE-only rule, confirmed a fourth time

`tok/s ≈ bandwidth / bytes-read-per-token`. At 61.5 GB/s measured and 17.9 GB read **per token**
(dense: every weight, every token), the ceiling is 61.5/17.9 ≈ 3.4 tok/s. Measured 2.16 —
63% of ceiling, consistent with the other dense results here.

gpt-oss-120b is 3.5× larger on disk yet **3.8× faster**, because MoE routing reads ~5.1 B active
parameters instead of all 30 B. The README's standing rule — *MoE only* — needed no revision.

**Corollary worth stating plainly: on this node, model size is nearly irrelevant and
architecture is nearly everything.** A 30 B dense model is a worse fit than a 117 B sparse one.

## The chat-template bug is fixed (on b10362)

An earlier attempt on the AI PC (2026-08-11, Ollama 0.32.5→0.32.8) produced empty completions —
a day-one template-parsing bug. **On llama.cpp b10362 the template is clean.** Both probes
returned correct, well-reasoned answers, including the "all but 9 run away" riddle (answered 9,
not 8) and the Canberra compromise question. The model is healthy; only the hardware fit is wrong.

⚠ **The node's b10235 build cannot load this architecture at all** — Glimmer postdates it.
`C:\AI\llamacpp-b10362` was installed **alongside** the original build for this test and has been
kept; `C:\AI\llamacpp` is untouched and still serves gpt-oss-120b.

## Where Glimmer would actually run

Estimated on the AI PC's RTX 4080 SUPER 16 GB, anchored on two same-day measurements
(Qwen3.6-27B iq3, 11.2 GB, no spill → 44 tok/s; Devstral-2 24B Q4, 15.4 GB, 1.5 GB spill →
17 tok/s):

| Quant | Size | Spill | Est. tok/s |
|---|---|---|---|
| UD-Q2_K_XL | ~11 GB | ~1.5 GB | 22 (measured) |
| UD-Q4_K_XL | 15.9 GB | ~2–3 GB | ~15–17 |
| UD-Q5_K_M | 19.2 GB | ~5–6 GB | ~6–8 |

So the GPU runs it ~7× faster than this node even while spilling. **It still loses**, because
Qwen3.6-27B is both faster (44 tok/s) and higher-scoring (38 vs 35) on the same card. Glimmer
has no home in this fleet.

## Verdict

Deleted from the node. Do not re-test unless a MoE variant ships.
