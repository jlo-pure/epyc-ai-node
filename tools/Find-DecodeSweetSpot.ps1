# Find-DecodeSweetSpot.ps1 — locate the thread count that maximises DECODE throughput.
#
# The main matrix showed decode getting *slower* as threads increase (13.15 tok/s at 16 threads
# down to 10.83 at 64) while prefill kept climbing. Decode is memory-bound, so past the point where
# the memory controllers saturate, extra threads only add cross-socket traffic and contention.
# The peak was at the bottom of that sweep, so the real optimum may be lower still — this probes
# below 16.
#
# llama-bench accepts comma-separated values for -t, so the whole sweep is one invocation and one
# model load. -p 0 skips prefill entirely; we only care about tg here.

param(
  [string]$Model = 'C:\AI\models\gpt-oss-20b-MXFP4.gguf',
  [string]$Threads = '2,4,6,8,12,16,20,24,32',
  [int]$Reps = 3,
  [int]$Gen = 128
)

$ErrorActionPreference='Stop'
$HOSTIP='10.55.0.3'; $BMC='10.55.0.13'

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

$b = Get-Sensors
if(-not $b.Valid){ Write-Error 'BMC sensors unreadable - refusing to run load blind.'; exit 1 }
Write-Host ("BASELINE  CPU={0}/{1}  VR_DIMM={2}/{3}  DIMM={4}/{5}" -f $b.CPU0,$b.CPU1,$b.VR0,$b.VR1,$b.DM0,$b.DM1)
Write-Host "Decode sweep: threads = $Threads, tg$Gen, $Reps reps`n" -ForegroundColor Cyan

$cred2 = $cred
$out = Invoke-Command -ComputerName $HOSTIP -Credential $cred2 -Authentication Negotiate `
  -ArgumentList $Model,$Threads,$Reps,$Gen -ScriptBlock {
  param($m,$t,$r,$g)
  $ErrorActionPreference='Continue'
  & 'C:\AI\llamacpp\llama-bench.exe' -m $m -t $t -r $r -p 0 -n $g -o json --no-warmup 2>$null | Out-String
}

$rows = $out | ConvertFrom-Json
$res = $rows | ForEach-Object {
  [pscustomobject]@{ Threads=$_.n_threads; TokPerSec=[math]::Round($_.avg_ts,2); StdDev=[math]::Round($_.stddev_ts,2) }
}
$res | Sort-Object Threads | Format-Table -AutoSize

$a = Get-Sensors
Write-Host ("AFTER     CPU={0}/{1}  VR_DIMM={2}/{3}  DIMM={4}/{5}" -f $a.CPU0,$a.CPU1,$a.VR0,$a.VR1,$a.DM0,$a.DM1)
$best = $res | Sort-Object TokPerSec -Descending | Select-Object -First 1
Write-Host ("`nPeak decode: {0} tok/s at {1} threads" -f $best.TokPerSec,$best.Threads) -ForegroundColor Green
$res
