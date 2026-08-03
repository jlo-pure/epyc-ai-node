# Test-ServerConfig.ps1 — stand up llama-server on the node and measure real memory + throughput.
#
# llama-bench measures the engine; this measures the thing we will actually deploy, over the same
# OpenAI-compatible API OpenClaw will use. It also settles the repack question:
#
# llama.cpp repacks quantized weights into an AVX2-friendly layout by default, which creates a
# SECOND copy alongside the mmap'd originals. On gpt-oss-120b that pushed the working set to
# ~115 GB of 128 GB, leaving ~6 GB of headroom -- too thin to run a server with a real context.
# `--no-repack` should roughly halve that, at some cost in speed. This measures both sides so the
# trade-off is a number, not a guess.

param(
  [string]$Model   = 'C:\AI\models\gpt-oss-120b-MXFP4.gguf',
  [int]$Ctx        = 16384,
  [int]$Threads    = 16,
  [int]$BatchThreads = 64,
  [int]$Port       = 8080,
  [switch]$NoRepack,
  [int]$GenTokens  = 96,
  # Speculative decoding. On a bandwidth-bound CPU this is worth more than on a GPU: decode cost is
  # dominated by streaming the weights once per forward pass, and speculation verifies several
  # drafted tokens in ONE pass, so accepted tokens are close to free.
  [string]$DraftModel = '',
  [string]$SpecType   = 'draft-eagle3',
  [int]$DraftMax      = 0        # 0 = leave at llama.cpp's default (3)
)

$ErrorActionPreference='Stop'
$HOSTIP='10.55.0.3'
$secretsFile = if($env:DUALEPYC_SECRETS){ $env:DUALEPYC_SECRETS } else { Join-Path $env:USERPROFILE '.dualepyc\node_secrets.ps1' }
if(-not (Test-Path $secretsFile)){ Write-Error "Credentials file not found: $secretsFile"; exit 1 }
. $secretsFile
$cred = New-Object System.Management.Automation.PSCredential($HostUser,(ConvertTo-SecureString $HostPass -AsPlainText -Force))

$repackLabel = if($NoRepack){ 'NO-repack' } else { 'repack (default)' }
if($DraftModel){ $repackLabel += " + $SpecType" }
Write-Host "=== llama-server test: $repackLabel, ctx $Ctx, -t $Threads -tb $BatchThreads ===" -ForegroundColor Cyan

$s = New-PSSession -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate
try {
  # Always start from a clean slate; a stale server would silently answer with the wrong config.
  Invoke-Command -Session $s -ScriptBlock {
    Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep 2
  }

  Invoke-Command -Session $s -ArgumentList $Model,$Ctx,$Threads,$BatchThreads,$Port,[bool]$NoRepack,$DraftModel,$SpecType,$DraftMax -ScriptBlock {
    param($m,$ctx,$t,$tb,$port,$nr,$dm,$st,$dmax)
    $a = @('-m',$m,'-c',$ctx,'-t',$t,'-tb',$tb,'--host','0.0.0.0','--port',$port,'--cache-reuse','256')
    if($nr){ $a += '--no-repack' }
    if($dm){
      $a += @('--spec-draft-model',$dm,'--spec-type',$st)
      if($dmax -gt 0){ $a += @('--spec-draft-n-max',$dmax) }
    }
    # Detached, with its own log, so it outlives this WinRM session.
    Start-Process -FilePath 'C:\AI\llamacpp\llama-server.exe' -ArgumentList $a `
      -RedirectStandardOutput 'C:\AI\logs\server.out.log' -RedirectStandardError 'C:\AI\logs\server.err.log' `
      -WindowStyle Hidden
  }

  Write-Host '  waiting for /health ...' -NoNewline
  $ready=$false
  foreach($i in 1..120){
    Start-Sleep -Seconds 5
    try {
      $h = Invoke-RestMethod "http://${HOSTIP}:$Port/health" -TimeoutSec 5 -ErrorAction Stop
      if($h.status -eq 'ok'){ $ready=$true; break }
    } catch { }
    Write-Host '.' -NoNewline
  }
  Write-Host ''
  if(-not $ready){
    Write-Host '  server never became healthy - tail of stderr:' -ForegroundColor Red
    Invoke-Command -Session $s -ScriptBlock { Get-Content 'C:\AI\logs\server.err.log' -Tail 25 }
    return
  }

  # WARMUP -- essential, not optional. With mmap the weights are faulted in lazily, so the first
  # generation is really measuring NVMe read speed, not inference. An unwarmed --no-repack run
  # measured 2.80 tok/s purely because it was paging in ~60 GB while generating.
  Write-Host '  warmup (faulting weights into page cache) ...' -NoNewline
  $warm = @{ model='local'; stream=$false; max_tokens=16; temperature=0
             messages=@(@{role='user'; content='Say hello.'}) } | ConvertTo-Json -Depth 5
  $wsw=[Diagnostics.Stopwatch]::StartNew()
  try { $null = Invoke-RestMethod "http://${HOSTIP}:$Port/v1/chat/completions" -Method Post -Body $warm -ContentType 'application/json' -TimeoutSec 900 } catch { }
  $wsw.Stop()
  Write-Host (" {0:N0} s" -f $wsw.Elapsed.TotalSeconds)

  $mem = Invoke-Command -Session $s -ScriptBlock {
    $p = Get-Process llama-server -ErrorAction SilentlyContinue
    $os = Get-CimInstance Win32_OperatingSystem
    [pscustomobject]@{
      WorkingSetGB = if($p){ [math]::Round($p.WorkingSet64/1GB,1) } else { 0 }
      PrivateGB    = if($p){ [math]::Round($p.PrivateMemorySize64/1GB,1) } else { 0 }
      FreeRamGB    = [math]::Round($os.FreePhysicalMemory/1MB,1)
    }
  }
  Write-Host ("  working set {0} GB | private {1} GB | free RAM {2} GB" -f $mem.WorkingSetGB,$mem.PrivateGB,$mem.FreeRamGB) -ForegroundColor Yellow

  # Timed generation over the OpenAI-compatible endpoint OpenClaw will use.
  $body = @{
    model='local'; stream=$false; max_tokens=$GenTokens; temperature=0
    messages=@(@{role='user'; content='Write a short paragraph explaining what memory bandwidth is.'})
  } | ConvertTo-Json -Depth 5
  $sw=[Diagnostics.Stopwatch]::StartNew()
  $r = Invoke-RestMethod "http://${HOSTIP}:$Port/v1/chat/completions" -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 600
  $sw.Stop()
  $ct = $r.usage.completion_tokens; $pt = $r.usage.prompt_tokens
  $tps = if($sw.Elapsed.TotalSeconds -gt 0){ $ct/$sw.Elapsed.TotalSeconds } else { 0 }
  Write-Host ("  generated {0} tok in {1:N1} s  => {2:N2} tok/s end-to-end (prompt {3} tok)" -f $ct,$sw.Elapsed.TotalSeconds,$tps,$pt) -ForegroundColor Green
  Write-Host ("  sample: " + ($r.choices[0].message.content -replace '\s+',' ').Substring(0,[Math]::Min(110,$r.choices[0].message.content.Length)) + '...')

  [pscustomobject]@{ Config=$repackLabel; WorkingSetGB=$mem.WorkingSetGB; FreeRamGB=$mem.FreeRamGB
                     TokPerSec=[math]::Round($tps,2); GenTokens=$ct }
}
finally {
  Invoke-Command -Session $s -ScriptBlock { Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force }
  Remove-PSSession $s -ErrorAction SilentlyContinue
}
