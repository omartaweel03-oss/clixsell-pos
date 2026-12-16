<#
.SYNOPSIS
  ClixSell POS - READ-ONLY: may the store server be updated right now?
.DESCRIPTION
  Asks the store server on THIS computer (GET http://127.0.0.1:8080/api/system/update-readiness, loopback only).
  An update starts only when no cash shift is open, no sale/return/payment is being saved and no write happened
  during the quiet period (10 minutes by default). Otherwise the updater waits; sales are never interrupted.
  CHANGES NOTHING.
#>
[CmdletBinding()]
param([switch]$Wait, [int]$TimeoutMinutes = 30)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')

$end = (Get-Date).AddMinutes($TimeoutMinutes)
do {
  $r = Get-CxJsonUrl "$script:CxApi/system/update-readiness"
  if ($null -eq $r) { Write-CxBad 'The store server does not answer on this computer.'; exit 2 }
  $last = $r.secondsSinceLastWrite
  if ($r.safeToUpdate) {
    Write-CxOk "Safe to update now (open shifts 0, writes in progress 0, last write $last s ago, quiet period $($r.quietPeriodSeconds) s, schema V$($r.schemaVersion))."
    exit 0
  }
  Write-CxWarn ("Not now: {0} - open cash shifts {1}, writes in progress {2}, last write {3} s ago (quiet period {4} s)." -f ($r.reasons -join ', '), $r.openShifts, $r.writesInProgress, $last, $r.quietPeriodSeconds)
  if ($r.reasons -contains 'OPEN_SHIFTS') { Write-CxInfo 'Close every open cash shift (POS -> Shifts) to allow the update.' }
  if ($Wait) { Start-Sleep -Seconds 20 }
} while ($Wait -and (Get-Date) -lt $end)
exit 3
