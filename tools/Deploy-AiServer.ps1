# Deploy-AiServer.ps1 — install the inference server + watchdog onto DUALEPYC. Run from the AI PC.
#
# Registers AI-Watchdog.ps1 as a SYSTEM scheduled task (every 2 min + at startup) which:
#   * stops llama-server the moment a CFD solver appears, and restarts it after a cooldown
#   * pins/unpins powerctl's NO_SHUTDOWN.flag based on RECENT REQUEST ACTIVITY, so the node can
#     still power itself down overnight instead of being held awake forever
#
# Idempotent. Use -Enable / -Disable to toggle whether the server is allowed to run at all.
# It is OFF by default because the node may be woken for CFD and inference must not contend with
# a solver before the watchdog's first scheduled check.

param(
  [switch]$Enable,
  [switch]$Disable,
  [switch]$Status,
  [switch]$Remove,
  [int]$IntervalMinutes = 2
)

$ErrorActionPreference='Stop'
$HOSTIP='10.55.0.3'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$secretsFile = if($env:DUALEPYC_SECRETS){ $env:DUALEPYC_SECRETS } else { Join-Path $env:USERPROFILE '.dualepyc\node_secrets.ps1' }
if(-not (Test-Path $secretsFile)){ Write-Error "Credentials file not found: $secretsFile"; exit 1 }
. $secretsFile
$cred = New-Object System.Management.Automation.PSCredential($HostUser,(ConvertTo-SecureString $HostPass -AsPlainText -Force))
$TASK = 'AI-Watchdog'

$s = New-PSSession -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate
try {
  if($Status){
    Invoke-Command -Session $s -ArgumentList $TASK -ScriptBlock {
      param($t)
      $task = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
      "task          : " + $(if($task){ "$($task.State)" } else { 'NOT INSTALLED' })
      if($task){ "last run      : " + (Get-ScheduledTaskInfo -TaskName $t).LastRunTime }
      "AI enabled    : " + (Test-Path 'C:\AI\AI_ENABLED.flag')
      $p = Get-Process llama-server -ErrorAction SilentlyContinue
      "llama-server  : " + $(if($p){ "running (pid $($p.Id), WS $([math]::Round($p.WorkingSet64/1GB,1)) GB)" } else { 'stopped' })
      $f='C:\powerctl\NO_SHUTDOWN.flag'
      if(Test-Path $f){
        # -Raw returns $null for a zero-byte file, so coalesce before touching it.
        $c = (Get-Content $f -Raw -ErrorAction SilentlyContinue)
        $c = if($null -eq $c){ '' } else { $c.Trim() }
        $kind = if($c -match 'auto:llm'){ 'auto (watchdog-managed)' } else { 'MANUAL pin - blocks idle shutdown until removed' }
        "power pin     : PRESENT [$c] -> $kind"
      } else { "power pin     : absent" }
      "recent log    :"
      Get-Content 'C:\AI\logs\watchdog.log' -Tail 8 -ErrorAction SilentlyContinue | ForEach-Object { "  $_" }
    }
    return
  }

  if($Remove){
    Invoke-Command -Session $s -ArgumentList $TASK -ScriptBlock {
      param($t)
      Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
      Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue
      Remove-Item -LiteralPath 'C:\AI\AI_ENABLED.flag' -Force -ErrorAction SilentlyContinue
      'watchdog removed, server stopped, AI disabled'
    }
    return
  }

  if($Enable -or $Disable){
    Invoke-Command -Session $s -ArgumentList ([bool]$Enable) -ScriptBlock {
      param($on)
      if($on){
        Set-Content -LiteralPath 'C:\AI\AI_ENABLED.flag' -Value 'enabled' -Encoding ascii
        'AI ENABLED - watchdog will start llama-server on its next run (within 2 min)'
      } else {
        Remove-Item -LiteralPath 'C:\AI\AI_ENABLED.flag' -Force -ErrorAction SilentlyContinue
        Get-Process llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
        'AI DISABLED - llama-server stopped'
      }
    }
    return
  }

  # ---- install ----
  Write-Host "Deploying watchdog to $HOSTIP ..." -ForegroundColor Cyan
  Invoke-Command -Session $s -ScriptBlock { New-Item -ItemType Directory -Force 'C:\AI\bin','C:\AI\logs' | Out-Null }
  Copy-Item -Path (Join-Path $here 'node\AI-Watchdog.ps1') -Destination 'C:\AI\bin\AI-Watchdog.ps1' -ToSession $s -Force
  Write-Host '  copied AI-Watchdog.ps1'

  Invoke-Command -Session $s -ArgumentList $TASK,$IntervalMinutes -ScriptBlock {
    param($t,$mins)
    Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' `
      -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\AI\bin\AI-Watchdog.ps1'
    # Trigger/principal shape copied verbatim from powerctl's Install-IdleTask.ps1, which is
    # already proven on this node: no -RepetitionDuration (it can throw on PS 5.1), and an explicit
    # ServiceAccount principal rather than -User/-RunLevel. AtStartup re-arms after every boot/wake.
    $t1 = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes $mins)
    $t2 = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
             -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    Register-ScheduledTask -TaskName $t -Action $act -Trigger @($t1,$t2) -Principal $principal `
      -Settings $set -Description 'Yields llama-server to CFD solvers; gates powerctl NO_SHUTDOWN.flag on LLM request activity.' | Out-Null
    "registered scheduled task '$t' (SYSTEM, every $mins min + at startup)"
  }

  Write-Host "`nInstalled. AI is currently DISABLED (safe default)." -ForegroundColor Yellow
  Write-Host "  enable :  Deploy-AiServer.ps1 -Enable"
  Write-Host "  status :  Deploy-AiServer.ps1 -Status"
  Write-Host "  off    :  Deploy-AiServer.ps1 -Disable"
}
finally { Remove-PSSession $s -ErrorAction SilentlyContinue }
