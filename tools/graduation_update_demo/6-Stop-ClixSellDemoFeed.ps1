<#
.SYNOPSIS
  ClixSell POS - stops the temporary TEST update feed (no administrator rights).
.DESCRIPTION
  Stops only the feed process this toolkit started (process id in <DemoDir>\feed.pid, checked to be the feed
  script). ClixSell keeps working; without a feed its updater simply finds nothing to install.
#>
[CmdletBinding()]
param([string]$DemoDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ClixSellUpdateDemo'))
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')
$DemoDir = Assert-CxDemoDir $DemoDir
$pidFile = Join-Path $DemoDir 'feed.pid'
if (-not (Test-Path -LiteralPath $pidFile)) { Write-CxOk 'no feed started by this toolkit is running'; exit 0 }
$id = [int](Get-Content -LiteralPath $pidFile)
$proc = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -ErrorAction SilentlyContinue
if ($proc -and "$($proc.CommandLine)" -match 'Serve-ClixSellDemoFeed\.ps1') {
  Stop-Process -Id $id -Force
  Write-CxOk "TEST update feed stopped (process $id)"
} else {
  Write-CxOk 'the feed was not running any more'
}
Remove-Item -LiteralPath $pidFile -Force
