<#
.SYNOPSIS
  ClixSell P-A2.2 S1: stops the TEMPORARY test service the normal Windows way (WinSW sends Ctrl+C to
  java.exe -> Spring Boot graceful shutdown, up to 30 s; WinSW kills only after 45 s) and shows the
  shutdown lines of the server log.
#>
[CmdletBinding()] param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'S1.Common.ps1')
Assert-Administrator
$svc = Get-S1Service
if (-not $svc) { Write-Host "The test service $S1ServiceId is not installed."; exit 0 }
Assert-S1ServiceIsOurs $svc
if ($svc.State -eq 'Stopped') { Write-Host 'Already stopped.'; exit 0 }
Write-Step "Stopping $S1ServiceId"
$t = Get-Date
Stop-Service -Name $S1ServiceId
Write-Ok "stopped in $([int]((Get-Date) - $t).TotalSeconds) s"
$log = Join-Path $S1TrialRoot 'logs\server.log'
if (Test-Path $log) { Select-String -Path $log -Pattern 'Commencing graceful shutdown|Graceful shutdown complete|Graceful shutdown aborted' | Select-Object -Last 3 | ForEach-Object { "   $($_.Line)" } }
