# Test-Ngram.ps1 — does n-gram speculation help on this box, where EAGLE3 hurt?
#
# EAGLE3 lost 29-46% because it paid TWO costs: producing drafts (its own sequential forward
# passes) and verifying them (batched compute, which Zen2 without AVX-512/VNNI/AMX is bad at).
# N-gram speculation removes the first cost entirely -- drafts come from a table lookup over
# recent context, essentially free -- so it only pays verification. That is a genuinely different
# proposition, not a rerun of the same idea.
#
# Two workloads, because n-gram speculation is entirely workload-dependent:
#   * ECHO  - output repeats large spans of the input (code edits, refactors). Best case.
#   * PROSE - freeform generation with no repetition. Worst case.
# Reporting only one of these would be misleading.
#
# Methodology carried over from the mistakes earlier in this project: LONG warmup so weights are
# resident (mmap faults lazily and an unwarmed run measures NVMe), INTERLEAVED configs (decode
# variance here is ~10%, enough to invent or hide an effect this size), and several samples each.

param(
  [string]$Model    = 'C:\AI\models\gpt-oss-120b-MXFP4.gguf',
  [string[]]$Specs  = @('none','ngram-cache','none','ngram-cache'),
  [int]$Ctx         = 8192,
  [int]$Port        = 8080,
  [int]$WarmTokens  = 300,
  [int]$GenTokens   = 128,
  [int]$Samples     = 2
)

$ErrorActionPreference='Stop'
$HOSTIP='10.55.0.3'
$secretsFile = if($env:DUALEPYC_SECRETS){ $env:DUALEPYC_SECRETS } else { Join-Path $env:USERPROFILE '.dualepyc\node_secrets.ps1' }
if(-not (Test-Path $secretsFile)){ Write-Error "Credentials file not found: $secretsFile"; exit 1 }
. $secretsFile
$cred = New-Object System.Management.Automation.PSCredential($HostUser,(ConvertTo-SecureString $HostPass -AsPlainText -Force))

# ECHO workload: a block of code the model is asked to reproduce with one small change, so most
# output tokens already appear in the prompt -- exactly what an n-gram drafter can predict.
$CODE = @'
def process(records, threshold):
    results = []
    for r in records:
        if r.value > threshold:
            results.append({"id": r.id, "value": r.value, "flag": True})
        else:
            results.append({"id": r.id, "value": r.value, "flag": False})
    return results
'@
$ECHO_PROMPT  = "Repeat the following Python function verbatim, changing only the name `process` to `filter_records`. Output only the code.`n`n$CODE"
$PROSE_PROMPT = 'Write a short original explanation of why memory bandwidth limits large language model inference on CPUs.'

function Invoke-Gen([string]$prompt,[int]$maxTok){
  $body = @{ model='local'; stream=$false; max_tokens=$maxTok; temperature=0
             messages=@(@{role='user'; content=$prompt}) } | ConvertTo-Json -Depth 5
  $sw=[Diagnostics.Stopwatch]::StartNew()
  $r = Invoke-RestMethod "http://${HOSTIP}:$Port/v1/chat/completions" -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 1800
  $sw.Stop()
  [pscustomobject]@{ Tok=$r.usage.completion_tokens; Sec=$sw.Elapsed.TotalSeconds
                     Tps=[math]::Round($r.usage.completion_tokens/$sw.Elapsed.TotalSeconds,2) }
}

$results=@()
foreach($spec in $Specs){
  Write-Host "`n=== spec-type: $spec ===" -ForegroundColor Cyan
  $s = New-PSSession -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate
  try {
    Invoke-Command -Session $s -ScriptBlock {
      Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
      Remove-Item -LiteralPath 'C:\AI\logs\server.err.log' -Force -ErrorAction SilentlyContinue
      Start-Sleep 2
    }
    Invoke-Command -Session $s -ArgumentList $Model,$Ctx,$Port,$spec -ScriptBlock {
      param($m,$ctx,$port,$spec)
      $a=@('-m',$m,'-c',$ctx,'--threads','16','--threads-batch','64','--host','0.0.0.0','--port',$port,'--metrics')
      if($spec -ne 'none'){ $a += @('--spec-type',$spec) }
      Start-Process 'C:\AI\llamacpp\llama-server.exe' -ArgumentList $a `
        -RedirectStandardOutput 'C:\AI\logs\server.out.log' -RedirectStandardError 'C:\AI\logs\server.err.log' -WindowStyle Hidden
    }
    $ready=$false
    foreach($i in 1..120){ Start-Sleep 5; try{ if((Invoke-RestMethod "http://${HOSTIP}:$Port/health" -TimeoutSec 5).status -eq 'ok'){$ready=$true;break} }catch{} }
    if(-not $ready){
      Write-Host '  server never healthy; stderr tail:' -ForegroundColor Red
      Invoke-Command -Session $s -ScriptBlock { Get-Content 'C:\AI\logs\server.err.log' -Tail 20 }
      continue
    }
    Write-Host '  long warmup ...' -NoNewline
    $w = Invoke-Gen $PROSE_PROMPT $WarmTokens
    Write-Host (" {0:N0}s" -f $w.Sec)

    foreach($wl in @(@{n='ECHO';p=$ECHO_PROMPT}, @{n='PROSE';p=$PROSE_PROMPT})){
      $rates=@()
      foreach($i in 1..$Samples){ $g = Invoke-Gen $wl.p $GenTokens; $rates += $g.Tps }
      $avg=[math]::Round(($rates|Measure-Object -Average).Average,2)
      Write-Host ("  {0,-6} {1} tok/s   (samples: {2})" -f $wl.n,$avg,($rates -join ', ')) -ForegroundColor Green
      $results += [pscustomobject]@{ Spec=$spec; Workload=$wl.n; TokPerSec=$avg }
    }
  }
  finally {
    Invoke-Command -Session $s -ScriptBlock { Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force }
    Remove-PSSession $s -ErrorAction SilentlyContinue
  }
}

Write-Host "`n=== SUMMARY (averaged across interleaved repeats) ===" -ForegroundColor Cyan
$agg = $results | Group-Object Spec,Workload | ForEach-Object {
  $p=$_.Name -split ', '
  [pscustomobject]@{ Spec=$p[0]; Workload=$p[1]; Runs=$_.Count
                     Mean=[math]::Round(($_.Group.TokPerSec|Measure-Object -Average).Average,2)
                     Min=($_.Group.TokPerSec|Measure-Object -Minimum).Minimum
                     Max=($_.Group.TokPerSec|Measure-Object -Maximum).Maximum }
}
$agg | Sort-Object Workload,Spec | Format-Table -AutoSize
foreach($wl in 'ECHO','PROSE'){
  $b = $agg | Where-Object {$_.Spec -eq 'none' -and $_.Workload -eq $wl}
  $n = $agg | Where-Object {$_.Spec -ne 'none' -and $_.Workload -eq $wl}
  if($b -and $n){ Write-Host ("{0,-6} ngram vs baseline: {1,6:N1}%" -f $wl, (($n.Mean/$b.Mean - 1)*100)) }
}
Write-Host "`nNOTE: differences smaller than the min/max spread within a mode are noise."
$results
