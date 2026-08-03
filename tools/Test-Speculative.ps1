# Test-Speculative.ps1 — rigorous A/B of EAGLE3 speculative decoding on gpt-oss-120b.
#
# The first attempt showed only +15% (5.29 vs 4.60 tok/s), but that comparison was diluted: the
# server's working set was 35.9 GB against a 59 GB model, so both runs were still faulting weights
# in from NVMe during the timed generation. Page-fault time is a roughly FIXED cost that shrinks
# any measured speedup toward zero. It also depresses the absolute numbers well below the 8.14
# tok/s llama-bench reported.
#
# So this version:
#   * warms with a LONG generation (default 400 tokens) so MoE routing touches most experts and
#     the weights are actually resident before anything is timed,
#   * takes SEVERAL timed samples and reports each, since run-to-run variance here is a few percent,
#   * scrapes llama-server's own log for the draft acceptance rate -- the number that explains
#     whether speculation is working at all. Low acceptance = the draft is mispredicting and each
#     rejected token costs a wasted verify.

param(
  [string]$Model      = 'C:\AI\models\gpt-oss-120b-MXFP4.gguf',
  [string]$DraftModel = 'C:\AI\models\eagle3-gpt-oss-120b-Q8_0.gguf',
  [int[]]$DraftNMax   = @(0),      # 0 = llama.cpp default (3)
  [switch]$NoDraft,
  [int]$Ctx           = 8192,
  [int]$Threads       = 16,
  [int]$BatchThreads  = 64,
  [int]$Port          = 8080,
  [int]$WarmTokens    = 400,
  [int]$GenTokens     = 128,
  [int]$Samples       = 3
)

$ErrorActionPreference='Stop'
$HOSTIP='10.55.0.3'
$secretsFile = if($env:DUALEPYC_SECRETS){ $env:DUALEPYC_SECRETS } else { Join-Path $env:USERPROFILE '.dualepyc\node_secrets.ps1' }
if(-not (Test-Path $secretsFile)){ Write-Error "Credentials file not found: $secretsFile"; exit 1 }
. $secretsFile
$cred = New-Object System.Management.Automation.PSCredential($HostUser,(ConvertTo-SecureString $HostPass -AsPlainText -Force))

function Invoke-Gen {
  param([string]$Prompt,[int]$MaxTok)
  $body = @{ model='local'; stream=$false; max_tokens=$MaxTok; temperature=0
             messages=@(@{role='user'; content=$Prompt}) } | ConvertTo-Json -Depth 5
  $sw=[Diagnostics.Stopwatch]::StartNew()
  $r = Invoke-RestMethod "http://${HOSTIP}:$Port/v1/chat/completions" -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 1800
  $sw.Stop()
  [pscustomobject]@{ Tokens=$r.usage.completion_tokens; Seconds=$sw.Elapsed.TotalSeconds
                     TokPerSec=[math]::Round($r.usage.completion_tokens/$sw.Elapsed.TotalSeconds,2) }
}

