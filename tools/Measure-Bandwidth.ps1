# ============================================================================================
#  SUPERSEDED — DO NOT TRUST THIS SCRIPT'S NUMBERS. Use Measure-BandwidthNuma.ps1 instead.
#
#  This managed/GC-heap version reports a flat ~20 GB/s regardless of thread count, which is ONE
#  NUMA node's worth on a 16-channel machine. The cause is the .NET Large Object Heap: its segments
#  are committed and first-touched by whichever thread gets there first, so every array ends up on
#  a single node no matter which thread calls `new`. That cannot be steered from managed code.
#  The native VirtualAllocExNuma version measures 61.5 GB/s on the same box.
#
#  Kept only as the evidence trail for that finding — see results\BANDWIDTH_FINDINGS.md.
# ============================================================================================
#
# Measure-Bandwidth.ps1 — STREAM-triad memory bandwidth sweep on DUALEPYC, temp-governed.
#
# Why: CPU LLM decode is memory-bandwidth-bound, so achievable GB/s is the single number that
# predicts tok/s for every candidate model. This also answers whether dual-socket NUMA helps or
# hurts here (8 NUMA nodes -> weights scatter unless first-touch is right).
#
# Method: a C# STREAM triad (a[i] = b[i] + s*c[i]) compiled ON the node via Add-Type against the
# in-box .NET Framework — nothing is downloaded, which matters on an air-gapped host. Persistent
# worker threads + a Barrier so thread-spawn cost stays out of the timing. 3 x 1 GB arrays (6x the
# 512 MB aggregate L3) with parallel first-touch init so pages land NUMA-local to the thread that
# reads them. Reports best-of-N reps at STREAM's 24 bytes/element convention.
#
# Safety: follows the same fail-closed pattern as dualepyc_ref\tools\fan_validate_step.ps1 —
# BMC temps are read between every step and unreadable sensors abort the sweep. This load is
# bandwidth-bound, so it heats the MEMORY VRM and DIMMs while the CPUs stay deceptively cool;
# VR_DIMM/DIMM are the governing sensors, not CPU temp.

param(
  [int[]]$ThreadSteps = @(8,16,24,32,48,64),
  [int]$Reps = 10,
  [int]$PerThreadMB = 48,   # per-thread size of EACH of the 3 arrays; 144 MB/thread total working set
  [switch]$SkipSocketTest
)

$ErrorActionPreference = 'Stop'
$HOSTIP = '10.55.0.3'; $BMC = '10.55.0.13'
$LIM_VR = 95; $LIM_DIMM = 78; $LIM_CPU = 80     # safety ceilings (deg C), same as the fan validator

$secretsFile = if($env:DUALEPYC_SECRETS){ $env:DUALEPYC_SECRETS } else { Join-Path $env:USERPROFILE '.dualepyc\node_secrets.ps1' }
if(-not (Test-Path $secretsFile)){ Write-Error "Credentials file not found: $secretsFile (see dualepyc_ref\tools\_secrets.example.ps1)"; exit 1 }
. $secretsFile
$cred = New-Object System.Management.Automation.PSCredential($HostUser,(ConvertTo-SecureString $HostPass -AsPlainText -Force))

