<#
.SYNOPSIS
  ClixSell POS - ADMINISTRATOR: ends the demo; this computer goes back to PRODUCTION (automatic updates DISABLED).
.DESCRIPTION
  Moves C:\ProgramData\ClixSell\config\updater.json and update-test-trust.json to <DemoDir>\restored-<time>\
  (kept, not deleted) and restarts the ClixSellUpdater service, which then logs "automatic updates are DISABLED"
  and contacts nothing. The installed version, data, store server and every other setting stay as they are
  (an already installed newer version stays installed; ClixSell never downgrades).
  To enable the demo again later: 4-Enable-ClixSellTestUpdates.ps1.
#>
[CmdletBinding()]
param(
  [string]$DemoDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ClixSellUpdateDemo'),
  [string]$Confirm
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')
$DemoDir = Assert-CxDemoDir $DemoDir
if (-not (Test-CxAdmin)) { Write-CxBad 'Run this in PowerShell opened with "Run as administrator".'; exit 2 }
$cfgDir = Join-Path $script:CxDataDir 'config'
$files = @((Join-Path $cfgDir 'updater.json'), (Join-Path $cfgDir 'update-test-trust.json')) | Where-Object { Test-Path -LiteralPath $_ }
if (-not $files) { Write-CxOk 'already production: no TEST update configuration on this computer'; exit 0 }
Write-CxInfo "will move to $DemoDir\restored-<time>\ : $($files -join ', ')"
Write-CxInfo 'then restart ClixSellUpdater (store server untouched)'
if ($Confirm -ne 'YES') {
  $answer = Read-Host 'Type YES to continue'
  if ($answer -cne 'YES') { Write-CxWarn 'Nothing changed.'; exit 1 }
}
$dest = Join-Path $DemoDir ("restored-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $dest -Force | Out-Null
foreach ($f in $files) { Move-Item -LiteralPath $f -Destination $dest }
Restart-Service -Name ClixSellUpdater
Start-Sleep -Seconds 5
$after = Get-CxUpdateInfo
if (-not $after.UpdatesEnabled) { Write-CxOk "production again: automatic updates DISABLED (installed: $($after.CurrentDir), build $($after.Build)). Old settings kept in $dest" }
else { Write-CxBad 'updates still look enabled - run 1-Inspect-ClixSellUpdate.ps1'; exit 3 }
