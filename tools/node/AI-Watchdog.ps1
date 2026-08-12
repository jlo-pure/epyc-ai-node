# AI-Watchdog.ps1 — runs ON the node (SYSTEM scheduled task, every 2 min).
#
# Solves the two things that stop the inference server being safe to leave running:
#
#   1. CFD MUST WIN. A solver and llama-server contend for the SAME memory bandwidth. Even though
#      the Qwen3.6-27B Q5 model fits comfortably in RAM, co-residency would materially slow both.
#      So: solver appears -> stop llama-server immediately; solver gone for CooldownMinutes ->
#      bring it back.
#
#   2. powerctl MUST STILL BE ABLE TO POWER THE NODE DOWN. powerctl's Watch-Idle treats the node
#      as BUSY if `NO_SHUTDOWN.flag` exists. A loaded-but-waiting llama-server looks idle to it
#      (near-0% CPU), so without help the node would power off mid-session. But simply adding
#      llama-server to solver_processes would pin the node awake forever and defeat idle power
#      management entirely. Instead this gates on RECENT REQUEST ACTIVITY: flag on while the model
#      is actually being used, flag off after IdleGraceMinutes of no requests, letting powerctl do
#      its normal thing overnight.
#
# The flag we write is stamped 'auto:llm' so we never clobber a MANUAL pin the user set by hand.
#
# Server start is gated on C:\AI\AI_ENABLED.flag. Deliberately opt-in: the node may be woken for
# CFD, and the inference workload must never compete with a solver before the 2-minute yield check.

param(
  [string]$Root             = 'C:\AI',
  [string]$PowerctlRoot     = 'C:\powerctl',
  [string]$ModelPath        = 'C:\AI\models\qwen36-27b-Q5_K_M.gguf',
  [string]$RuntimeDir       = 'C:\AI\llamacpp-b10375-cuda12.4',
  [string]$ModelAlias       = 'qwen3.6-27b-q5-k-m',
  [int]$ContextSize         = 32768,
  [int]$ParallelSlots       = 1,
  [int]$FitTargetMiB        = 768,
  [int]$DecodeThreads       = 8,
  [int]$BatchThreads        = 48,
  [int]$IdleGraceMinutes    = 20,   # keep the node pinned this long after the last request
  [int]$CooldownMinutes     = 5,    # wait this long after a solver exits before restarting
  [int]$Port                = 8080
)

$ErrorActionPreference = 'Continue'
$stateFile = Join-Path $Root 'watchdog-state.json'
$logFile   = Join-Path $Root 'logs\watchdog.log'
$enableFlg = Join-Path $Root 'AI_ENABLED.flag'
$pinFlag   = Join-Path $PowerctlRoot 'NO_SHUTDOWN.flag'
$PIN_STAMP = 'auto:llm'

# Same list powerctl uses for this node.
$SOLVERS = @('fluent','fl_mpi','fl_process','cfx5solve','ansyswbu','starccm+','starccmw')

New-Item -ItemType Directory -Force (Join-Path $Root 'logs') | Out-Null
function Log($m){
  $line = "{0}  {1}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $m
  Add-Content -LiteralPath $logFile -Value $line
}

function Read-State {
  if(Test-Path -LiteralPath $stateFile){
    try { return Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json } catch { }
  }
  [pscustomobject]@{ LastTokens = -1; LastActivityUtc = $null; SolverSeenUtc = $null; Yielded = $false }
}
function Write-State($s){ $s | ConvertTo-Json | Set-Content -LiteralPath $stateFile -Encoding utf8 }

function Get-ServerProc { Get-Process llama-server -ErrorAction SilentlyContinue }

function Get-TokenCounter {
  # llama-server exposes Prometheus counters at /metrics (requires --metrics at launch).
  # Returns $null when unavailable so the caller can degrade safely rather than guess.
  try {
    $m = Invoke-RestMethod "http://127.0.0.1:$Port/metrics" -TimeoutSec 5 -ErrorAction Stop
    $total = 0; $found = $false
    foreach($line in ($m -split "`n")){
      if($line -match '^llamacpp:(prompt_tokens_total|tokens_predicted_total)\s+([0-9.]+)'){
        $total += [double]$Matches[2]; $found = $true
      }
    }
    if($found){ return $total }
  } catch { }
  return $null
}

function Start-Server {
  $modelRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($ModelPath))
  $runtimeRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($RuntimeDir))
  if($modelRoot -ine 'C:\'){
    Log "CANNOT START: node storage policy permits model files on C: only (got $ModelPath)"
    return
  }
  if($runtimeRoot -ine 'C:\'){
    Log "CANNOT START: node storage policy permits runtime files on C: only (got $RuntimeDir)"
    return
  }
  if(-not (Test-Path -LiteralPath $ModelPath)){ Log "CANNOT START: model missing at $ModelPath"; return }
  $serverExe = Join-Path $RuntimeDir 'llama-server.exe'
  if(-not (Test-Path -LiteralPath $serverExe)){ Log "CANNOT START: CUDA llama-server missing at $serverExe"; return }
  # Measured on this node on 2026-08-12: the 32k, one-slot auto-fit service selected 25/65
  # GPU layers, decoded at 2.70 tok/s, and used 8,549 MiB peak VRAM. A fixed -ngl 32 wins
  # the short-context benchmark but leaves too little room for the real 32k KV/context allocation.
  # --jinja is required for the Qwen3.6 chat template. --metrics drives the activity/power gate.
  # 32k leaves enough prompt budget for OpenClaw's standing tool/system prompt plus a 4096-token
  # response reserve. One slot avoids multiplying the 32k KV allocation on the 11 GiB GPU.
  $a = @('-m',$ModelPath,'--alias',$ModelAlias,'-c',$ContextSize,'--parallel',$ParallelSlots,
         '--threads',$DecodeThreads,'--threads-batch',$BatchThreads,
         '--fit-target',$FitTargetMiB,'--fit-ctx',$ContextSize,'--jinja',
         '--host','0.0.0.0','--port',$Port,'--metrics')
  Start-Process -FilePath $serverExe -ArgumentList $a `
    -RedirectStandardOutput (Join-Path $Root 'logs\server.out.log') `
    -RedirectStandardError  (Join-Path $Root 'logs\server.err.log') -WindowStyle Hidden
  Log "STARTED CUDA llama-server ($ModelAlias, -t $DecodeThreads, -tb $BatchThreads, ctx $ContextSize, slots $ParallelSlots, fit ${FitTargetMiB}MiB, port $Port)"
}

