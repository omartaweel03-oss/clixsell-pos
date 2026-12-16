<#
.SYNOPSIS
  ClixSell POS - ONE-TIME, ADMINISTRATOR: lets THIS store computer accept TEST updates from the private demo feed.
.DESCRIPTION
  WHY: a ClixSell installed by double-clicking setup is a PRODUCTION installation. Production trusts no key yet
  (no production signing key exists), so its updater is DISABLED and never contacts any server. To demonstrate a
  real automatic update, this computer must be told - once, by an administrator - to trust YOUR TEST public key.

  WHAT IT CHANGES (nothing else):
    C:\ProgramData\ClixSell\config\updater.json            environment test, channel test,
                                                           feed http://127.0.0.1:<port>/ (this computer only),
                                                           first check 30 s after the updater starts, then hourly
    C:\ProgramData\ClixSell\config\update-test-trust.json   your TEST PUBLIC key (never the private key)
  and restarts the ClixSellUpdater service so it reads them. The store server, the database, the data, passwords,
  services' accounts, the firewall and the network are NOT changed. Existing updater.json / trust files are backed up
  first to <DemoDir>\backup-<time>\.

  HOW (choose one):
    -Method Setup  (recommended) re-runs the SAME ClixSell_Setup.exe that is installed (same version = repair) with
                   /MODE=server /UPDATECONFIG /UPDATETRUST. Setup checks the files itself (test environment only,
                   test keys only, no private key), keeps the data and the network setting, and REFUSES if a cash
                   shift is open or a sale was saved in the last minute. Pass -Installer and -InstallerSha256.
    -Method Manual writes the same two files directly and restarts ClixSellUpdater.
  The script shows what it will do and asks you to type YES (or pass -Confirm YES).

  It does NOT start any update: updates come only while the feed (5-Start-ClixSellDemoFeed.ps1) is running, and
  only when the store is idle (no open shift, nothing being saved, no sale for 10 minutes).

  UNDO (any time): Restore-ClixSellProductionUpdates.ps1 (administrator), or by hand:
    1. delete the two files above   2. Restart-Service ClixSellUpdater   -> updates DISABLED again (production).
.EXAMPLE
  (PowerShell "Run as administrator")
  .\4-Enable-ClixSellTestUpdates.ps1 -Method Setup -Installer "$HOME\Downloads\ClixSell_Setup.exe" -InstallerSha256 102bd694ed653f5978e5a3fb9d84330180ca07160c1c6cf66f6084480f26fdc1
