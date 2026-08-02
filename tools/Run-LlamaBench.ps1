# Run-LlamaBench.ps1 — real inference benchmark on DUALEPYC via llama.cpp's llama-bench.
#
# Replaces the derived token-rate estimates with measured prompt-processing (pp) and
# token-generation (tg) rates. pp is the number that decides whether this node is usable for
# agentic work in OpenClaw: decode is bandwidth-bound and fine here, but prefill is compute-bound
# and Zen2 has no AVX-512/VNNI/AMX.
#
# Follows the node's thermal-ramp rule: thread count steps up gradually, BMC Redfish temps are
# read between every step, and unreadable sensors abort (fail closed) rather than running blind.
# Governs on VR_DIMM/DIMM, which is where bandwidth-bound load actually shows up — CPU temp stays
# deceptively cool.

param(
  [string]$Model = 'C:\AI\models\gpt-oss-20b-MXFP4.gguf',
  [int[]]$ThreadSteps = @(16,32,48,64),
  [int]$Reps = 3,
  [string]$Tag = 'gpt-oss-20b'
)

$ErrorActionPreference = 'Stop'
$HOSTIP='10.55.0.3'; $BMC='10.55.0.13'
$LIM_VR=95; $LIM_DIMM=78; $LIM_CPU=80
$EXE = 'C:\AI\llamacpp\llama-bench.exe'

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

# One llama-bench invocation on the node; returns its parsed JSON rows.
function Invoke-Bench {
  param($Session,[string]$ExtraArgs,[int]$Threads,[string]$PromptArgs)
  $out = Invoke-Command -Session $Session -ArgumentList $EXE,$Model,$Threads,$Reps,$ExtraArgs,$PromptArgs -ScriptBlock {
    param($exe,$model,$t,$r,$extra,$pa)
    $argList = @('-m',$model,'-t',$t,'-r',$r,'-o','json','--no-warmup')
    if($pa){    $argList += $pa.Split(' ')    }
    if($extra){ $argList += $extra.Split(' ') }
    $ErrorActionPreference='Continue'
    & $exe @argList 2>$null | Out-String
  }
  if(-not $out){ return @() }
  try { return ($out | ConvertFrom-Json) } catch { Write-Host "  (could not parse llama-bench output)" -ForegroundColor Red; return @() }
}
function Add-Rows {
  param($Rows,$Label,$Threads,$Sensors)
  $acc = @()
  foreach($row in $Rows){
    $acc += [pscustomobject]@{
      Config  = $Label
      Threads = $Threads
      Test    = if($row.n_prompt -gt 0){ "pp$($row.n_prompt)" } else { "tg$($row.n_gen)" }
      TokPerSec = [math]::Round($row.avg_ts,2)
      StdDev  = [math]::Round($row.stddev_ts,2)
      VR      = if($Sensors.Valid){ "{0}/{1}" -f $Sensors.VR0,$Sensors.VR1 } else { 'n/a' }
      DIMM    = if($Sensors.Valid){ "{0}/{1}" -f $Sensors.DM0,$Sensors.DM1 } else { 'n/a' }
      CPU     = if($Sensors.Valid){ "{0}/{1}" -f $Sensors.CPU0,$Sensors.CPU1 } else { 'n/a' }
    }
  }
  return $acc
}

Write-Host "=== llama-bench on DUALEPYC : $Tag ===" -ForegroundColor Cyan
$base = Get-Sensors; Show-Row 'BASELINE' $base
if(-not $base.Valid){ Write-Error 'BMC sensors unreadable - refusing to run load blind.'; exit 1 }

