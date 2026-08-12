# DUALEPYC — hardware scan for AI inference (2026-08-02)

Scanned live over WinRM from the AI PC (`J_DESKTOP`). Node was idle (0.2% CPU),
uptime 388 h, zero WHEA in the last 7 days.

## Compute

| Item | Value | Relevance to inference |
|---|---|---|
| CPU | 2 × AMD EPYC 7F52 (Zen2 "Rome") | — |
| Cores / threads | 16C/32T each = **32C / 64T** | modest core count |
| Clock | 3.5 GHz base (both sockets reporting 3500) | high for an EPYC |
| L3 cache | **256 MB per socket** (512 MB total) | 8 CCDs/socket → full fabric width |
| ISA | AVX2 + FMA. **No AVX-512, no VNNI, no AMX** | ⚠ weak prefill (see below) |
| Processor groups | **1 group, 64 LPs** | good — no Windows group-affinity headaches |

The 7F52 is a 16-core / 8-CCD part, i.e. only 2 cores per CCD. That is unusually
good for memory-bound work: each core gets a large share of fabric and L3, and
16 cores is roughly enough to saturate 8 memory channels on Rome.

## Memory — **changed since the last recorded state**

| Item | Value |
|---|---|
| Total | 128 GB (127.9 usable), 16 × 8 GB |
| Speed | **DDR4-3200** (`ConfiguredClockSpeed` 3200 on all 16) |
| Population | 16 ch total (8/socket), **1 DIMM per channel** |
| Vendors | 8 × Micron `9ASF1G72PZ-3G2E2/3G2R1` (socket 0), 8 × Kingston `9965690-051.A00G` (socket 1) |
| NUMA | **8 nodes × 16 GB** (NPS4 per socket × 2 sockets) |
| Free at scan | ~121 GB |

> ⚠ **This contradicts the older project notes.** Those recorded 11 unbranded
> "Nemix" no-SPD DIMMs that were unstable at 3200 and had to be pinned to 2933.
> All 16 sticks now report **valid SPD, vendor, part number and serial**, and all
> 16 run at **3200**. These are different physical modules — the RAM was replaced
> (and BIOS is back to Auto). Combined with 388 h uptime and 0 WHEA/7d, the
> "do not exceed 2933" rule appears **obsolete**. Worth one explicit confirmation
> before relying on it for long unattended runs.

### Bandwidth budget (this is the number that sets token rate)

- Theoretical: 3200 MT/s × 8 B × 8 ch = **204.8 GB/s per socket**, **409.6 GB/s** aggregate.
- **Measured 2026-08-02: 61.5 GB/s** (STREAM triad, 8 NUMA nodes, 64 threads). Full
  write-up in [../results/BANDWIDTH_FINDINGS.md](../results/BANDWIDTH_FINDINGS.md).
  Treat it as a **floor** — the kernel was scalar C# with no AVX2, so llama.cpp's tuned
  kernels should extract more. ~100 GB/s is a reasonable working assumption until
  `llama-bench` says otherwise.
- ⚠ **That bandwidth only appears with explicit NUMA placement.** Under default
  allocation the same benchmark measured a flat **~20 GB/s** — one node, 2 of 16
  channels — regardless of thread count. Getting NUMA placement wrong costs ~3×.

## GPU

**NVIDIA GeForce GTX 1080 Ti installed and verified 2026-08-12.** The active adapter
reports PnP status `OK`, 11,264 MiB VRAM, PCIe Gen3 x16, and NVIDIA driver `582.66`
(signed driver version `32.0.15.8266`). Post-update idle telemetry was 31 C, about
11 W, and P8. The new driver loaded without a reboot; Windows reported no pending
reboot and no WHEA errors.

Driver `582.66` is NVIDIA's Pascal security-maintenance package, not a current Game
Ready or Studio branch. The previous `572.16` package was exported before updating
to `C:\AI\driver-backups\nvidia-572.16`. A second, non-present GTX 1080 Ti PnP entry
from the earlier card installation remains in the device database; use `-PresentOnly`
or `nvidia-smi` when checking the installed card. Treat the node as GPU-capable.

