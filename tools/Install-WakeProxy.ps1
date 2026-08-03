<#
.SYNOPSIS
  Register (or remove) the EPYC wake proxy as a logon scheduled task on J_DESKTOP.

.DESCRIPTION
  wake_proxy.py has to be running whenever OpenClaw is used, otherwise OpenClaw is pointed at
  a dead local port -- which is a worse failure than pointing straight at a sleeping node.
  This registers it to start at logon and stay up.

  Runs as the INTERACTIVE USER, not SYSTEM. It needs to read powerctl's secrets.local.json to
  drive the BMC, and keeping it in the user's context avoids granting SYSTEM a reason to hold
  those credentials. Loopback binding works the same either way.

.EXAMPLE
  powershell -NoProfile -File Install-WakeProxy.ps1 -Status
  powershell -NoProfile -File Install-WakeProxy.ps1 -Install
  powershell -NoProfile -File Install-WakeProxy.ps1 -Remove
#>
[CmdletBinding()]
param(
  [switch]$Install,
  [switch]$Remove,
  [switch]$Status
)
$ErrorActionPreference = 'Stop'

$TaskName = 'EPYC-WakeProxy'
$Script   = 'C:\AI_projects\epyc-ai-node\tools\wake_proxy.py'
$LogDir   = 'C:\AI_projects\epyc-ai-node\logs'
$LogFile  = Join-Path $LogDir 'wake_proxy.log'

function Get-PythonPath {
  $c = Get-Command python.exe -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  $fallback = "$env:LOCALAPPDATA\Programs\Python\Python313\python.exe"
  if (Test-Path $fallback) { return $fallback }
  throw "python.exe not found on PATH and not at $fallback"
}

if ($Status) {
  $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
  if (-not $t) { "task '$TaskName' : NOT REGISTERED" }
  else {
    "task '$TaskName' : $($t.State)"
    $info = Get-ScheduledTaskInfo -TaskName $TaskName
    "last run        : $($info.LastRunTime)  (result $($info.LastTaskResult))"
  }
  # Liveness is the thing that actually matters -- a "Ready" task can still have a dead process.
  try {
    $h = Invoke-RestMethod 'http://127.0.0.1:8081/_proxy/health' -TimeoutSec 3
    "proxy responding: yes (node_up=$($h.node_up))"
  } catch { "proxy responding: NO" }
  return
}

if ($Remove) {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  "removed scheduled task '$TaskName' (a proxy already running is left alone; stop it manually)"
  return
}

if (-not $Install) { "Nothing to do. Pass -Install, -Remove, or -Status."; return }

if (-not (Test-Path $Script)) { throw "wake_proxy.py not found at $Script" }
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }

$python = Get-PythonPath
"python: $python"

# cmd /c wrapper purely to get stdout+stderr into a log file; the task action itself cannot
# redirect. Append (>>) so a restart loop does not erase the evidence of why it restarted.
$argline = "/c """"$python"" ""$Script"" >> ""$LogFile"" 2>&1"""

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue

$action  = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument $argline
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
              -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
              -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
  -Principal $principal -Settings $settings -Description 'Wake-on-demand reverse proxy for the dual-EPYC inference node' | Out-Null

"registered '$TaskName' (at logon, as $env:USERNAME)"
"log: $LogFile"
"start it now with:  Start-ScheduledTask -TaskName $TaskName"
