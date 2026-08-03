# Compare-PowerModes.ps1 — does the Windows power plan actually affect inference on this node?
#
# The node runs Balanced even though its build notes say High Performance was set in June.
# Balanced drops idle cores to PROCTHROTTLEMIN (5%) and permits core parking. Decode uses only
# 8-16 of 64 threads, so most of the machine is idle -- if unparking costs latency per token step,
# High Performance should win.
#
# But the opposite is also plausible: parking idle cores frees package power and thermal headroom
# for the cores doing work, so forcing 48 idle cores to stay clocked up could make decode WORSE.
# Busy cores already report full 3500 MHz under load, which argues Balanced is not costing us
# anything. Hence: measure, don't theorise.
#
# Uses llama-bench (more repeatable than the HTTP path) and tests BOTH phases, because they stress
# the machine differently -- decode is memory-bound on few threads, prefill is compute-bound on all
# 64, and the power plan could plausibly matter to one and not the other.

param(
  [string]$Model = 'C:\AI\models\gpt-oss-120b-MXFP4.gguf',
  [string[]]$Modes = @('Balanced','HighPerformance','MaxPerf'),
  [int]$DecodeThreads = 16,
  [int]$Reps = 3,
  [string]$RestoreTo = ''      # '' = leave whichever mode won; else force back to this
)

$ErrorActionPreference='Stop'
$HOSTIP='10.55.0.3'; $BMC='10.55.0.13'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$secretsFile = if($env:DUALEPYC_SECRETS){ $env:DUALEPYC_SECRETS } else { Join-Path $env:USERPROFILE '.dualepyc\node_secrets.ps1' }
if(-not (Test-Path $secretsFile)){ Write-Error "Credentials file not found: $secretsFile"; exit 1 }
. $secretsFile
$cred = New-Object System.Management.Automation.PSCredential($HostUser,(ConvertTo-SecureString $HostPass -AsPlainText -Force))

function Get-Temps {
  $raw = & curl.exe -s -k -u "$($BmcUser):$($BmcPass)" "https://$BMC/redfish/v1/Chassis/Self/Thermal"
  $j=$null; if($raw){ try{$j=$raw|ConvertFrom-Json}catch{} }
  if(-not $j -or -not $j.Temperatures){ return $null }
  function T($n){ ($j.Temperatures | Where-Object {$_.Name -eq $n}).ReadingCelsius }
  [pscustomobject]@{ CPU0=T 'CPU0_TEMP'; CPU1=T 'CPU1_TEMP'; VR1=T 'VR_DIMMG1_TEMP'; DM1=T 'DIMMG1_TEMP' }
}

$results=@()
foreach($m in $Modes){
  Write-Host "`n########## POWER MODE: $m ##########" -ForegroundColor Cyan
  & (Join-Path $here 'Set-NodePowerMode.ps1') -Mode $m | ForEach-Object { Write-Host "  $_" }
  Start-Sleep -Seconds 5

  $out = Invoke-Command -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate `
    -ArgumentList $Model,$DecodeThreads,$Reps -ScriptBlock {
      param($mdl,$t,$r)
      $ErrorActionPreference='Continue'
      # decode at its optimum, then prefill on all 64 -- the two phases stress the box differently
      $a = & 'C:\AI\llamacpp\llama-bench.exe' -m $mdl -t $t -p 0 -n 128 -r $r -o json --no-warmup 2>$null | Out-String
      $b = & 'C:\AI\llamacpp\llama-bench.exe' -m $mdl -t 64 -p 2048 -n 0 -r $r -o json --no-warmup 2>$null | Out-String
      @($a,$b)
    }

  $dec=$null; $pre=$null
  try { $dec = ($out[0] | ConvertFrom-Json)[0] } catch {}
  try { $pre = ($out[1] | ConvertFrom-Json)[0] } catch {}
  $tp = Get-Temps
  $row = [pscustomobject]@{
    Mode      = $m
    DecodeTps = if($dec){ [math]::Round($dec.avg_ts,2) } else { $null }
    DecodeSd  = if($dec){ [math]::Round($dec.stddev_ts,2) } else { $null }
    PrefillTps= if($pre){ [math]::Round($pre.avg_ts,2) } else { $null }
    CPU       = if($tp){ "$($tp.CPU0)/$($tp.CPU1)" } else { 'n/a' }
    VR_DIMM   = if($tp){ $tp.VR1 } else { 'n/a' }
  }
  Write-Host ("  decode {0} tok/s (sd {1})   prefill {2} tok/s   CPU {3}  VR {4}" -f `
     $row.DecodeTps,$row.DecodeSd,$row.PrefillTps,$row.CPU,$row.VR_DIMM) -ForegroundColor Green
  $results += $row
}

Write-Host "`n=== POWER MODE COMPARISON ===" -ForegroundColor Cyan
$results | Format-Table -AutoSize
# Average across repeats of the same mode -- a single pair of runs cannot separate a real
# power-plan effect from run-to-run variance, which on this box is ~10% for decode.
$byMode = $results | Group-Object Mode | ForEach-Object {
  [pscustomobject]@{
    Mode        = $_.Name
    Runs        = $_.Count
    DecodeMean  = [math]::Round(($_.Group.DecodeTps  | Measure-Object -Average).Average,2)
    DecodeMin   = [math]::Round(($_.Group.DecodeTps  | Measure-Object -Minimum).Minimum,2)
    DecodeMax   = [math]::Round(($_.Group.DecodeTps  | Measure-Object -Maximum).Maximum,2)
    PrefillMean = [math]::Round(($_.Group.PrefillTps | Measure-Object -Average).Average,2)
  }
}
Write-Host "`n--- averaged by mode ---"
$byMode | Format-Table -AutoSize
$base = $byMode | Where-Object {$_.Mode -eq 'Balanced'}
if($base -and $base.DecodeMean){
  foreach($r in ($byMode | Where-Object {$_.Mode -ne 'Balanced'})){
    $d = ($r.DecodeMean/$base.DecodeMean - 1) * 100
    $p = ($r.PrefillMean/$base.PrefillMean - 1) * 100
    Write-Host ("{0,-16} decode {1,6:N1}% | prefill {2,6:N1}%  vs Balanced" -f $r.Mode,$d,$p)
  }
  Write-Host "`nNOTE: treat differences smaller than the within-mode min/max spread as noise."
}
if($RestoreTo){
  Write-Host "`nrestoring power mode to $RestoreTo"
  & (Join-Path $here 'Set-NodePowerMode.ps1') -Mode $RestoreTo | ForEach-Object { Write-Host "  $_" }
}
$results
