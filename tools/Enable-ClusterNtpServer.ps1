# Enable-ClusterNtpServer.ps1 — make the AI PC (J_DESKTOP) an NTP server for the air-gapped
# CFD cluster, so nodes with no internet can still keep correct time.
#
# Why: DUALEPYC drifts ~8 min/day and w32time reports "Free-running System Clock" because
# time.windows.com is unreachable from the 10.55.0.0/24 island. J_DESKTOP is the only dual-homed
# machine, so it is the natural time source: it syncs from the internet on its main NIC and serves
# that time onto the cluster.
#
# Air-gap hygiene: the inbound rule is scoped to LocalAddress 10.55.0.1 AND RemoteAddress
# 10.55.0.0/24, so NTP is reachable ONLY from the cluster and never from the main LAN. This does
# not bridge the two networks -- it exposes one UDP service on the cluster-facing interface.
#
# Run elevated on J_DESKTOP. Idempotent.

param([switch]$WhatIf)

$ErrorActionPreference = 'Stop'
$CLUSTER_CIDR = '10.55.0.0/24'
$CLUSTER_IP   = '10.55.0.1'
$RULE         = 'NTP-Server-CFD-Cluster-only'

$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if(-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){
  Write-Error 'Must run elevated.'; exit 1
}

function Do-It($desc,[scriptblock]$act){
  if($WhatIf){ Write-Host "WHATIF: $desc" -ForegroundColor Yellow }
  else { Write-Host "  $desc" ; & $act }
}

Write-Host '=== Enabling NTP server on J_DESKTOP for the CFD cluster ===' -ForegroundColor Cyan

# 1) Serve NTP.
Do-It 'NtpServer provider -> Enabled=1' {
  Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpServer' -Name Enabled -Value 1 -Type DWord
}
# AnnounceFlags 5 = always advertise as a reliable time source. Without this a standalone
# (non-domain) Windows box will serve time but refuse to declare itself authoritative, and
# clients reject it.
Do-It 'Config -> AnnounceFlags=5 (reliable time source)' {
  Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config' -Name AnnounceFlags -Value 5 -Type DWord
}

# 2) Keep J_DESKTOP itself accurate from the internet (it has a main-LAN NIC that can reach it).
Do-It 'Client peers -> time.windows.com + pool.ntp.org' {
  & w32tm /config /manualpeerlist:'time.windows.com,0x9 pool.ntp.org,0x9' /syncfromflags:manual /update | Out-Null
}

# 3) Service must be Automatic, not the Win11 default Manual/trigger-start, or it stops serving
#    as soon as its trigger lapses.
Do-It 'w32time -> Automatic + running' {
  Set-Service w32time -StartupType Automatic
  Restart-Service w32time -Force
}

# 4) Firewall: cluster-only. Scoped on BOTH ends so the main LAN cannot reach this service.
Do-It "firewall rule '$RULE' (UDP 123, $CLUSTER_IP <- $CLUSTER_CIDR)" {
  Get-NetFirewallRule -DisplayName $RULE -ErrorAction SilentlyContinue | Remove-NetFirewallRule
  New-NetFirewallRule -DisplayName $RULE -Direction Inbound -Action Allow `
    -Protocol UDP -LocalPort 123 -LocalAddress $CLUSTER_IP -RemoteAddress $CLUSTER_CIDR `
    -Profile Any -Description 'NTP for air-gapped CFD cluster. Cluster-scoped on purpose - do not widen.' | Out-Null
}

if($WhatIf){ Write-Host "`n(WhatIf - nothing changed)" -ForegroundColor Yellow; exit 0 }

Start-Sleep -Seconds 3
& w32tm /resync 2>&1 | Out-String | Write-Host

Write-Host "`n--- verification ---" -ForegroundColor Cyan
"service        : " + (Get-Service w32time).Status + ' / ' + (Get-Service w32time).StartType
"local time     : " + (Get-Date).ToString('yyyy-MM-dd h:mm:ss tt')
"source         : " + (w32tm /query /source 2>&1)
"NtpServer.Enabled : " + (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpServer' -Name Enabled).Enabled
"AnnounceFlags     : " + (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config' -Name AnnounceFlags).AnnounceFlags
Get-NetFirewallRule -DisplayName $RULE | Format-Table DisplayName,Enabled,Direction,Action -AutoSize | Out-String | Write-Host
