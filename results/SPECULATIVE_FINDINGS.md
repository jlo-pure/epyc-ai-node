# Speculative decoding (EAGLE3) on gpt-oss-120b — measured 2026-08-02

**Result: it makes decode substantially slower. Do not use it on this box.**

| Config | Decode | vs baseline | Draft acceptance | Working set |
|---|---|---|---|---|
| **baseline (no speculation)** | **7.04 tok/s** (best 7.20) | — | — | 115.6 GB |
| EAGLE3, n-max=3 (default) | 4.97 tok/s | **−29%** | 0.46–0.51, mean len 2.4 | 116.8 GB |
| EAGLE3, n-max=6 | 3.81 tok/s | **−46%** | 0.29–0.32, mean len 2.7 | 116.8 GB |

Draft: `eagle3-gpt-oss-120b-Q8_0.gguf` (849 MB), `--spec-type draft-eagle3`, llama.cpp
b10235. Each config: 400-token warmup to make weights resident, then 3 timed 128-token
samples at `-t 16 -tb 64`, ctx 8192.

## Why it fails here — the GPU intuition doesn't transfer

Speculative decoding wins when you are **memory-bandwidth-starved but compute-rich**.
On a GPU, verifying 4 drafted tokens in one batched pass costs almost the same as
verifying 1, because the pass is bound by streaming weights and the tensor cores are
idle anyway. Accepted tokens are close to free.

This box is starved on **both** axes. Zen2 has **no AVX-512, no VNNI, no AMX**, so batched
verification costs real compute time rather than riding along free. On top of that,
EAGLE3 runs its own sequential forward passes to produce each drafted token, and needs
the target model's hidden states to do it — that is not free either.

The **monotone worsening with deeper drafting is the proof**: going from n-max 3 to 6
made it worse (−29% → −46%), and acceptance fell from ~0.48 to ~0.30. More speculation
buys more wasted verification. If verification were cheap, deeper drafting would at worst
be neutral.

Note the acceptance rate itself was **fine** (~0.48 at n-max=3, mean accepted run 2.4
tokens). The draft model is doing its job. The economics of the hardware are what fail.

## Caveat

The server logged, at every startup with a draft attached:

```
W srv load_model: [spec] failed to measure draft model memory:
     failed to create llama_context from model
```

Speculation clearly *ran* — the acceptance statistics prove it — but this warning means
some draft-model initialisation path did not complete cleanly. A build or configuration
where that warning is absent might behave differently. The result is reproducible and
consistent across three configs, but it is not a claim about EAGLE3 in general — only
about this build on this hardware.

## What this implies for other speculation modes

llama.cpp also offers **n-gram** speculation (`--spec-type ngram-cache`, `ngram-simple`,
`ngram-map-k`), which needs no draft model at all.

That is **not** obviously doomed by the same reasoning, and is worth testing separately.
The EAGLE3 loss has two components — the cost of *producing* drafts and the cost of
*verifying* them. N-gram drafting is essentially free to produce (a table lookup over
recent context), so it only pays the verification cost. Rough arithmetic: prefill runs at
~104 tok/s vs decode at ~7 tok/s, so batching is ~15× more efficient per token, meaning
a 4-token verify batch costs roughly one decode step plus ~30 ms. If acceptance is decent
on repetitive output, that could come out marginally ahead where EAGLE3 came out behind.

Expect a small effect either way, and it will depend heavily on workload — n-gram
speculation shines on code editing and refactors where output echoes input, and does
nothing on freeform prose.

## Memory finding (settles an earlier open question)

With a proper 400-token warmup the working set reproduced the **115.6 GB** figure first
seen under llama-bench, with free RAM at 5.9 GB. The earlier short 96-token test showed
only 34.3 GB because MoE routing had not yet touched most experts.

So: **under sustained load gpt-oss-120b occupies ~115 GB of the 128 GB installed.** It
fits, with roughly 6 GB spare. There is no room for a second instance or a substantially
larger context.

The *mechanism* is still unexplained — 115.6 GB is nearly double the 59 GB model, and KV
cache at ctx 8192 accounts for only ~600 MB. An earlier hypothesis that llama.cpp's
weight repacking created a second copy was **tested and refuted**: `--no-repack` changed
neither throughput (4.82 vs 4.60 tok/s) nor working set, most likely because MXFP4
tensors are not repackable. The excess remains unaccounted for.
