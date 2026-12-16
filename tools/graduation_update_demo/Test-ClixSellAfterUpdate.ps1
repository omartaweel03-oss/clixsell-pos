<#
.SYNOPSIS
  ClixSell POS - READ-ONLY: checks the result of an automatic update.
.DESCRIPTION
  Shows and checks: installed version/build/commit (release.json, registry, install state, the running server),
  store server health, database schema, who installed it (the automatic updater), the pre-update database backup
  (BACKUP.json + SHA-256 of the copy) and runs the store server's own read-only integrity check ("db-check") on a
  TEMPORARY COPY of that backup (the live database and the backup are never opened for writing).
  Optional -ExpectedBuild / -ExpectedCommit. Run in PowerShell "Run as administrator" to read the backups folder.
#>
[CmdletBinding()]
param([int]$ExpectedBuild = 0, [string]$ExpectedCommit)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')
$bad = 0
function Ok([bool]$c, [string]$t) { if ($c) { Write-CxOk $t } else { Write-CxBad $t; $script:bad++ } }

$i = Get-CxUpdateInfo
Write-CxTitle 'Installed version'
Write-CxInfo "release : $($i.CurrentDir)  version $($i.Version) build $($i.Build) commit $($i.SourceCommit) schema $($i.Schema)"
Write-CxInfo "registry: version $($i.RegistryVersion) build $($i.RegistryBuild) schema $($i.RegistrySchema)"
Write-CxInfo "state   : build $($i.InstallStateBuild), previous $($i.PreviousVersionDir), updated by $($i.UpdatedBy) at $($i.UpdatedAt)"
Ok ($i.Healthy) 'store server healthy'
Ok ("$($i.ServerBuild)" -eq "$($i.Build)") "running store server reports build $($i.ServerBuild) (installed $($i.Build))"
Ok ("$($i.RegistryBuild)" -eq "$($i.Build)") 'registry build matches the installed release'
Ok (-not $i.ServerHold) 'no server hold'
if ($ExpectedBuild -gt 0) { Ok ([int]$i.Build -eq $ExpectedBuild) "build is $ExpectedBuild" }
if ($ExpectedCommit) { Ok ("$($i.SourceCommit)" -like "$ExpectedCommit*") "commit is $ExpectedCommit" }
Ok ("$($i.UpdatedBy)" -eq 'clixsell-updater') "installed by the automatic updater (updatedBy '$($i.UpdatedBy)')"
if ($null -ne $i.SchemaVersion) { Write-CxInfo "database schema: V$($i.SchemaVersion)" }

Write-CxTitle 'Pre-update backup'
$bdir = Join-Path $script:CxDataDir 'backups'
$latest = $null
try { $latest = Get-ChildItem -LiteralPath $bdir -Directory -Filter 'update-*' -ErrorAction Stop | Where-Object { $_.Name -notlike '*.incomplete' } | Sort-Object LastWriteTime | Select-Object -Last 1 } catch { }
if (-not $latest) { Write-CxWarn "no readable update backup in $bdir (run as administrator?)" }
else {
  $rec = Read-CxJson (Join-Path $latest.FullName 'BACKUP.json')
  Write-CxInfo "$($latest.Name): from $($rec.from) to $($rec.to) at $($rec.createdAt), integrity '$($rec.integrityCheck)'"
  $ok = $true
  foreach ($p in $rec.sha256.PSObject.Properties) {
    $f = Join-Path $latest.FullName $p.Name
    $h = Get-CxSha256 $f
    Ok ($h -eq $p.Value) "backup copy $($p.Name) SHA-256 matches BACKUP.json"
    $t = Get-CxUpdaterTools
    $tmp = Join-Path $env:TEMP ("clixsell-dbcheck-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
      Copy-Item -LiteralPath $f -Destination $tmp
      $ErrorActionPreference = 'Continue'
      $out = @(& $t.Java "-Dorg.sqlite.tmpdir=$tmp" -jar (Join-Path $t.Root 'server\clixsell-backend.jar') db-check --database (Join-Path $tmp $p.Name) 2>&1 | ForEach-Object { "$_" })
      $code = $LASTEXITCODE
      $ErrorActionPreference = 'Stop'
      $out | Select-Object -Last 3 | ForEach-Object { Write-CxInfo $_ }
      Ok ($code -eq 0) 'db-check of a temporary copy of the backup passed'
    } finally { Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue }
  }
}
Write-CxTitle 'Result'
if ($bad -eq 0) { Write-CxOk 'all checks passed'; exit 0 } else { Write-CxBad "$bad check(s) failed"; exit 1 }
