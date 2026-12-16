<#
.SYNOPSIS
  ClixSell POS - the temporary TEST update feed itself: a tiny read-only web server on 127.0.0.1 (this computer only).
.DESCRIPTION
  Serves ONLY the files that are directly in the feed folder (package, manifest, signature) to programs on THIS
  computer (127.0.0.1). Nothing on the network can reach it, it needs no administrator rights, no firewall rule
  and no URL reservation, and it cannot change anything. GET/HEAD only; Range requests are supported so the updater
  can resume an interrupted download. Normally started by 5-Start-ClixSellDemoFeed.ps1 and stopped by
  6-Stop-ClixSellDemoFeed.ps1 (or Ctrl+C when run directly).
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$FeedDir,
  [int]$Port = 18765,
  [string]$LogFile
)
$ErrorActionPreference = 'Stop'
$FeedDir = (Resolve-Path -LiteralPath $FeedDir).Path
function Log([string]$t) {
  $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $t"
  Write-Host $line
  if ($LogFile) { try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { } }
}
function Send-Head($stream, [int]$code, [string]$reason, [hashtable]$headers) {
  $sb = New-Object Text.StringBuilder
  [void]$sb.Append("HTTP/1.1 $code $reason`r`n")
  foreach ($k in $headers.Keys) { [void]$sb.Append("${k}: $($headers[$k])`r`n") }
  [void]$sb.Append("Connection: close`r`n`r`n")
  $b = [Text.Encoding]::ASCII.GetBytes($sb.ToString())
  $stream.Write($b, 0, $b.Length)
}
function Send-Text($stream, [int]$code, [string]$reason) {
  $body = [Text.Encoding]::ASCII.GetBytes("$code $reason`n")
  Send-Head $stream $code $reason @{ 'Content-Type' = 'text/plain'; 'Content-Length' = $body.Length }
  $stream.Write($body, 0, $body.Length)
}

$listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $Port)
$listener.Start()
Log "ClixSell TEST update feed: http://127.0.0.1:$Port/ (this computer only) serving $FeedDir"
try {
  while ($true) {
    $client = $listener.AcceptTcpClient()
    $remote = "$($client.Client.RemoteEndPoint)"
    try {
      $client.ReceiveTimeout = 15000; $client.SendTimeout = 60000
      if (-not [Net.IPAddress]::IsLoopback(([Net.IPEndPoint]$client.Client.RemoteEndPoint).Address)) { continue }
      $stream = $client.GetStream()
      $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::ASCII, $false, 1024, $true)
      $requestLine = $reader.ReadLine()
      if (-not $requestLine) { continue }
      $range = $null; $n = 0
      while ($true) {
        $h = $reader.ReadLine()
        if ($null -eq $h -or $h -eq '') { break }
        if (++$n -gt 100) { break }
        if ($h -match '^(?i)range:\s*bytes=(\d+)-(\d*)\s*$') { $range = $Matches }
      }
      $parts = @($requestLine -split ' ')
      $method = $parts[0]
      $path = if ($parts.Count -ge 2) { $parts[1] } else { '' }
      if ($method -ne 'GET' -and $method -ne 'HEAD') { Send-Text $stream 405 'Method Not Allowed'; Log "$method $path -> 405"; continue }
      $name = [Uri]::UnescapeDataString(($path -split '\?')[0].TrimStart('/'))
      # only plain file names directly in the feed folder: no sub folders, no "..", no drive letters
      if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,150}$' -or $name -match '\.\.') { Send-Text $stream 404 'Not Found'; Log "$method $path -> 404"; continue }
      $file = Join-Path $FeedDir $name
      if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Send-Text $stream 404 'Not Found'; Log "$method /$name -> 404"; continue }
      $fs = [IO.File]::Open($file, 'Open', 'Read', 'Read')
      try {
        $len = $fs.Length; $start = 0L; $end = $len - 1
        $type = if ($name -like '*.zip') { 'application/zip' } elseif ($name -like '*.json') { 'application/json' } else { 'application/octet-stream' }
        $headers = @{ 'Content-Type' = $type; 'Accept-Ranges' = 'bytes'; 'Cache-Control' = 'no-store' }
        if ($range) {
          $start = [long]$range[1]
          if ($range[2]) { $end = [Math]::Min([long]$range[2], $len - 1) }
          if ($start -ge $len -or $start -gt $end) {
            Send-Head $stream 416 'Range Not Satisfiable' @{ 'Content-Range' = "bytes */$len"; 'Content-Length' = 0 }
            Log "$method /$name range $start- -> 416"; continue
          }
          $headers['Content-Range'] = "bytes $start-$end/$len"
          $headers['Content-Length'] = $end - $start + 1
          Send-Head $stream 206 'Partial Content' $headers
        } else {
          $headers['Content-Length'] = $len
          Send-Head $stream 200 'OK' $headers
        }
        $sent = 0L
        if ($method -eq 'GET') {
          [void]$fs.Seek($start, 'Begin')
          $buf = New-Object byte[] 262144
          $left = $end - $start + 1
          while ($left -gt 0) {
            $r = $fs.Read($buf, 0, [int][Math]::Min($buf.Length, $left))
            if ($r -le 0) { break }
            $stream.Write($buf, 0, $r); $left -= $r; $sent += $r
          }
        }
        Log ("{0} /{1} -> {2} ({3} of {4} bytes{5})" -f $method, $name, $(if ($range) { 206 } else { 200 }), $sent, $len, $(if ($range) { ", from byte $start" } else { '' }))
      } finally { $fs.Dispose() }
    } catch {
      Log "request from $remote ended: $($_.Exception.Message)"
    } finally {
      $client.Close()
    }
  }
} finally {
  $listener.Stop()
  Log 'feed stopped'
}