function Run-Config {
  param([string]$Label,[bool]$UseDraft,[int]$NMax)
  Write-Host "`n=== $Label ===" -ForegroundColor Cyan
  $s = New-PSSession -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate
  try {
    Invoke-Command -Session $s -ScriptBlock {
      Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
      Remove-Item 'C:\AI\logs\server.err.log' -ErrorAction SilentlyContinue
      Start-Sleep 2
    }
    Invoke-Command -Session $s -ArgumentList $Model,$Ctx,$Threads,$BatchThreads,$Port,$UseDraft,$DraftModel,$NMax -ScriptBlock {
      param($m,$ctx,$t,$tb,$port,$ud,$dm,$nmax)
      $a=@('-m',$m,'-c',$ctx,'-t',$t,'-tb',$tb,'--host','0.0.0.0','--port',$port)
      if($ud){
        $a += @('--spec-draft-model',$dm,'--spec-type','draft-eagle3')
        if($nmax -gt 0){ $a += @('--spec-draft-n-max',$nmax) }
      }
      Start-Process 'C:\AI\llamacpp\llama-server.exe' -ArgumentList $a `
        -RedirectStandardOutput 'C:\AI\logs\server.out.log' -RedirectStandardError 'C:\AI\logs\server.err.log' -WindowStyle Hidden
    }
    $ready=$false
    foreach($i in 1..120){
      Start-Sleep 5
      try { if((Invoke-RestMethod "http://${HOSTIP}:$Port/health" -TimeoutSec 5).status -eq 'ok'){ $ready=$true; break } } catch {}
    }
    if(-not $ready){
      Write-Host '  server never healthy; stderr tail:' -ForegroundColor Red
      Invoke-Command -Session $s -ScriptBlock { Get-Content 'C:\AI\logs\server.err.log' -Tail 20 }
      return $null
    }

    Write-Host "  long warmup ($WarmTokens tok, touching MoE experts) ..." -NoNewline
    $w = Invoke-Gen -Prompt 'Explain in detail how DDR4 memory interleaving, NUMA topology, and CPU cache hierarchy interact to determine achievable memory bandwidth on a dual-socket server. Be thorough and specific.' -MaxTok $WarmTokens
    Write-Host (" {0:N0}s, {1} tok" -f $w.Seconds,$w.Tokens)
    $mem = Invoke-Command -Session $s -ScriptBlock {
      $p=Get-Process llama-server -ErrorAction SilentlyContinue
      [pscustomobject]@{ WS=[math]::Round($p.WorkingSet64/1GB,1)
                         Free=[math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory/1MB,1) }
    }
    Write-Host ("  after warmup: working set {0} GB | free RAM {1} GB" -f $mem.WS,$mem.Free) -ForegroundColor Yellow

    $rates=@()
    foreach($i in 1..$Samples){
      $g = Invoke-Gen -Prompt "Write a concise technical explanation of topic number ${i}: why memory bandwidth limits CPU inference for large language models." -MaxTok $GenTokens
      $rates += $g.TokPerSec
      Write-Host ("  sample {0}: {1} tok in {2:N1}s => {3} tok/s" -f $i,$g.Tokens,$g.Seconds,$g.TokPerSec)
    }
    $avg=[math]::Round(($rates|Measure-Object -Average).Average,2)
    $max=[math]::Round(($rates|Measure-Object -Maximum).Maximum,2)
    Write-Host ("  AVG {0} tok/s  (best {1})" -f $avg,$max) -ForegroundColor Green

    # llama.cpp reports speculative stats per slot; surface them so a low acceptance rate is visible.
    $spec = Invoke-Command -Session $s -ScriptBlock {
      (Get-Content 'C:\AI\logs\server.err.log' -ErrorAction SilentlyContinue |
        Select-String -Pattern 'draft|accept|spec' | Select-Object -Last 8) -join "`n"
    }
    if($spec){ Write-Host "  --- speculative stats from server log ---"; Write-Host "  $spec" }

    [pscustomobject]@{ Config=$Label; AvgTokPerSec=$avg; BestTokPerSec=$max; WorkingSetGB=$mem.WS; FreeRamGB=$mem.Free }
  }
  finally {
    Invoke-Command -Session $s -ScriptBlock { Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force }
    Remove-PSSession $s -ErrorAction SilentlyContinue
  }
}

$out=@()
$out += Run-Config -Label 'baseline (no speculation)' -UseDraft $false -NMax 0
if(-not $NoDraft){
  foreach($n in $DraftNMax){
    $lbl = if($n -gt 0){ "EAGLE3 n-max=$n" } else { 'EAGLE3 (default n-max=3)' }
    $out += Run-Config -Label $lbl -UseDraft $true -NMax $n
  }
}

Write-Host "`n=== SUMMARY ===" -ForegroundColor Cyan
$out | Where-Object {$_} | Format-Table -AutoSize
$base = ($out | Where-Object {$_.Config -like 'baseline*'}).AvgTokPerSec
foreach($r in ($out | Where-Object {$_ -and $_.Config -notlike 'baseline*'})){
  Write-Host ("{0}: {1:P0} vs baseline" -f $r.Config, ($r.AvgTokPerSec/$base - 1))
}
$out
