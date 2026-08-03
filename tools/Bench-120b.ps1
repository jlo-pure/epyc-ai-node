# Bench-120b.ps1 — benchmark gpt-oss-120b on DUALEPYC.
#
# Separate from Run-LlamaBench.ps1 because the 63 GB model changes the shape of the problem:
#   * It occupies half of RAM, so we check headroom before loading rather than discovering it
#     the hard way (thrashing a 63 GB mmap against page cache would look like a hang).
#   * Prefill is the open question. Decode extrapolates cleanly from the 20b result (bytes/token
#     tracks active params), but batched MoE prefill routes different tokens to different experts,
#     so a large fraction of all 117 B params get touched per batch -- it behaves much closer to a
#     dense model of the TOTAL size. That is why prefill gets the longer, more careful sweep.
#   * Thread counts are taken from what the 20b actually measured: decode peaks at 8 (one NUMA
#     node), prefill wants all 64.

param(
  [string]$Model = 'C:\AI\models\gpt-oss-120b-MXFP4.gguf',
  [string]$DecodeThreads = '4,8,12,16,24',
  [string]$PrefillCtx = '512,2048,8192',
  [int]$Reps = 2
)

$ErrorActionPreference='Stop'
$HOSTIP='10.55.0.3'; $BMC='10.55.0.13'
$LIM_VR=95; $LIM_DIMM=78; $LIM_CPU=80

$secretsFile = if($env:DUALEPYC_SECRETS){ $env:DUALEPYC_SECRETS } else { Join-Path $env:USERPROFILE '.dualepyc\node_secrets.ps1' }
if(-not (Test-Path $secretsFile)){ Write-Error "Credentials file not found: $secretsFile"; exit 1 }
. $secretsFile
$cred = New-Object System.Management.Automation.PSCredential($HostUser,(ConvertTo-SecureString $HostPass -AsPlainText -Force))

function Get-Sensors {
  $raw = & curl.exe -s -k -u "$($BmcUser):$($BmcPass)" "https://$BMC/redfish/v1/Chassis/Self/Thermal"
  $j=$null; if($raw){ try { $j=$raw|ConvertFrom-Json } catch { $j=$null } }
  if(-not $j -or -not $j.Temperatures){ return [pscustomobject]@{Valid=$false} }
  function T($n){ ($j.Temperatures | Where-Object {$_.Name -eq $n}).ReadingCelsius }
  $c0=T 'CPU0_TEMP'; $c1=T 'CPU1_TEMP'
  if($null -eq $c0 -or $null -eq $c1){ return [pscustomobject]@{Valid=$false} }
  [pscustomobject]@{ Valid=$true; CPU0=[double]$c0; CPU1=[double]$c1
    VR0=[double](T 'VR_DIMMG0_TEMP'); VR1=[double](T 'VR_DIMMG1_TEMP')
    DM0=[double](T 'DIMMG0_TEMP');    DM1=[double](T 'DIMMG1_TEMP') }
}
function Show-Row($tag,$r){
  if(-not $r.Valid){ Write-Host ("  {0,-9} <no sensor data>" -f $tag) -ForegroundColor Red; return }
  Write-Host ("  {0,-9} CPU={1}/{2}  VR_DIMM={3}/{4}  DIMM={5}/{6}" -f $tag,$r.CPU0,$r.CPU1,$r.VR0,$r.VR1,$r.DM0,$r.DM1)
}
function Test-Safe($r){
  if(-not $r.Valid){ return 'sensors unreadable' }
  if($r.VR0 -gt $LIM_VR   -or $r.VR1 -gt $LIM_VR)   { return "VR_DIMM > $LIM_VR C" }
  if($r.DM0 -gt $LIM_DIMM -or $r.DM1 -gt $LIM_DIMM) { return "DIMM > $LIM_DIMM C" }
  if($r.CPU0 -gt $LIM_CPU -or $r.CPU1 -gt $LIM_CPU) { return "CPU > $LIM_CPU C" }
  return $null
}

$b = Get-Sensors
if(-not $b.Valid){ Write-Error 'BMC sensors unreadable - refusing to run load blind.'; exit 1 }
Write-Host "=== gpt-oss-120b on DUALEPYC ===" -ForegroundColor Cyan
Show-Row 'BASELINE' $b

