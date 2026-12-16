<#
.SYNOPSIS
  ClixSell POS - starts the temporary TEST update feed in the background (no administrator rights).
.DESCRIPTION
  Starts Serve-ClixSellDemoFeed.ps1 hidden, listening on 127.0.0.1 only (not reachable from the network, no
  firewall rule). Its process id is kept in <DemoDir>\feed.pid and its requests are logged in <DemoDir>\feed.log,
  so you can SEE when the store computer's updater checks and downloads. Stop it with 6-Stop-ClixSellDemoFeed.ps1.
#>
[CmdletBinding()]
param(
  [string]$DemoDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ClixSellUpdateDemo'),
  [int]$Port = 18765
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')
$DemoDir = Assert-CxDemoDir $DemoDir
$feed = Join-Path $DemoDir 'feed'
$pidFile = Join-Path $DemoDir 'feed.pid'
$log = Join-Path $DemoDir 'feed.log'
foreach ($f in 'clixsell-manifest.json', 'clixsell-manifest.json.sig') {
  if (-not (Test-Path -LiteralPath (Join-Path $feed $f))) { Write-CxBad "$f is missing in $feed - run 3-New-ClixSellDemoUpdateFeed.ps1 first"; exit 2 }
}
if (Test-Path -LiteralPath $pidFile) {
  $old = Get-Process -Id ([int](Get-Content -LiteralPath $pidFile)) -ErrorAction SilentlyContinue
  if ($old) { Write-CxWarn "the feed is already running (process $($old.Id))"; exit 0 }
}
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$server = Join-Path $PSScriptRoot 'Serve-ClixSellDemoFeed.ps1'
$p = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$server`"",
  '-FeedDir', "`"$feed`"", '-Port', "$Port", '-LogFile', "`"$log`"")
Set-Content -LiteralPath $pidFile -Value $p.Id -Encoding ASCII
$ok = $false
for ($i = 0; $i -lt 20 -and -not $ok; $i++) {
  Start-Sleep -Milliseconds 500
  try { $r = Invoke-WebRequest -UseBasicParsing -Method Head -Uri "http://127.0.0.1:$Port/clixsell-manifest.json" -TimeoutSec 3; $ok = ($r.StatusCode -eq 200) } catch { }
}
if (-not $ok) { Write-CxBad "the feed did not answer on http://127.0.0.1:$Port/ (see $log)"; exit 3 }
Write-CxOk "TEST update feed running: http://127.0.0.1:$Port/ (process $($p.Id), this computer only)"
Write-CxInfo "requests are logged in $log"
Write-CxInfo 'The updater checks after its start-up delay; to check now (administrator): Restart-Service ClixSellUpdater'
Write-CxInfo 'or, once the new version is installed, press "Check for updates" in Settings.'