#>
[CmdletBinding()]
param(
  [ValidateSet('Setup', 'Manual')][string]$Method = 'Setup',
  [string]$Installer,
  [string]$InstallerSha256,
  [string]$DemoDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ClixSellUpdateDemo'),
  [int]$Port = 18765,
  [ValidateRange(5, 3600)][int]$InitialDelaySeconds = 30,
  [ValidateRange(1, 24)][int]$CheckIntervalHours = 1,
  [ValidateRange(5, 360)][int]$DeferredRetryMinutes = 5,
  [string]$Confirm
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')
$DemoDir = Assert-CxDemoDir $DemoDir

if (-not (Test-CxAdmin)) { Write-CxBad 'Run this in PowerShell opened with "Run as administrator".'; exit 2 }
$info = Get-CxUpdateInfo
if (-not $info.Installed) { Write-CxBad 'ClixSell is not installed on this computer.'; exit 2 }
if ("$($info.Mode)" -ne 'server') { Write-CxBad "This toolkit is for the STORE SERVER computer (this one is '$($info.Mode)')."; exit 2 }
$trustSrc = Join-Path $DemoDir 'keys\test-trust.json'
if (-not (Test-Path -LiteralPath $trustSrc)) { Write-CxBad "No TEST public key at $trustSrc - run 3-New-ClixSellDemoUpdateFeed.ps1 first."; exit 2 }
$trustText = Get-Content -Raw -LiteralPath $trustSrc
if ($trustText -cmatch 'PRIVATE KEY|privateKey') { Write-CxBad 'The trust file looks like it contains a private key - stop.'; exit 2 }
$trust = $trustText | ConvertFrom-Json
if (@($trust.keys).Count -lt 1 -or @($trust.keys | Where-Object { "$($_.environment)" -ne 'test' }).Count) { Write-CxBad 'The trust file must contain TEST keys only.'; exit 2 }

$cfgDir = Join-Path $script:CxDataDir 'config'
$cfgFile = Join-Path $cfgDir 'updater.json'
$trustDst = Join-Path $cfgDir 'update-test-trust.json'
$newCfg = [ordered]@{ environment = 'test'; channel = 'test'; feedUrl = "http://127.0.0.1:$Port/"; checkIntervalHours = $CheckIntervalHours
  initialDelaySeconds = $InitialDelaySeconds; deferredRetryMinutes = $DeferredRetryMinutes }

Write-CxTitle 'Current state'
Write-CxInfo "installed : $($info.CurrentDir) (build $($info.Build)), updates: $(if ($info.UpdatesEnabled) { "ENABLED ($($info.Environment))" } else { 'DISABLED (production)' })"
Write-CxTitle 'This will'
Write-CxInfo "write   $cfgFile"
Write-CxInfo "        $((($newCfg | ConvertTo-Json -Compress)))"
Write-CxInfo "copy    $trustSrc -> $trustDst (TEST public key $(@($trust.keys)[0].keyId))"
if ($Method -eq 'Setup') { Write-CxInfo "by      re-running $Installer silently (same version, data kept; refused while a shift is open)" }
else { Write-CxInfo 'by      writing the files directly' }
Write-CxInfo 'then    restart the ClixSellUpdater service (the store server keeps running)'
Write-CxInfo "backup  existing files -> $DemoDir\backup-<time>\"
Write-CxInfo 'undo    Restore-ClixSellProductionUpdates.ps1'

if ($Method -eq 'Setup') {
  if (-not $Installer -or -not (Test-Path -LiteralPath $Installer)) { Write-CxBad 'Pass -Installer <ClixSell_Setup.exe of the INSTALLED version>.'; exit 2 }
  if (-not $InstallerSha256) { Write-CxBad 'Pass -InstallerSha256 (the SHA-256 listed in the owner action list) so a wrong file is never run.'; exit 2 }
  $sha = Get-CxSha256 $Installer
  if ($sha -ne $InstallerSha256.ToLowerInvariant()) { Write-CxBad "Installer SHA-256 is $sha, expected $InstallerSha256 - not run."; exit 2 }
  Write-CxOk "installer SHA-256 verified ($sha)"
}
if ($Confirm -ne 'YES') {
  $answer = Read-Host 'Type YES to continue'
  if ($answer -cne 'YES') { Write-CxWarn 'Nothing changed.'; exit 1 }
}

$backup = Join-Path $DemoDir ("backup-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $backup -Force | Out-Null
foreach ($f in $cfgFile, $trustDst) { if (Test-Path -LiteralPath $f) { Copy-Item -LiteralPath $f -Destination $backup } }
Write-CxOk "backup of the previous settings: $backup ($(@(Get-ChildItem -LiteralPath $backup).Count) file(s); none = production)"

if ($Method -eq 'Setup') {
  $tmpCfg = Join-Path $DemoDir 'updater-demo.json'
  Write-CxUtf8 $tmpCfg ($newCfg | ConvertTo-Json)
  $log = Join-Path $DemoDir ("setup-enable-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')
  Write-CxInfo 'running setup (a few minutes; the store server is stopped and started again by setup) ...'
  $p = Start-Process -FilePath $Installer -PassThru -Wait -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"",
    '/MODE=server', "/UPDATECONFIG=`"$tmpCfg`"", "/UPDATETRUST=`"$trustSrc`"")
  if ($p.ExitCode -ne 0) {
    Write-CxBad "setup ended with code $($p.ExitCode): nothing was deleted; see $log and C:\ProgramData\ClixSell\logs\setup-latest.log"
    Write-CxInfo 'A refusal usually means a cash shift is open or a sale was just saved: close shifts, wait a minute, run again.'
    exit 3
  }
  Write-CxOk 'setup finished (same version repaired with the TEST update configuration)'
} else {
  Copy-Item -LiteralPath $trustSrc -Destination $trustDst -Force
  $newCfg['testTrustFile'] = $trustDst
  Write-CxUtf8 $cfgFile ($newCfg | ConvertTo-Json)
  Write-CxOk 'settings written'
  Restart-Service -Name ClixSellUpdater
  Write-CxOk 'ClixSellUpdater restarted'
}

Start-Sleep -Seconds 5
$after = Get-CxUpdateInfo
if ($after.UpdatesEnabled -and $after.Environment -eq 'test') {
  Write-CxOk "TEST updates ENABLED (key $($after.TestKeyIds -join ', '), feed $($after.FeedUrl)). Store server healthy: $($after.Healthy)"
  Write-CxInfo 'No update happens until the feed runs: 5-Start-ClixSellDemoFeed.ps1, then (admin) Restart-Service ClixSellUpdater.'
} else {
  Write-CxBad 'TEST updates are not active - run 1-Inspect-ClixSellUpdate.ps1 and see the updater log.'
  exit 3
}
