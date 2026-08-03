# Minimal logging reverse-proxy: captures the exact JSON body OpenClaw sends, then forwards it on
# to the real llama-server so the turn still completes normally.
param([int]$Port = 8099, [string]$Upstream = 'http://10.55.0.3:8080', [int]$MaxRequests = 6)

$outFile = 'C:\Users\ohara\AppData\Local\Temp\claude\C--AI-projects-PC-systems-and-parts\982cafa7-f525-4ebc-96ee-201fe2619d31\scratchpad\captured.json'
Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
Write-Host "listening on 127.0.0.1:$Port -> $Upstream"

for($n=0; $n -lt $MaxRequests; $n++){
  $ctx = $listener.GetContext()
  $req = $ctx.Request
  $body = ''
  if($req.HasEntityBody){
    $sr = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
    $body = $sr.ReadToEnd(); $sr.Close()
  }
  $path = $req.Url.PathAndQuery
  Write-Host ("[{0}] {1} {2}  ({3} bytes)" -f $n,$req.HttpMethod,$path,$body.Length)
  if($body.Length -gt 0){ Add-Content -LiteralPath $outFile -Value $body }

  try {
    $ups = "$Upstream$path"
    if($req.HttpMethod -eq 'POST'){
      $resp = Invoke-WebRequest -Uri $ups -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 900 -UseBasicParsing -ErrorAction Stop
    } else {
      $resp = Invoke-WebRequest -Uri $ups -Method Get -TimeoutSec 60 -UseBasicParsing -ErrorAction Stop
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($resp.Content)
    $ctx.Response.StatusCode = [int]$resp.StatusCode
  } catch {
    $er = $_.Exception.Response
    $txt = '{"error":"proxy upstream failure"}'
    if($er){
      try { $rs=New-Object System.IO.StreamReader($er.GetResponseStream()); $txt=$rs.ReadToEnd(); $rs.Close() } catch {}
      $ctx.Response.StatusCode = [int]$er.StatusCode
    } else { $ctx.Response.StatusCode = 502 }
    Write-Host "  upstream error: $txt"
    $bytes = [Text.Encoding]::UTF8.GetBytes($txt)
  }
  $ctx.Response.ContentType = 'application/json'
  $ctx.Response.OutputStream.Write($bytes,0,$bytes.Length)
  $ctx.Response.Close()
}
$listener.Stop()
Write-Host "captured to $outFile"