function Stop-Server($why){
  $p = Get-ServerProc
  if($p){ $p | Stop-Process -Force; Log "STOPPED llama-server -- $why" }
}

function Set-Pin {
  if(Test-Path -LiteralPath $pinFlag){
    $c = (Get-Content -LiteralPath $pinFlag -Raw -ErrorAction SilentlyContinue)
    if($c -notmatch [regex]::Escape($PIN_STAMP)){ return }   # manual pin -- leave it alone
  } else {
    Set-Content -LiteralPath $pinFlag -Value $PIN_STAMP -Encoding ascii
    Log "PIN set (recent LLM activity) -- node held awake"
  }
}
function Clear-Pin {
  if(-not (Test-Path -LiteralPath $pinFlag)){ return }
  $c = (Get-Content -LiteralPath $pinFlag -Raw -ErrorAction SilentlyContinue)
  if($c -match [regex]::Escape($PIN_STAMP)){
    Remove-Item -LiteralPath $pinFlag -Force
    Log "PIN cleared (no LLM activity for ${IdleGraceMinutes}m) -- powerctl may power down"
  }
  # A manual pin is left in place deliberately.
}

# ---------------- main ----------------
$now   = (Get-Date).ToUniversalTime()
$state = Read-State
$running = [bool](Get-ServerProc)

# --- 1. CFD priority -------------------------------------------------------
$solverHit = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $SOLVERS -contains $_.ProcessName })
if($solverHit.Count -gt 0){
  $names = ($solverHit | Select-Object -ExpandProperty ProcessName -Unique) -join ','
  $state.SolverSeenUtc = $now.ToString('o')
  if($running){ Stop-Server "CFD solver running ($names) -- yielding memory and bandwidth"; $running = $false }
  $state.Yielded = $true
  Clear-Pin                      # the solver itself keeps powerctl busy; we must not double-pin
  Write-State $state
  Log "YIELDED to solver ($names)"
  return
}

# --- 2. restart after the solver has been gone a while ---------------------
$canStart = Test-Path -LiteralPath $enableFlg
if($state.Yielded){
  $seen = if($state.SolverSeenUtc){ [datetime]::Parse($state.SolverSeenUtc).ToUniversalTime() } else { $now.AddYears(-1) }
  if(($now - $seen).TotalMinutes -lt $CooldownMinutes){
    Log ("waiting out solver cooldown ({0:N1}m / {1}m)" -f ($now-$seen).TotalMinutes,$CooldownMinutes)
    Write-State $state; return
  }
  $state.Yielded = $false
  Log "solver gone > ${CooldownMinutes}m -- clear to resume"
}

if(-not $running -and $canStart){ Start-Server; Write-State $state; return }
if(-not $running){ Log 'llama-server not running (AI_ENABLED.flag absent -- AI disabled)'; Write-State $state; return }

# --- 3. activity-gated power pin -------------------------------------------
$tok = Get-TokenCounter
if($null -eq $tok){
  # Metrics unreachable: server may still be loading. Do NOT pin -- failing open here would hold
  # the node awake indefinitely on a broken server, which is the worse failure.
  Log 'metrics unavailable (server loading or --metrics missing) -- not pinning'
  Write-State $state; return
}
if($state.LastTokens -lt 0 -or $tok -lt $state.LastTokens){
  # A fresh server resets its counters. If requests arrived before this first readable metrics
  # poll, a non-zero counter is itself evidence of recent activity and must pin the node.
  if($tok -gt 0){ $state.LastActivityUtc = $now.ToString('o') }
  $state.LastTokens = $tok
} elseif($tok -gt $state.LastTokens){
  $state.LastActivityUtc = $now.ToString('o')
  $state.LastTokens = $tok
}
$last = if($state.LastActivityUtc){ [datetime]::Parse($state.LastActivityUtc).ToUniversalTime() } else { $null }
if($last -and ($now - $last).TotalMinutes -lt $IdleGraceMinutes){
  Set-Pin
  Log ("active {0:N1}m ago (tokens={1}) -- pinned" -f ($now-$last).TotalMinutes,$tok)
} else {
  Clear-Pin
  $ago = if($last){ "{0:N0}m" -f ($now-$last).TotalMinutes } else { 'never' }
  Log "idle (last activity $ago, tokens=$tok) -- not pinned"
}
Write-State $state