## Storage

| Volume | Device | Size | Free |
|---|---|---|---|
| C: | WD_BLACK SN850X 1 TB NVMe (healthy) | 931 GB | **~200 GB** |
| D: | WD Elements USB HDD | 7.45 TB | **~5.1 TB** |

Model weights want to be on **C: (NVMe)** — they are read once into page cache at
load, and a 63 GB model off the USB HDD would take ~7 min to load vs ~30 s off NVMe.
The node AI-storage policy is now **C: only**. Do not use D: for models, service files,
caches, logs, or cold GGUF archives.

## Network — **the LAN assumption needs correcting**

The node has exactly one live NIC (Broadcom NetXtreme-E 10GBASE-T, `Ethernet`,
linked at 1 Gbps) carrying **two** addresses:

- `10.55.0.3/24` — the air-gapped CFD cluster (Linksys switch, no gateway, no internet)
- `192.168.104.50/24` — a **leftover** main-LAN address with a default route to `192.168.104.1`

That second address is configured but **goes nowhere**: the cable runs to the isolated
cluster switch, which is deliberately not uplinked to the main LAN. Confirmed —
`8.8.8.8:53` is unreachable and there is no working default route off the box.

So: **the EPYC is *not* on the same LAN as your other PC.** The only machine that can
reach it is the AI PC (`J_DESKTOP`), which is dual-homed:

```
other PC ──┐
           ├─ 192.168.104.0/24 (main LAN) ── J_DESKTOP (192.168.104.211)
           │                                      │  ASIX USB 1GbE
           │                                      └─ 10.55.0.1 ── Linksys ── 10.55.0.3 DUALEPYC
```

J_DESKTOP also has Tailscale (`100.124.235.51`). This shapes the access design —
see [ACCESS_ARCHITECTURE.md](ACCESS_ARCHITECTURE.md).

## Software already present

- Python 3.13.13 (`C:\Program Files\Python313`)
- MS-MPI v10.1, ANSYS v231/v251, STAR-CCM+ 18.02.008-R8, CFturbo
- OpenSSH server (22), WinRM (5985), RDP (3389) — all firewall-allowed
- **No** Ollama, llama.cpp, Docker, CUDA, or any inference runtime
- Existing SMB shares: `C$`, `D$`, and the STAR-CCM+ install dir

Scratch/tool convention on this box: `C:\Tools`, `C:\CFD` (the "no `C:\Users\ohara`"
rule applies to the 9950X box, not this one).

## Power / thermal state — **also changed**

| Item | Recorded previously | Now |
|---|---|---|
| Power plan | Balanced + `PROCTHROTTLEMAX 70` | Balanced, **`PROCTHROTTLEMAX` = 0x64 = 100%** |

The 70% CPU cap has been lifted. Full-tilt draw is ~630–650 W on a dedicated
main-breaker circuit, so power headroom is fine, but it does mean any load test now
runs unthrottled from the first step.

**Thermal governor for this workload:** LLM decode is bandwidth-bound, which per the
existing fan-profile work heats the **memory VRM and DIMMs**, not the CPUs. Govern on
`VR_DIMMG1_TEMP` (crit 120) and `DIMMG1_TEMP` (crit 87) via BMC Redfish at
`https://10.55.0.13/redfish/v1/Chassis/Self/Thermal`, not on CPU temp. The active
`cfd` fan profile already has a rising-temp VRM policy for exactly this.

## Scheduling conflict to design around

`powerctl-WatchIdle` (SYSTEM scheduled task, every 5 min) powers this node **off**
after ~10 min of idle. An LLM server that is loaded but not actively generating looks
idle to it. `C:\powerctl\NO_SHUTDOWN.flag` is **currently present**, so the box is
pinned awake right now — but that is a manual pin, not a solution. See the
architecture doc for the intended handling.