$s = New-PSSession -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate
$all = @()
try {
  $ok = Invoke-Command -Session $s -ArgumentList $Model -ScriptBlock { param($m) Test-Path $m }
  if(-not $ok){ Write-Error "Model not found on node: $Model"; exit 1 }

  # --- Stage 1: thread ramp, standard pp512 / tg128 ---
  Write-Host "`n### Stage 1 - thread ramp (pp512 / tg128)" -ForegroundColor Cyan
  foreach($t in $ThreadSteps){
    Write-Host "`n-- $t threads --" -ForegroundColor Yellow
    $rows = Invoke-Bench -Session $s -Threads $t -ExtraArgs '' -PromptArgs '-p 512 -n 128'
    $after = Get-Sensors
    foreach($r in $rows){
      $kind = if($r.n_prompt -gt 0){"pp$($r.n_prompt)"} else {"tg$($r.n_gen)"}
      Write-Host ("  {0,-8} {1,8:N2} tok/s" -f $kind,$r.avg_ts) -ForegroundColor Green
    }
    Show-Row 'after' $after
    $all += Add-Rows -Rows $rows -Label "t$t" -Threads $t -Sensors $after
    $bad = Test-Safe $after
    if($bad){ Write-Host "SAFETY ABORT: $bad" -ForegroundColor Red; break }
  }

  # --- Stage 2: does --numa distribute do anything on Windows? ---
  # The synthetic bandwidth test showed NUMA placement is worth ~3x on this box, so this is the
  # single highest-leverage flag. llama.cpp's NUMA handling is Linux-centric, so it may be a no-op
  # here -- worth knowing either way.
  $bestT = ($all | Where-Object {$_.Test -like 'tg*'} | Sort-Object TokPerSec -Descending | Select-Object -First 1).Threads
  if(-not $bestT){ $bestT = 64 }
  Write-Host "`n### Stage 2 - --numa distribute at $bestT threads" -ForegroundColor Cyan
  $rows = Invoke-Bench -Session $s -Threads $bestT -ExtraArgs '--numa distribute' -PromptArgs '-p 512 -n 128'
  $after = Get-Sensors
  foreach($r in $rows){
    $kind = if($r.n_prompt -gt 0){"pp$($r.n_prompt)"} else {"tg$($r.n_gen)"}
    Write-Host ("  {0,-8} {1,8:N2} tok/s" -f $kind,$r.avg_ts) -ForegroundColor Green
  }
  Show-Row 'after' $after
  $all += Add-Rows -Rows $rows -Label "t$bestT+numa" -Threads $bestT -Sensors $after

  # --- Stage 3: THE question for OpenClaw - how does prefill scale with context? ---
  # Must use the best PREFILL thread count, which on this box is the opposite end of the ramp from
  # the decode optimum (prefill is compute-bound and scales with cores; decode is memory-bound and
  # peaks low). Picking $bestT here -- the decode winner -- measured prefill ~2.3x too slow.
  $bestPP = ($all | Where-Object {$_.Test -like 'pp*'} | Sort-Object TokPerSec -Descending | Select-Object -First 1).Threads
  if(-not $bestPP){ $bestPP = 64 }
  if(-not (Test-Safe $after)){
    Write-Host "`n### Stage 3 - prefill at realistic agentic context sizes ($bestPP threads)" -ForegroundColor Cyan
    $rows = Invoke-Bench -Session $s -Threads $bestPP -ExtraArgs '' -PromptArgs '-p 2048,8192,16384 -n 0'
    $after2 = Get-Sensors
    foreach($r in $rows){
      $secs = if($r.avg_ts -gt 0){ $r.n_prompt / $r.avg_ts } else { 0 }
      Write-Host ("  pp{0,-6} {1,8:N2} tok/s  => {2,6:N1} s to first token" -f $r.n_prompt,$r.avg_ts,$secs) -ForegroundColor Green
    }
    Show-Row 'after' $after2
    $all += Add-Rows -Rows $rows -Label 'prefill-scan' -Threads $bestPP -Sensors $after2
  }
}
finally { Remove-PSSession $s -ErrorAction SilentlyContinue }

Write-Host "`n=== RESULTS ($Tag) ===" -ForegroundColor Cyan
$all | Format-Table -AutoSize
$all
