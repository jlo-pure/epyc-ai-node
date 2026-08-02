$ErrorActionPreference='SilentlyContinue'
"=== MEMORY SPEED DETAIL ==="
Get-CimInstance Win32_PhysicalMemory | Select-Object DeviceLocator,BankLabel,Speed,ConfiguredClockSpeed,ConfiguredVoltage,Manufacturer,PartNumber,SerialNumber | Format-Table -AutoSize | Out-String -Width 220

"=== NUMA (GetLogicalProcessorInformationEx via .NET / fallback) ==="
try {
  $n = (Get-Counter '\NUMA Node Memory(*)\Total MBytes' -ErrorAction Stop).CounterSamples
  $n | ForEach-Object { "$($_.InstanceName) : $([math]::Round($_.CookedValue/1024,1)) GB" }
} catch { "NUMA perfcounter failed: $_" }
"ProcessorGroups: " + [System.Environment]::ProcessorCount
try { "GroupCount(.NET): " + ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) } catch {}

"=== nvidia-smi ==="
& nvidia-smi 2>&1 | Out-String

"=== VIDEO CONTROLLERS (all) ==="
Get-CimInstance Win32_VideoController | Select-Object Name,PNPDeviceID,AdapterRAM,Status | Format-List | Out-String

"=== PCI DISPLAY/3D DEVICES ==="
Get-PnpDevice -Class Display,'3D Video Controller' -ErrorAction SilentlyContinue | Select-Object Status,Class,FriendlyName,InstanceId | Format-Table -AutoSize | Out-String -Width 200

"=== ISA FEATURES (probe) ==="
[pscustomobject]@{
  AVX    = [System.Runtime.Intrinsics.X86.Avx]::IsSupported
  AVX2   = [System.Runtime.Intrinsics.X86.Avx2]::IsSupported
  FMA    = [System.Runtime.Intrinsics.X86.Fma]::IsSupported
  SSE42  = [System.Runtime.Intrinsics.X86.Sse42]::IsSupported
  POPCNT = [System.Runtime.Intrinsics.X86.Popcnt]::IsSupported
  BMI2   = [System.Runtime.Intrinsics.X86.Bmi2]::IsSupported
  AVX512F= [System.Runtime.Intrinsics.X86.Avx512F]::IsSupported
} | Format-List | Out-String

"=== POWER CAP ==="
powercfg /getactivescheme
powercfg /query SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMAX | Select-String 'Setting Index|GUID Alias|Power Setting GUID'

"=== INTERNET REACHABILITY (confirming air gap; no data sent) ==="
$t = Test-NetConnection -ComputerName 8.8.8.8 -Port 53 -WarningAction SilentlyContinue -InformationLevel Quiet
"TCP 8.8.8.8:53 reachable = $t"
"Default routes:"
Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Select-Object ifIndex,NextHop,RouteMetric | Format-Table -AutoSize | Out-String
"DNS servers:"
Get-DnsClientServerAddress -AddressFamily IPv4 | Select-Object InterfaceAlias,ServerAddresses | Format-Table -AutoSize | Out-String

"=== FIREWALL PROFILES ==="
Get-NetFirewallProfile | Select-Object Name,Enabled,DefaultInboundAction | Format-Table -AutoSize | Out-String

"=== DISK SPEED-RELEVANT / free space ==="
Get-Volume | Where-Object DriveLetter | Select-Object DriveLetter,FileSystemLabel,@{n='SizeGB';e={[math]::Round($_.Size/1GB,1)}},@{n='FreeGB';e={[math]::Round($_.SizeRemaining/1GB,1)}} | Format-Table -AutoSize | Out-String

"=== EXISTING SCHEDULED TASKS (powerctl / CFD) ==="
Get-ScheduledTask | Where-Object {$_.TaskName -match 'powerctl|CFD|stress'} | Select-Object TaskName,State | Format-Table -AutoSize | Out-String

"=== ANSYS / STAR presence ==="
Get-ChildItem 'C:\Program Files\ANSYS Inc' -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name
Get-ChildItem 'C:\Program Files\Siemens' -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name
