# Reaching the model from OpenClaw

## Correcting the starting assumption

> "they are both on the same LAN"

They are not. The EPYC's `192.168.104.50` address is a **leftover config with no path** —
its single live NIC is cabled to the isolated Linksys cluster switch, which is
deliberately **not uplinked** to the main LAN. Verified: no internet, no working
default route.

Current reality:

```
  other PC (192.168.104.x)                          ┌─ DUALEPYC 10.55.0.3
        │                                           │   (llama-server :8080)
        │  main LAN                                 │
        └──── J_DESKTOP ─────── USB 1GbE ─── Linksys switch (air-gapped 10.55.0.0/24)
              192.168.104.211                       │
              10.55.0.1                             └─ 14900-PC 10.55.0.2
              100.124.235.51 (Tailscale)
```

**J_DESKTOP is the only machine that can reach the node.** Any access from elsewhere
has to go through it.

## Options

### A — AI PC as an application-layer proxy ✅ recommended

Run `llama-server` on the node bound to `10.55.0.3:8080`. On J_DESKTOP, run a small
reverse proxy listening on `192.168.104.211:8080` (and/or the Tailscale address) that
forwards to `10.55.0.3:8080`. OpenClaw, on any machine, points at
`http://192.168.104.211:8080/v1`.

- Preserves the air gap at L3 — **no routing, no bridging, no uplink**. The cluster
  stays unreachable; exactly one HTTP endpoint is republished, and the connection into
  the cluster is initiated outbound by J_DESKTOP.
- Binding it to Tailscale as well gives access from outside the house with no port
  forwarding — which matches the existing "future remote access over Tailscale, not
  open router ports" plan.
- Costs one always-on process on J_DESKTOP, and J_DESKTOP must be awake.

**This is still a deliberate widening of the air gap** — a path now exists from the
main LAN to a service on a node holding proprietary CFD IP, even if it is only one
HTTP port. That is a decision to make explicitly, not a default. Recommended
hardening: bind the proxy to specific interfaces only, require a bearer token
(`llama-server --api-key`), and start it on demand rather than at boot.

### B — put the EPYC on the main LAN ❌ rejected

Enable the second Broadcom port, or uplink the Linksys. This is a direct violation of
the standing air-gap rule for this cluster. Not doing it.

### C — OpenClaw runs on J_DESKTOP only

Point OpenClaw directly at `http://10.55.0.3:8080/v1`. Zero bridging, works today,
nothing new exposed. If "my other PC" turns out to *be* J_DESKTOP, this is the answer
and option A is unnecessary.

## OpenClaw wiring

OpenClaw is already installed on J_DESKTOP (`%APPDATA%\npm\openclaw.ps1`, gateway on
`127.0.0.1:18789`), currently defaulting to local `ollama/gemma4:12b` against Ollama on
`127.0.0.1:11434`. `llama-server` speaks the OpenAI-compatible `/v1` API, so it slots
in as an additional OpenAI-compatible provider — base URL pointing at the proxy (A) or
straight at the node (C), rather than replacing the existing Ollama default.

The existing `ansys-prop-cfd` work already established an OpenClaw + local-model
convention on this machine and an `OLLAMA_NO_CLOUD=1` posture; keep both intact.

## Two operational problems to solve before this is usable

### 1. `powerctl` will switch the node off underneath you

`powerctl-WatchIdle` runs every 5 min and powers the node down after ~10 min idle. A
loaded `llama-server` waiting for a request presents as idle. Right now
`C:\powerctl\NO_SHUTDOWN.flag` is present so the box is pinned awake, but that is a
manual override that defeats the point of idle power management.

Proper fix: add `llama-server` to that node's `solver_processes` list in
`C:\powerctl\config\nodes.json` so an active inference server counts as "busy", and
let the existing idle logic handle the rest. Better still, gate on *recent request
activity* rather than mere process existence, so the box does power down overnight.

Also worth wiring: powerctl can already **wake** this node via BMC, so the proxy on
J_DESKTOP could wake-on-demand — first request triggers a wake, ~5–8 min to be ready.

### 2. CFD has priority — the AI workload must yield

The stated requirement is that this runs "when it does not have a load on it". CFD and
LLM inference compete for the *same* resource (memory bandwidth), so they degrade each
other badly if co-resident — this is not a case where nice-ing the process is enough.

Suggested policy, simplest first:
- Watchdog on the node polls for the existing solver process names
  (`fluent`, `fl_mpi`, `cfx5solve`, `starccm+`, `ansyswbu`, …).
- Solver appears → stop `llama-server` (or drop it to a small thread count).
- Solver gone for N minutes → restart it.

The process list and the polling pattern already exist in `powerctl`'s config and in
`dualepyc_ref\tools\`, so this is mostly reuse rather than new machinery.
