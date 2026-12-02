<#
.SYNOPSIS
  ClixSell P-A2.2 S1: starts the TEMPORARY test service (manual start) and waits for /api/health = UP.
  The service stays manual: it will NOT start again by itself after a Windows restart.
#>
[CmdletBinding()] param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'S1.Common.ps1')
Assert-Administrator
$svc = Get-S1Service
if (-not $svc) { Stop-Build "The test service $S1ServiceId is not installed (Install-ClixSellS1TestService.ps1)." }
Assert-S1ServiceIsOurs $svc
if ($svc.StartMode -ne 'Manual') { Stop-Build "StartMode is '$($svc.StartMode)', expected Manual. Not starting; remove and reinstall." }
Write-Step "Starting $S1ServiceId"
Start-Service -Name $S1ServiceId
if (-not (Wait-S1Health 'UP' 180)) { Stop-Build "No /api/health = UP within 180 s. Logs: $S1TrialRoot\logs" }
Write-Ok "running; $S1Base/health = UP"
Write-Host "Open the app against it (demo data): app\ClixSellPOS.exe --config=<file with serverUrl $S1Base> - see the S1 guide."
