# Wiring the EPYC node into OpenClaw

**Current status (2026-08-12): working with Qwen3.6-27B Q5_K_M through the GTX 1080 Ti
CUDA service.** The former
`gpt-oss-120b` deployment was intentionally retired and deleted. The historical blocker
analysis below remains useful, but current commands and identifiers are the Q5 values here.

The live server uses llama.cpp `b10375` with a 32k context, one parallel slot, and
`--fit-target 768 --fit-ctx 32768`. The measured production-sized smoke auto-fit 25/65
layers and decoded at 2.70 tok/s while keeping peak VRAM at 8,549 MiB.

## Configuration

Added to `~/.openclaw/openclaw.json` as a second provider. **The default model was left
unchanged** (`ollama/batiai/qwen3.6-27b:iq3`) — the node is opt-in per run.

```json
"models": { "providers": { "epyc": {
  "api": "openai-completions",
  "apiKey": "not-required",
  "baseUrl": "http://127.0.0.1:8081/v1",
  "models": [{
    "id": "qwen3.6-27b-q5-k-m",
    "name": "Qwen3.6-27B Q5_K_M (EPYC node)",
    "contextWindow": 32768,
    "maxTokens": 4096,
    "input": ["text"],
    "reasoning": true,
    "cost": { "cacheRead": 0, "cacheWrite": 0, "input": 0, "output": 0 },
    "compat": { "supportsTools": true, "supportsUsageInStreaming": true }
  }]
}}},
"tools": { "byProvider": { "epyc": {
  "profile": "minimal",
  "alsoAllow": [
    "read", "memory_search", "memory_get", "web_search", "web_fetch",
    "agent-activity__agent_activity_list_logs",
    "agent-activity__agent_activity_query",
    "agent-activity__agent_activity_summary"
  ],
  "deny": ["cron"]
} } }
```

Backup of the pre-change config: `~/.openclaw/openclaw.json.bak-preepyc`.
Backup immediately before the lean-worker change:
`~/.openclaw/openclaw.json.bak-pre-epyc-lean-20260812`.

The dedicated `epyc` agent points to `epyc/qwen3.6-27b-q5-k-m`, uses
`~/.openclaw/workspace-epyc`, and has `skills: []`. Keeping the provider policy read-only
is intentional: the primary controller supplies bounded inputs and owns edits, execution,
integration, and final verification.

## Usage

```bash
openclaw models list
openclaw agent --local --agent epyc --message "your prompt" --thinking off --json --timeout 1800
openclaw agent --local --agent epyc --message-file "C:\path\to\task.txt" --thinking off --json --timeout 1800
```

In the OpenClaw UI, select **EPYC Q5 lean worker** as the agent. The current default model
intentionally remains `ollama/batiai/qwen3.6-27b:iq3`; do not make EPYC the global default.

`--agent epyc` selects the lean workspace and zero-skills prompt. A direct model override
on `main` still gets the provider's read-only tools, but retains the larger main workspace
prompt and is therefore slower.

### Lean-profile acceptance

The same one-tool acceptance pattern improved from **554.4 seconds** on `main` to
**167.5 seconds** on the dedicated `epyc` agent, about **70% faster**. Estimated standing
prompt tokens fell from 10,829 to 6,062; system-prompt characters fell from 35,125 to
19,757; tool-schema characters fell from 15,087 to 5,550; skill-prompt characters fell
from 6,903 to zero. The lean run succeeded on its first attempt with exactly one requested
tool call, no failure, no idle retry, and no compaction. This remains a background worker,
not a fast interactive model.

## Blocker 1 — context overflow before the model was ever contacted

```
error=Context overflow: prompt too large for the model (precheck).
estimatedPromptTokens=8628 promptBudgetBeforeReserve=8000
```

**OpenClaw's system prompt plus 24 tool definitions is ~8,600 tokens on its own.** It then
reserves `maxTokens` from the context window for the reply. At `contextWindow: 16384` with
`maxTokens: 8192` that leaves only 8,000 tokens of prompt budget — less than the
scaffolding, so *every* request overflowed before the user's message was even appended.
It retried compaction three times and gave up, never sending anything.

Fixed by raising the server to `-c 32768` **and** dropping `maxTokens` to 4096, giving
~28k of prompt budget.

The model itself trains to 131072; the binding constraint is KV memory (~72 KB/token) on
top of the 120b's ~115 GB residency. At 32k the node still reports **21 GB free**, so
there is room to go further if needed.

## Blocker 2 — one bad tool schema poisoned the whole request

```
400 JSON schema conversion failed: Pattern must start with '^' and end with '$'
```

llama.cpp converts tool JSON-schemas into GBNF grammar for constrained decoding, and it
requires `pattern` regexes to be anchored. **OpenClaw's `cron` tool declares
`job.declarationKey` with `"pattern": "\\S"`** — unanchored — and llama.cpp rejects the
*entire* payload over it, so all 24 tools fail because of one.

Found by capturing the actual 63 KB request body with a logging reverse-proxy; grepping
the OpenClaw package was a dead end (its two unanchored patterns are in a plugin
*config* schema and inside a human-readable error string, neither of which is sent).

Fixed with `tools.byProvider.epyc.deny: ["cron"]` — scoped to this provider, so cloud
models keep the tool. The other 23 tools work.

**If a future OpenClaw update adds another unanchored pattern, this will resurface as the
same opaque 400.** The capture proxy is the way to diagnose it.

## Blocker 3 — idle watchdog fires on the first cold request

```
[llm-idle-timeout] produced no reply before the idle watchdog; retrying same model
```

Prefilling ~8.6k tokens takes ~85 s at ~100 tok/s, and OpenClaw's watchdog gives up
waiting for the first token before that completes. The first attempt cost 187 s because
it silently did the work twice.

**It self-corrects.** llama-server caches the prompt prefix, so the retry lands warm and
subsequent turns never trigger it. Measured on consecutive turns in the same session:

| Turn | Wall clock | Idle retries |
|---|---|---|
| cold (first ever) | 187 s | 1 |
| turn 1 | 67.7 s | 0 |
| turn 2 | 51.1 s | 0 |

So expect **one slow, doubled first turn per server restart**, then ~50–70 s per turn.

## What to expect in practice

**~50–70 s per turn** for a short reply. That is dominated by prefilling the standing
~8.6k-token scaffolding, not by generating your answer — so response *length* matters far
less than it would on a GPU.

Reducing the tool profile for this provider (`tools.byProvider.epyc.profile: "minimal"`)
would shrink that prompt and speed every turn, at the cost of agentic capability. Not done
by default, since tool-calling is the reason to use this model at all.

## Other integration notes

- **Reasoning is a separate field.** gpt-oss returns `reasoning_content` alongside
  `content`, and those tokens count against `max_tokens`. A 24-token cap returned an
  **empty** `content` because reasoning consumed the entire budget. Keep `maxTokens`
  generous.
- **`/v1` returns 404 in a browser.** That is correct — it is a base path, not an endpoint.
  Use `/health` or `/v1/models` to eyeball the server; `/v1/chat/completions` is POST-only.
- **`api: openai-completions`** is the right OpenClaw provider type. Its alternatives
  (`openai-responses`, `anthropic-messages`) are not what llama.cpp speaks.
