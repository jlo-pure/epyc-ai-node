# Measure-BandwidthNuma.ps1 — definitive memory-bandwidth measurement on DUALEPYC.
#
# Why this exists: a managed (GC-heap) STREAM triad measured a flat ~20 GB/s on this box no matter
# how many threads ran, which is ~1 channel's worth on a 16-channel system. The GC is the reason —
# large arrays land on the Large Object Heap, whose segments are committed and first-touched by
# whichever thread got there first, so every thread ends up reading from one NUMA node regardless
# of which thread called `new`. There is no way to steer that from managed code.
#
# So this version bypasses the CLR heap completely:
#   * VirtualAllocExNuma() pins each buffer to an EXPLICIT NUMA node
#   * SetThreadAffinityMask() pins the worker that uses it to that same node's CPUs
#   * raw double* pointers, so there are no bounds checks in the kernel
# That makes node-local vs remote traffic unambiguous, and lets us measure one node at a time.

param(
  [int]$PerArrayMB = 64,
  [int]$Reps = 20,
  [switch]$SkipPerNode
)

$ErrorActionPreference = 'Stop'
$HOSTIP = '10.55.0.3'; $BMC = '10.55.0.13'
$LIM_VR = 95; $LIM_DIMM = 78; $LIM_CPU = 80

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

$CS = @'
using System; using System.Threading; using System.Diagnostics; using System.Runtime.InteropServices;
public unsafe class Numa {
  [DllImport("kernel32.dll", SetLastError=true)]
  static extern IntPtr VirtualAllocExNuma(IntPtr h, IntPtr addr, UIntPtr size, uint type, uint prot, uint node);
  [DllImport("kernel32.dll")] static extern bool VirtualFree(IntPtr addr, UIntPtr size, uint type);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentThread();
  [DllImport("kernel32.dll")] static extern UIntPtr SetThreadAffinityMask(IntPtr t, UIntPtr mask);
  [DllImport("kernel32.dll")] static extern bool GetNumaNodeProcessorMaskEx(ushort node, out GROUP_AFFINITY m);
  [DllImport("kernel32.dll")] static extern bool GetNumaHighestNodeNumber(out uint n);
  [StructLayout(LayoutKind.Sequential)] public struct GROUP_AFFINITY { public UIntPtr Mask; public ushort Group; ushort r1,r2,r3; }
  const uint MEM_COMMIT=0x1000, MEM_RESERVE=0x2000, MEM_RELEASE=0x8000, PAGE_RW=0x04;

  public static int HighestNode(){ uint n; GetNumaHighestNodeNumber(out n); return (int)n; }
  public static ulong NodeMask(int n){ GROUP_AFFINITY g; if(!GetNumaNodeProcessorMaskEx((ushort)n, out g)) return 0UL; return g.Mask.ToUInt64(); }
  public static int Failures;

  // threadsPerNode workers on each of `nodes` nodes; every worker's buffers are pinned to its node.
  public static double Run(int threadsPerNode, int firstNode, int nodes, long bytesPerArray, int reps){
    int nT = threadsPerNode*nodes;
    Failures = 0;
    var th = new Thread[nT];
    var ready = new ManualResetEventSlim(false);
    long n = bytesPerArray/8;
    for(int i=0;i<nT;i++){
      int node = firstNode + i/threadsPerNode;
      th[i] = new Thread(()=>{
        SetThreadAffinityMask(GetCurrentThread(), (UIntPtr)NodeMask(node));
        UIntPtr sz = (UIntPtr)(ulong)bytesPerArray;
        IntPtr pa = VirtualAllocExNuma(GetCurrentProcess(), IntPtr.Zero, sz, MEM_COMMIT|MEM_RESERVE, PAGE_RW, (uint)node);
        IntPtr pb = VirtualAllocExNuma(GetCurrentProcess(), IntPtr.Zero, sz, MEM_COMMIT|MEM_RESERVE, PAGE_RW, (uint)node);
        IntPtr pc = VirtualAllocExNuma(GetCurrentProcess(), IntPtr.Zero, sz, MEM_COMMIT|MEM_RESERVE, PAGE_RW, (uint)node);
        if(pa==IntPtr.Zero||pb==IntPtr.Zero||pc==IntPtr.Zero){ Interlocked.Increment(ref Failures); ready.Wait(); return; }
        double* a=(double*)pa, b=(double*)pb, c=(double*)pc;
        for(long k=0;k<n;k++){ a[k]=0.0; b[k]=1.0; c[k]=2.0; }   // touch on THIS node
        ready.Wait();
        for(int r=0;r<reps;r++){
          long k=0;
          for(; k+4<=n; k+=4){
            a[k]  =b[k]  +3.0*c[k];   a[k+1]=b[k+1]+3.0*c[k+1];
            a[k+2]=b[k+2]+3.0*c[k+2]; a[k+3]=b[k+3]+3.0*c[k+3];
          }
          for(; k<n; k++) a[k]=b[k]+3.0*c[k];
        }
        VirtualFree(pa,UIntPtr.Zero,MEM_RELEASE); VirtualFree(pb,UIntPtr.Zero,MEM_RELEASE); VirtualFree(pc,UIntPtr.Zero,MEM_RELEASE);
      }, 256*1024);
      th[i].IsBackground = true; th[i].Start();
    }
    Thread.Sleep(3000);                       // let every worker allocate + first-touch, then park
    var sw = Stopwatch.StartNew();
    ready.Set();
    foreach(var x in th) x.Join();
    sw.Stop();
    if(Failures > 0) return -1;
    return 3.0*(double)bytesPerArray*nT*reps/sw.Elapsed.TotalSeconds/1e9;
  }
}
'@