function Get-Sensors {
  # Fail closed: any parse failure or missing CPU die temp => Valid=$false => caller aborts.
  $raw = & curl.exe -s -k -u "$($BmcUser):$($BmcPass)" "https://$BMC/redfish/v1/Chassis/Self/Thermal"
  $j = $null; if($raw){ try { $j = $raw | ConvertFrom-Json } catch { $j = $null } }
  if(-not $j -or -not $j.Temperatures){ return [pscustomobject]@{ Valid=$false } }
  function T($n){ ($j.Temperatures | Where-Object {$_.Name -eq $n}).ReadingCelsius }
  function F($n){ ($j.Fans | Where-Object {$_.Name -eq $n}).Reading }
  $c0 = T 'CPU0_TEMP'; $c1 = T 'CPU1_TEMP'
  if($null -eq $c0 -or $null -eq $c1){ return [pscustomobject]@{ Valid=$false } }
  [pscustomobject]@{
    Valid=$true; CPU0=[double]$c0; CPU1=[double]$c1
    VR0=[double](T 'VR_DIMMG0_TEMP'); VR1=[double](T 'VR_DIMMG1_TEMP')
    DM0=[double](T 'DIMMG0_TEMP');    DM1=[double](T 'DIMMG1_TEMP')
    F3=[double](F 'SYS_FAN3'); F4=[double](F 'SYS_FAN4')
  }
}
function Show-Row($tag,$r){
  if(-not $r.Valid){ Write-Host ("  {0,-10} <no sensor data>" -f $tag) -ForegroundColor Red; return }
  Write-Host ("  {0,-10} CPU={1}/{2}  VR_DIMM={3}/{4}  DIMM={5}/{6}  FAN34={7}/{8}" -f `
    $tag,$r.CPU0,$r.CPU1,$r.VR0,$r.VR1,$r.DM0,$r.DM1,$r.F3,$r.F4)
}
function Test-Safe($r){
  if(-not $r.Valid){ return "sensors unreadable" }
  if($r.VR0 -gt $LIM_VR -or $r.VR1 -gt $LIM_VR)     { return "VR_DIMM > $LIM_VR C" }
  if($r.DM0 -gt $LIM_DIMM -or $r.DM1 -gt $LIM_DIMM) { return "DIMM > $LIM_DIMM C" }
  if($r.CPU0 -gt $LIM_CPU -or $r.CPU1 -gt $LIM_CPU) { return "CPU > $LIM_CPU C" }
  return $null
}

# Kernel is unrolled scalar rather than Vector<T>: on .NET Framework the GAC copy of
# System.Numerics.Vectors is a type-forwarding facade the CodeDOM compiler won't resolve. It makes
# no practical difference here — a Zen2 core can issue 2 loads + 1 store/cycle (~28 GB/s of demand
# at 3.5 GHz) but can only pull ~10-15 GB/s from DRAM, so with 8+ threads memory saturates long
# before the ALU does. 4x unrolling keeps enough loads in flight for the prefetchers.
$CSHARP = @'
using System; using System.Threading; using System.Diagnostics;
using System.Runtime.InteropServices;
public class Bw {
  // Each worker allocates its OWN slices. This is the whole trick: `new double[n]` zero-fills on
  // the allocating thread, so allocating centrally would first-touch every page from the main
  // thread and strand all memory on ONE NUMA node (2 of 16 channels -> a ~24 GB/s ceiling, which
  // is exactly what a centrally-allocated version measured). Allocating inside the worker puts
  // each slice on that worker's own NUMA node.
  static double[][] A,B,C; static int PerThread,NT; static Barrier bar; static volatile bool stop;
  const double scalar = 3.0;

  // NUMA node -> logical-processor affinity mask, so we can restrict to one socket.
  [DllImport("kernel32.dll", SetLastError=true)]
  static extern bool GetNumaNodeProcessorMaskEx(ushort node, out GROUP_AFFINITY mask);
  [StructLayout(LayoutKind.Sequential)]
  public struct GROUP_AFFINITY { public UIntPtr Mask; public ushort Group; ushort r1,r2,r3; }
  public static ulong NodeMask(int node){
    GROUP_AFFINITY ga; if(!GetNumaNodeProcessorMaskEx((ushort)node, out ga)) return 0UL;
    return (ulong)ga.Mask.ToUInt64();
  }

  public static double Run(int nThreads, int perThread, int reps){
    NT = nThreads; PerThread = perThread;
    A = new double[nThreads][]; B = new double[nThreads][]; C = new double[nThreads][];
    bar = new Barrier(nThreads + 1); stop = false;
    var th = new Thread[nThreads];
    for(int t=0;t<nThreads;t++){ int tt=t; th[t]=new Thread(()=>Worker(tt), 256*1024); th[t].IsBackground=true; th[t].Start(); }
    bar.SignalAndWait();                       // workers finished NUMA-local alloc + init
    double bytes = 3.0*(double)perThread*8.0*nThreads;   // STREAM triad convention: 24 B/element
    double best = 0;
    for(int r=0;r<reps;r++){
      var sw = Stopwatch.StartNew();
      bar.SignalAndWait();                     // release workers into the triad
      bar.SignalAndWait();                     // all workers done
      sw.Stop();
      double gbs = bytes/sw.Elapsed.TotalSeconds/1e9;
      if(gbs > best) best = gbs;
    }
    stop = true; bar.SignalAndWait();          // release workers to exit
    foreach(var x in th) x.Join();
    A=null; B=null; C=null; GC.Collect(); GC.WaitForPendingFinalizers();
    return best;
  }
  static void Worker(int t){
    int n = PerThread;
    double[] la = new double[n], lb = new double[n], lc = new double[n];   // NUMA-local to this thread
    A[t]=la; B[t]=lb; C[t]=lc;
    for(int i=0;i<n;i++){ la[i]=0.0; lb[i]=1.0; lc[i]=2.0; }
    bar.SignalAndWait();
    while(true){
      bar.SignalAndWait();
      if(stop) return;
      int i = 0;
      for(; i+4<=n; i+=4){
        la[i]   = lb[i]   + scalar*lc[i];
        la[i+1] = lb[i+1] + scalar*lc[i+1];
        la[i+2] = lb[i+2] + scalar*lc[i+2];
        la[i+3] = lb[i+3] + scalar*lc[i+3];
      }
      for(; i<n; i++) la[i] = lb[i] + scalar*lc[i];
      bar.SignalAndWait();
    }
  }
}
'@

Write-Host "=== DUALEPYC memory-bandwidth sweep ===" -ForegroundColor Cyan
Write-Host "    STREAM triad, 3 x $PerThreadMB MB PER THREAD (NUMA-local), best of $Reps reps; abort at VR>$LIM_VR / DIMM>$LIM_DIMM / CPU>$LIM_CPU C"

$base = Get-Sensors; Show-Row 'BASELINE' $base
if(-not $base.Valid){ Write-Error "BMC sensors unreadable at baseline - refusing to run load blind."; exit 1 }

$s = New-PSSession -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate
$results = @()
try {
  # /optimize+ is ESSENTIAL: Add-Type's CodeDOM default is an unoptimized debug build (no register
  # allocation, no bounds-check elimination), which measured ~20 GB/s here — an artifact of the
  # compiler, not the memory subsystem.
  Invoke-Command -Session $s -ArgumentList $CSHARP -ScriptBlock {
    param($src)
    $cp = New-Object System.CodeDom.Compiler.CompilerParameters
    $cp.CompilerOptions = '/optimize+'
    $cp.GenerateInMemory = $true
    $null = $cp.ReferencedAssemblies.Add('System.dll')
    Add-Type -TypeDefinition $src -Language CSharp -CompilerParameters $cp | Out-Null
  }
  $masks = Invoke-Command -Session $s -ScriptBlock { 0..7 | ForEach-Object { [Bw]::NodeMask($_) } }
  Write-Host ("    NUMA node masks: {0}" -f (($masks | ForEach-Object { '0x{0:X16}' -f $_ }) -join ' '))

  $n = [int](($PerThreadMB * 1MB) / 8)

  foreach($t in $ThreadSteps){
    Write-Host ("`n-- {0} threads --" -f $t) -ForegroundColor Yellow
    $gbs = Invoke-Command -Session $s -ArgumentList $t,$n,$Reps -ScriptBlock {
      param($t,$n,$r) [Bw]::Run($t,$n,$r)
    }
    Write-Host ("  BANDWIDTH  {0,7:N1} GB/s" -f $gbs) -ForegroundColor Green
    $after = Get-Sensors; Show-Row 'after' $after
    $results += [pscustomobject]@{ Config="all-$t-threads"; Threads=$t; GBs=[math]::Round($gbs,1)
                                   VR=("{0}/{1}" -f $after.VR0,$after.VR1); DIMM=("{0}/{1}" -f $after.DM0,$after.DM1)
                                   CPU=("{0}/{1}" -f $after.CPU0,$after.CPU1) }
    $bad = Test-Safe $after
    if($bad){ Write-Host "SAFETY ABORT: $bad" -ForegroundColor Red; break }
  }

  if(-not $SkipSocketTest){
    # Socket 0 only (NUMA nodes 0-3 on this NPS4 x 2 layout) — isolates one memory controller so we
    # can see whether the 2nd socket is actually adding bandwidth or just adding fabric latency.
    [uint64]$sock0 = 0; for($i=0;$i -lt 4;$i++){ $sock0 = $sock0 -bor [uint64]$masks[$i] }
    $nlp = 0; for($i=0;$i -lt 64;$i++){ if( (($sock0 -shr $i) -band [uint64]1) -ne 0 ){ $nlp++ } }
    if($nlp -eq 0){ Write-Host "Could not resolve socket-0 mask; skipping socket test." -ForegroundColor Red }
    else {
    Write-Host ("`n-- socket 0 only (mask 0x{0:X16}, {1} LPs) --" -f $sock0,$nlp) -ForegroundColor Yellow
    $gbs = Invoke-Command -Session $s -ArgumentList $sock0,$nlp,$n,$Reps -ScriptBlock {
      param($m,$nlp,$n,$r)
      $p = [System.Diagnostics.Process]::GetCurrentProcess()
      $old = $p.ProcessorAffinity
      try { $p.ProcessorAffinity = [IntPtr][int64][uint64]$m; [Bw]::Run($nlp,$n,$r) }
      finally { $p.ProcessorAffinity = $old }
    }
    Write-Host ("  BANDWIDTH  {0,7:N1} GB/s" -f $gbs) -ForegroundColor Green
    $after = Get-Sensors; Show-Row 'after' $after
    $results += [pscustomobject]@{ Config="socket0-only"; Threads=$nlp; GBs=[math]::Round($gbs,1)
                                   VR=("{0}/{1}" -f $after.VR0,$after.VR1); DIMM=("{0}/{1}" -f $after.DM0,$after.DM1)
                                   CPU=("{0}/{1}" -f $after.CPU0,$after.CPU1) }
    }
  }
}
finally {
  Remove-PSSession $s -ErrorAction SilentlyContinue
}

Write-Host "`n=== RESULTS ===" -ForegroundColor Cyan
$results | Format-Table -AutoSize
$peak = ($results | Measure-Object GBs -Maximum).Maximum
Write-Host ("Peak sustained: {0} GB/s  ({1:P0} of the 409.6 GB/s theoretical)" -f $peak, ($peak/409.6))
Write-Host "`nPredicted decode tok/s = peak GB/s / (GB read per token). See docs\MODEL_PLAN.md."
$results
