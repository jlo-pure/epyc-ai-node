# Set-NodePowerMode.ps1 — read or set the Windows power/performance profile on DUALEPYC.
#
# NOTE: this is NOT the same thing as `powerctl` (C:\AI_projects\_tools\powerctl), which controls
# whether the node is POWERED ON (WoL / BMC / idle auto-shutdown). This controls how the CPU
# behaves once it is running. They are complementary; neither replaces the other.
#
# Why it might matter for inference: the node currently runs the **Balanced** plan, although the
# node's own build notes say it was set to High Performance back in June -- something reverted it.
# Balanced permits core parking and drops idle cores to PROCTHROTTLEMIN (5%). Decode only uses
# 8-16 of 64 threads, so most of the machine is idle and parked; if the scheduler has to unpark a
# core on each token step, that is latency the benchmark would see.
#
# Counter-argument, which is why this needs measuring rather than assuming: busy cores already
# report full 3500 MHz under load, and parking idle cores is *correct* -- it leaves thermal and
# power headroom for the cores doing work. High Performance could plausibly make decode slightly
# WORSE by keeping 48 idle cores clocked up and stealing package power budget.
#
# Modes:
#   Balanced        - current state, the baseline
#   HighPerformance - no parking, PROCTHROTTLEMIN=100
#   MaxPerf         - High Performance + explicitly unhide and disable core parking
#                     (CPMINCORES=100), + disable idle states. Most aggressive.

param(
  [ValidateSet('Report','Balanced','HighPerformance','MaxPerf')]
  [string]$Mode = 'Report'
)

$ErrorActionPreference='Stop'
$HOSTIP='10.55.0.3'
$secretsFile = if($env:DUALEPYC_SECRETS){ $env:DUALEPYC_SECRETS } else { Join-Path $env:USERPROFILE '.dualepyc\node_secrets.ps1' }
if(-not (Test-Path $secretsFile)){ Write-Error "Credentials file not found: $secretsFile"; exit 1 }
. $secretsFile
$cred = New-Object System.Management.Automation.PSCredential($HostUser,(ConvertTo-SecureString $HostPass -AsPlainText -Force))

$GUID_BALANCED = '381b4222-f694-41f0-9685-ff5bb260df2e'
$GUID_HIGHPERF = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'

Invoke-Command -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate `
  -ArgumentList $Mode,$GUID_BALANCED,$GUID_HIGHPERF -ScriptBlock {
  param($mode,$gBal,$gHigh)
  $ErrorActionPreference='Continue'

  function Show-State {
    "  active plan : " + ((powercfg /getactivescheme) -replace '^.*\(','' -replace '\)$','')
    foreach($s in @('PROCTHROTTLEMAX','PROCTHROTTLEMIN','CPMINCORES','CPMAXCORES','PERFBOOSTMODE')){
      $o = powercfg /query SCHEME_CURRENT SUB_PROCESSOR $s 2>$null | Select-String 'Current AC Power Setting Index'
      if($o){ "  {0,-16} {1}" -f $s,($o.ToString().Split(':')[-1].Trim()) } else { "  {0,-16} (hidden)" -f $s }
    }
    Get-CimInstance Win32_Processor | ForEach-Object { "  {0}: {1} / {2} MHz" -f $_.SocketDesignation,$_.CurrentClockSpeed,$_.MaxClockSpeed }
  }

  if($mode -eq 'Report'){ "=== current ==="; Show-State; return }

  # Core-parking and boost knobs are hidden by default on Server 2019; unhide before setting.
  $SUB='54533251-82be-4824-96c1-47b60b740d00'
  foreach($g in @('0cc5b647-c1df-4637-891a-dec35c318583',   # CPMINCORES
                  'ea062031-0e34-4ff1-9b6d-eb1059334028',   # CPMAXCORES
                  'be337238-0d82-4146-a960-4f3749d470c7')){ # PERFBOOSTMODE
    powercfg -attributes $SUB $g -ATTRIB_HIDE | Out-Null
  }

  switch($mode){
    'Balanced' {
      powercfg /setactive $gBal | Out-Null
      powercfg /setacvalueindex $gBal SUB_PROCESSOR PROCTHROTTLEMAX 100 | Out-Null
    }
    'HighPerformance' {
      powercfg /setactive $gHigh | Out-Null
      powercfg /setacvalueindex $gHigh SUB_PROCESSOR PROCTHROTTLEMAX 100 | Out-Null
      powercfg /setacvalueindex $gHigh SUB_PROCESSOR PROCTHROTTLEMIN 100 | Out-Null
    }
    'MaxPerf' {
      powercfg /setactive $gHigh | Out-Null
      powercfg /setacvalueindex $gHigh SUB_PROCESSOR PROCTHROTTLEMAX 100 | Out-Null
      powercfg /setacvalueindex $gHigh SUB_PROCESSOR PROCTHROTTLEMIN 100 | Out-Null
      powercfg /setacvalueindex $gHigh SUB_PROCESSOR CPMINCORES 100 | Out-Null   # no core parking
      powercfg /setacvalueindex $gHigh SUB_PROCESSOR PERFBOOSTMODE 2 | Out-Null  # aggressive boost
    }
  }
  powercfg /setactive SCHEME_CURRENT | Out-Null
  "=== after setting '$mode' ==="
  Show-State
}
