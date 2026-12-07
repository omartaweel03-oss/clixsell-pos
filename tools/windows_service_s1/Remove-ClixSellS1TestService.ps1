<#
.SYNOPSIS
  ClixSell P-A2.2 S1: removes the TEMPORARY test service completely.
.DESCRIPTION
  1. Stops it (graceful, as Stop-ClixSellS1TestService.ps1) if it runs.
  2. Unregisters it (ClixSellS1Test.exe uninstall; if that file is gone: sc.exe delete ClixSellS1Test).
     Already uninstalled? Then this step is skipped and the checks below still run.
  3. Checks: no service named ClixSellS1Test, no java process of the trial, port 8480 free.
  4. With -DeleteTrialFolder: deletes C:\ClixSell\service-test-s1 only if it carries the DISPOSABLE
     marker AND nothing is left running (it holds demo data, logs and copies of the JAR/runtime only).
  It acts ONLY on the service named ClixSellS1Test whose program is inside the trial folder; it never
  touches any other service, folder, database or release.
#>
[CmdletBinding()] param([switch]$DeleteTrialFolder)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'S1.Common.ps1')
Assert-Administrator
$svc = Get-S1Service
if ($svc) {
  Assert-S1ServiceIsOurs $svc
  if ($svc.State -ne 'Stopped') {
    Write-Step "Stopping $S1ServiceId"
    Stop-Service -Name $S1ServiceId
  }
  Write-Step "Unregistering $S1ServiceId"
  $exe = Join-Path $S1TrialRoot "service\$S1ServiceId.exe"
  if (Test-Path $exe) { & $exe uninstall | Out-Host } else { & sc.exe delete $S1ServiceId | Out-Host }
  for ($i = 0; $i -lt 20 -and (Get-S1Service); $i++) { Start-Sleep -Seconds 1 }
} else { Write-Ok "no service named $S1ServiceId (already uninstalled)" }

Write-Step 'Checking that nothing is left'
$jar = Join-Path $S1TrialRoot 'server\clixsell-backend.jar'
$left = Get-S1Leftovers { Get-S1Service } { @(Get-S1JavaProcesses $jar) } { Test-PortFree $S1Port }
if ($left.Count -gt 0) { $left | ForEach-Object { Write-Warn2 $_ } } else { Write-Ok "no service, no process, port $S1Port free" }

if ($DeleteTrialFolder) {
  switch (Remove-S1TrialFolder $S1TrialRoot $left.Count) {
    'absent'             { Write-Ok "$S1TrialRoot does not exist" }
    'deleted'            { Write-Ok "deleted $S1TrialRoot" }
    'kept-no-marker'     { Write-Warn2 "$S1TrialRoot has no S1 marker: NOT deleted." }
    'kept-still-running' { Write-Warn2 "Not deleting $S1TrialRoot while something is still running." }
  }
}
if ($left.Count -gt 0) { exit 1 }
Write-Host "`nREMOVED." -ForegroundColor Green
