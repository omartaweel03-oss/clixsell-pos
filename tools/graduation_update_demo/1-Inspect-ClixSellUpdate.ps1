<#
.SYNOPSIS
  ClixSell POS - READ-ONLY inspection of the installed version and the automatic updater.
.DESCRIPTION
  Shows: installed version / build / commit / schema, the registry record, the Windows services (state, account),
  the updater configuration (environment, channel, feed, number of TEST public keys), whether this installation
  can receive TEST updates at all, update readiness (open shifts, recent sales) and the end of the updater log.
  CHANGES NOTHING. Works without administrator rights; as administrator it can also read the updater log.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\1-Inspect-ClixSellUpdate.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\1-Inspect-ClixSellUpdate.ps1 -Json     # machine-readable
#>
[CmdletBinding()]
param([switch]$Json)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')

$i = Get-CxUpdateInfo
if ($Json) { $i | ConvertTo-Json -Depth 5; return }

Write-CxTitle 'Installed ClixSell'
if (-not $i.Installed) { Write-CxBad 'ClixSell is not installed on this computer.'; return }
Write-CxInfo "Mode             : $($i.Mode)"
Write-CxInfo "Version folder   : $($i.CurrentDir)"
Write-CxInfo "Version / build  : $($i.Version) / build $($i.Build)"
Write-CxInfo "Source commit    : $($i.SourceCommit)"
Write-CxInfo "Database schema  : $($i.Schema)"
Write-CxInfo "Registry record  : version $($i.RegistryVersion), build $($i.RegistryBuild), schema $($i.RegistrySchema)"
if ($i.UpdatedBy) { Write-CxInfo "Last update      : from $($i.PreviousVersionDir) at $($i.UpdatedAt) by $($i.UpdatedBy)" }
if ($i.ServerHold) { Write-CxBad 'The store server is ON HOLD after a failed update (see docs/AUTO_UPDATE.md).' }

Write-CxTitle 'Windows services'
foreach ($n in 'ServerService', 'UpdaterService') {
  $s = $i.$n
  if ($s) { Write-CxInfo ("{0,-15}: {1}, start {2}, account {3}" -f $n, $s.State, $s.StartMode, $s.Account) } else { Write-CxWarn "$n is not installed" }
}
if ($i.Healthy) { Write-CxOk "store server answers (build $($i.ServerBuild))" } else { Write-CxWarn 'store server does not answer on http://127.0.0.1:8080' }

Write-CxTitle 'Automatic update configuration'
Write-CxInfo "Environment      : $($i.Environment)$(if (-not $i.UpdaterConfigFile) { '  (no updater.json: the default)' })"
Write-CxInfo "Channel          : $($i.Channel)"
Write-CxInfo "Feed             : $(if ($i.FeedUrl) { $i.FeedUrl } else { 'GitHub "latest release" of the ClixSell repository' })"
Write-CxInfo "TEST public keys : $($i.TestKeyCount) $(if ($i.TestKeyIds.Count) { '(' + ($i.TestKeyIds -join ', ') + ')' })"
if ($i.UpdatesEnabled) {
  Write-CxOk 'TEST updates: ENABLED - this computer accepts updates signed by the TEST key(s) above, from the feed above.'
} elseif ($i.Environment -eq 'production') {
  Write-CxWarn 'TEST updates: NOT configured. This is a production installation and no approved production key exists,'
  Write-CxWarn 'so the updater makes NO request at all (by design). One-time setup: 4-Enable-ClixSellTestUpdates.ps1.'
} else {
  Write-CxBad 'A TEST configuration without a valid TEST trust file: the updater refuses to run checks.'
}

Write-CxTitle 'Update readiness (store server on this computer)'
if ($null -eq $i.SafeToUpdate) { Write-CxWarn 'not available (server not running)' }
elseif ($i.SafeToUpdate) { Write-CxOk "safe to update now (schema V$($i.SchemaVersion))" }
else { Write-CxWarn "not now: $($i.NotSafeReasons -join ', ') (open cash shifts: $($i.OpenShifts)). Sales are never interrupted; the update waits." }

Write-CxTitle 'Updater log (last lines)'
if ($i.LogReadable) { $i.LogTail | ForEach-Object { Write-CxInfo $_ } } else { Write-CxWarn 'not readable without administrator rights (C:\ProgramData\ClixSell\updates\updater.log)' }