$s = New-PSSession -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate
try {
  $pre = Invoke-Command -Session $s -ArgumentList $Model -ScriptBlock {
    param($m)
    $os = Get-CimInstance Win32_OperatingSystem
    [pscustomobject]@{
      Exists   = Test-Path $m
      ModelGB  = if(Test-Path $m){ [math]::Round((Get-Item $m).Length/1GB,1) } else { 0 }
      FreeRamGB= [math]::Round($os.FreePhysicalMemory/1MB,1)
      TotalRamGB=[math]::Round($os.TotalVisibleMemorySize/1MB,1)
    }
  }
  if(-not $pre.Exists){ Write-Error "Model not found on node: $Model"; exit 1 }
  Write-Host ("  model {0} GB | free RAM {1} of {2} GB" -f $pre.ModelGB,$pre.FreeRamGB,$pre.TotalRamGB)
  if($pre.FreeRamGB -lt ($pre.ModelGB + 8)){
    Write-Host "  WARNING: less than model+8GB free. Expect page-cache thrashing." -ForegroundColor Red
  }

  Write-Host "`n### Decode sweep (threads $DecodeThreads, tg128)" -ForegroundColor Cyan
  Write-Host "  (first run also pays the 63 GB cold load from NVMe - be patient)"
  $out = Invoke-Command -Session $s -ArgumentList $Model,$DecodeThreads,$Reps -ScriptBlock {
    param($m,$t,$r)
    $ErrorActionPreference='Continue'
    & 'C:\AI\llamacpp\llama-bench.exe' -m $m -t $t -p 0 -n 128 -r $r -o json --no-warmup 2>$null | Out-String
  }
  $dec = @()
  try { $dec = ($out | ConvertFrom-Json) | ForEach-Object {
      [pscustomobject]@{ Kind='decode'; Threads=$_.n_threads; Test="tg$($_.n_gen)"; TokPerSec=[math]::Round($_.avg_ts,2); StdDev=[math]::Round($_.stddev_ts,2) } }
  } catch { Write-Host '  could not parse decode output' -ForegroundColor Red }
  $dec | Format-Table -AutoSize
  $a1 = Get-Sensors; Show-Row 'after' $a1
  $bad = Test-Safe $a1
  if($bad){ Write-Host "SAFETY ABORT: $bad" -ForegroundColor Red; return }

  Write-Host "`n### Prefill sweep (64 threads, ctx $PrefillCtx)" -ForegroundColor Cyan
  $out2 = Invoke-Command -Session $s -ArgumentList $Model,$PrefillCtx,$Reps -ScriptBlock {
    param($m,$p,$r)
    $ErrorActionPreference='Continue'
    & 'C:\AI\llamacpp\llama-bench.exe' -m $m -t 64 -p $p -n 0 -r $r -o json --no-warmup 2>$null | Out-String
  }
  $pf = @()
  try { $pf = ($out2 | ConvertFrom-Json) | ForEach-Object {
      [pscustomobject]@{ Kind='prefill'; Threads=64; Test="pp$($_.n_prompt)"; TokPerSec=[math]::Round($_.avg_ts,2)
                         SecToFirstTok=[math]::Round($_.n_prompt/$_.avg_ts,1) } }
  } catch { Write-Host '  could not parse prefill output' -ForegroundColor Red }
  $pf | Format-Table -AutoSize
  $a2 = Get-Sensors; Show-Row 'after' $a2

  Write-Host "`n=== SUMMARY ===" -ForegroundColor Cyan
  $bestD = $dec | Sort-Object TokPerSec -Descending | Select-Object -First 1
  if($bestD){ Write-Host ("Peak decode : {0} tok/s at {1} threads" -f $bestD.TokPerSec,$bestD.Threads) -ForegroundColor Green }
  $pf | ForEach-Object { Write-Host ("{0,-9} {1,7:N1} tok/s => {2,6:N1} s to first token" -f $_.Test,$_.TokPerSec,$_.SecToFirstTok) -ForegroundColor Green }
  @($dec) + @($pf)
}
finally { Remove-PSSession $s -ErrorAction SilentlyContinue }
