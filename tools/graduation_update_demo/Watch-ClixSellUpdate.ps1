<#
.SYNOPSIS
  ClixSell POS - READ-ONLY: watch a real automatic update as it happens (for the demonstration screen).
.DESCRIPTION
  Every few seconds shows: the installed version folder, store server health, whether the store is idle enough to
  update, the newest lines of the updater log (checking, available, downloading, verifying, backup, switching,
  started, INSTALLED / ROLLED_BACK ...) and the requests the TEST feed received. Changes nothing. Ctrl+C to stop.
  (Reading the updater log may need PowerShell "Run as administrator".)
#>
[CmdletBinding()]
param(
  [string]$DemoDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ClixSellUpdateDemo'),
  [int]$EverySeconds = 5,
  [int]$Minutes = 60
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')
$log = Join-Path $script:CxDataDir 'updates\updater.log'
$feedLog = Join-Path $DemoDir 'feed.log'
$seen = -1; $feedSeen = -1; $lastDir = $null
$end = (Get-Date).AddMinutes($Minutes)
Write-CxTitle "Watching ClixSell updates (Ctrl+C to stop)"
while ((Get-Date) -lt $end) {
  $dir = Get-CxCurrentDir
  $health = Get-CxJsonUrl "$script:CxApi/health"
  $ready = Get-CxJsonUrl "$script:CxApi/system/update-readiness"
  if ($dir -ne $lastDir) {
    if ($lastDir) { Write-CxOk "INSTALLED VERSION CHANGED: $lastDir -> $dir" } else { Write-CxInfo "installed version: $dir" }
    $lastDir = $dir
  }
  $lines = @()
  try { $lines = @(Get-Content -LiteralPath $log -Encoding UTF8 -ErrorAction Stop) } catch { }
  if ($seen -lt 0) { $seen = [Math]::Max(0, $lines.Count - 5) }
  for ($i = $seen; $i -lt $lines.Count; $i++) { Write-Host "  updater | $($lines[$i])" }
  $seen = $lines.Count
  $fl = @()
  if (Test-Path -LiteralPath $feedLog) { $fl = @(Get-Content -LiteralPath $feedLog -Encoding UTF8) }
  if ($feedSeen -lt 0) { $feedSeen = $fl.Count }
  for ($i = $feedSeen; $i -lt $fl.Count; $i++) { Write-Host "  feed    | $($fl[$i])" -ForegroundColor DarkGray }
  $feedSeen = $fl.Count
  $state = if ("$(Get-CxProp $health 'status')" -eq 'UP') { 'server UP' } else { 'server not answering (normal for ~1 minute while switching versions)' }
  $idle = if ($null -eq $ready) { '' } elseif ($ready.safeToUpdate) { 'store idle: update allowed' } else { "store busy: $($ready.reasons -join ', ')" }
  Write-Progress -Activity 'ClixSell update watch' -Status "$dir | $state | $idle"
  Start-Sleep -Seconds $EverySeconds
}