Write-Host "=== DUALEPYC bandwidth (NUMA-pinned, native alloc) ===" -ForegroundColor Cyan
Write-Host "    3 x $PerArrayMB MB per worker, $Reps reps, VirtualAllocExNuma + thread affinity"
$base = Get-Sensors; Show-Row 'BASELINE' $base
if(-not $base.Valid){ Write-Error 'BMC sensors unreadable - refusing to run load blind.'; exit 1 }

$s = New-PSSession -ComputerName $HOSTIP -Credential $cred -Authentication Negotiate
$results = @()
try {
  Invoke-Command -Session $s -ArgumentList $CS -ScriptBlock {
    param($src)
    $cp = New-Object System.CodeDom.Compiler.CompilerParameters
    $cp.CompilerOptions = '/optimize+ /unsafe'
    $cp.GenerateInMemory = $true
    $null = $cp.ReferencedAssemblies.Add('System.dll')
    Add-Type -TypeDefinition $src -Language CSharp -CompilerParameters $cp | Out-Null
  }
  $hi = Invoke-Command -Session $s -ScriptBlock { [Numa]::HighestNode() }
  $nodes = $hi + 1
  Write-Host "    NUMA nodes detected: $nodes"
  $bytes = [int64]$PerArrayMB * 1MB

  if(-not $SkipPerNode){
    Write-Host "`n--- single node, scaling threads within it (node 0 = 2 memory channels) ---" -ForegroundColor Yellow
    foreach($tpn in 1,2,4,8){
      $g = Invoke-Command -Session $s -ArgumentList $tpn,$bytes,$Reps -ScriptBlock {
        param($tpn,$b,$r) [Numa]::Run($tpn,0,1,$b,$r) }
      Write-Host ("  node0 x {0,2} threads : {1,7:N1} GB/s" -f $tpn,$g)
      $results += [pscustomobject]@{ Config="node0-x$tpn"; Threads=$tpn; GBs=[math]::Round($g,1) }
    }
  }

  Write-Host "`n--- all nodes, 8 threads each (full machine) ---" -ForegroundColor Yellow
  foreach($nn in 1,2,4,8){
    if($nn -gt $nodes){ continue }
    $g = Invoke-Command -Session $s -ArgumentList $nn,$bytes,$Reps -ScriptBlock {
      param($nn,$b,$r) [Numa]::Run(8,0,$nn,$b,$r) }
    $lbl = "{0} node(s) x8" -f $nn
    Write-Host ("  {0,-14} : {1,7:N1} GB/s" -f $lbl,$g)
    $after = Get-Sensors; Show-Row 'after' $after
    $results += [pscustomobject]@{ Config=$lbl; Threads=(8*$nn); GBs=[math]::Round($g,1)
                                   VR=("{0}/{1}" -f $after.VR0,$after.VR1); DIMM=("{0}/{1}" -f $after.DM0,$after.DM1)
                                   CPU=("{0}/{1}" -f $after.CPU0,$after.CPU1) }
    $bad = Test-Safe $after
    if($bad){ Write-Host "SAFETY ABORT: $bad" -ForegroundColor Red; break }
  }
}
finally { Remove-PSSession $s -ErrorAction SilentlyContinue }

Write-Host "`n=== RESULTS ===" -ForegroundColor Cyan
$results | Format-Table -AutoSize
$peak = ($results | Measure-Object GBs -Maximum).Maximum
Write-Host ("Peak: {0} GB/s  ({1:P0} of 409.6 GB/s theoretical)" -f $peak,($peak/409.6))
$results
