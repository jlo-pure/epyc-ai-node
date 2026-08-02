$ErrorActionPreference='SilentlyContinue'
$out = [ordered]@{}

# --- CPU ---
$cpus = Get-CimInstance Win32_Processor
$out.CPU = $cpus | ForEach-Object { [ordered]@{
  Name=$_.Name; Cores=$_.NumberOfCores; Threads=$_.NumberOfLogicalProcessors
  MaxClockMHz=$_.MaxClockSpeed; CurClockMHz=$_.CurrentClockSpeed
  L2KB=$_.L2CacheSize; L3KB=$_.L3CacheSize; SocketDesignation=$_.SocketDesignation
} }

# --- ISA feature probe ---
$feat=[ordered]@{}
foreach($f in @(@('SSE4.2',38),@('AVX',39),@('AVX2',40),@('AVX512F',41))){
  $feat[$f[0]] = [System.Runtime.Intrinsics.X86.Avx2]::IsSupported
}
$feat = [ordered]@{
  AVX   = [System.Runtime.Intrinsics.X86.Avx]::IsSupported
  AVX2  = [System.Runtime.Intrinsics.X86.Avx2]::IsSupported
  FMA   = [System.Runtime.Intrinsics.X86.Fma]::IsSupported
  SSE42 = [System.Runtime.Intrinsics.X86.Sse42]::IsSupported
}
$out.ISA = $feat

# --- NUMA / logical processor topology ---
$out.NUMA = @{
  NodeCount = (Get-CimInstance Win32_NumaNode | Measure-Object).Count
  Nodes = Get-CimInstance Win32_NumaNode | ForEach-Object { @{Node=$_.NodeId; Name=$_.Name} }
}

# --- Memory ---
$cs = Get-CimInstance Win32_ComputerSystem
$mem = Get-CimInstance Win32_PhysicalMemory
$out.Memory = [ordered]@{
  TotalGB = [math]::Round($cs.TotalPhysicalMemory/1GB,1)
  DimmCount = ($mem|Measure-Object).Count
  ConfiguredSpeeds = ($mem | Group-Object ConfiguredClockSpeed | ForEach-Object {"$($_.Name)MHz x$($_.Count)"}) -join ', '
  PerDimmGB = ($mem | Group-Object {[math]::Round($_.Capacity/1GB)} | ForEach-Object {"$($_.Name)GB x$($_.Count)"}) -join ', '
}
$os = Get-CimInstance Win32_OperatingSystem
$out.Memory.FreeGB = [math]::Round($os.FreePhysicalMemory/1MB,1)
$out.Memory.AvailableGB = [math]::Round((Get-Counter '\Memory\Available MBytes' -ErrorAction SilentlyContinue).CounterSamples[0].CookedValue/1024,1)

# --- Pagefile ---
$out.Pagefile = Get-CimInstance Win32_PageFileUsage | ForEach-Object { @{Path=$_.Name; AllocMB=$_.AllocatedBaseSize; PeakMB=$_.PeakUsage} }

# --- OS ---
$out.OS = [ordered]@{
  Caption=$os.Caption; Version=$os.Version; Build=$os.BuildNumber
  UptimeHours=[math]::Round(((Get-Date)-$os.LastBootUpTime).TotalHours,1)
}

# --- Storage ---
$out.Volumes = Get-Volume | Where-Object {$_.DriveLetter} | ForEach-Object {
  @{Letter=$_.DriveLetter; FS=$_.FileSystem; SizeGB=[math]::Round($_.Size/1GB,1); FreeGB=[math]::Round($_.SizeRemaining/1GB,1)}
}
$out.PhysicalDisks = Get-PhysicalDisk | ForEach-Object {
  @{Name=$_.FriendlyName; MediaType=$_.MediaType; BusType=$_.BusType; SizeGB=[math]::Round($_.Size/1GB,1); Health=$_.HealthStatus}
}

# --- GPU ---
$out.GPU = Get-CimInstance Win32_VideoController | ForEach-Object {
  @{Name=$_.Name; RAMMB=[math]::Round($_.AdapterRAM/1MB,0); Driver=$_.DriverVersion}
}

# --- Network ---
$out.Net = Get-NetAdapter | Where-Object Status -eq 'Up' | ForEach-Object {
  $ips = (Get-NetIPAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4).IPAddress -join ','
  @{Name=$_.Name; Desc=$_.InterfaceDescription; LinkSpeed=$_.LinkSpeed; MAC=$_.MacAddress; IPs=$ips}
}
$out.NetAll = Get-NetAdapter | ForEach-Object { @{Name=$_.Name; Status=$_.Status; Speed=$_.LinkSpeed} }

# --- Current load ---
$out.Load = [ordered]@{
  CPUPercent = [math]::Round((Get-Counter '\Processor(_Total)\% Processor Time').CounterSamples[0].CookedValue,1)
  TopProcs = (Get-Process | Sort-Object CPU -Descending | Select-Object -First 8 | ForEach-Object {"$($_.ProcessName) cpu=$([math]::Round($_.CPU,0))s wsGB=$([math]::Round($_.WorkingSet64/1GB,2))"}) -join ' | '
}

# --- Power config ---
$out.Power = [ordered]@{
  ActiveScheme = (powercfg /getactivescheme) -join ''
  ProcThrottleMaxAC = (powercfg /query SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMAX | Select-String 'Current AC Power Setting Index' | Select-Object -First 1).ToString().Trim()
}

# --- Relevant software ---
$sw = [ordered]@{}
foreach($c in 'python','python3','py','ollama','docker','git','cmake','node','npm','llama-server','nvidia-smi','conda','uv'){
  $p = (Get-Command $c -ErrorAction SilentlyContinue)
  if($p){ $sw[$c] = $p.Source }
}
$out.Commands = $sw
$out.PythonVersion = (& python --version 2>&1) -join ''

$paths = 'C:\Tools','C:\CFD','C:\Program Files','C:\Program Files (x86)','C:\ProgramData'
$out.ProgramFiles = Get-ChildItem 'C:\Program Files' -Directory | Select-Object -ExpandProperty Name
$out.ToolsDir = Get-ChildItem 'C:\Tools' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name
$out.RootDirs = Get-ChildItem 'C:\' -Directory -Force | Select-Object -ExpandProperty Name

# --- Anything AI-ish already installed ---
$out.AIHits = @()
foreach($d in 'C:\','D:\','E:\'){
  if(Test-Path $d){
    $out.AIHits += Get-ChildItem $d -Directory -Force -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -match 'ollama|llama|lmstudio|koboldc|vllm|text-gen|gguf|models|openai|ai_' } |
      ForEach-Object { $_.FullName }
  }
}

# --- Firewall / listening ports of interest ---
$out.Listening = (Get-NetTCPConnection -State Listen | Select-Object -ExpandProperty LocalPort -Unique | Sort-Object) -join ','

# --- powerctl watchdog ---
$t = Get-ScheduledTask -TaskName 'powerctl-WatchIdle' -ErrorAction SilentlyContinue
$out.PowerctlWatchdog = if($t){ @{State=$t.State; NoShutdownFlag=(Test-Path 'C:\powerctl\NO_SHUTDOWN.flag')} } else { 'not-present' }

# --- WHEA last 7d ---
$out.WHEA7d = (Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-WHEA-Logger';StartTime=(Get-Date).AddDays(-7)} -ErrorAction SilentlyContinue | Measure-Object).Count

$out | ConvertTo-Json -Depth 6
