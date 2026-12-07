<#
.SYNOPSIS
  Checks a ClixSell release staging folder (P-A2.1): required layout, no database/key/log files,
  every SHA-256 in SHA256SUMS, and (optionally) that it was built from an expected commit.
  Read-only: it changes nothing.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\windows_release\Verify-ClixSellRelease.ps1 -Path C:\ClixSell\release\ClixSell-Release-1.0.0-abc1234 -ExpectedCommit abc1234
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Path,
  [string]$ExpectedCommit
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellRelease.Common.ps1')
if (-not (Test-Path -LiteralPath $Path -PathType Container)) { Stop-Build "No such folder: $Path" }

Write-Step "Checking $Path"
$problems = Test-ReleaseFolder $Path
$info = $null
try { $info = Get-Content -LiteralPath (Join-Path $Path 'release.json') -Raw | ConvertFrom-Json } catch { $problems.Add('release.json is missing or not valid JSON') }
if ($info) {
  if ($ExpectedCommit -and -not $info.sourceCommit.StartsWith($ExpectedCommit.ToLowerInvariant())) {
    $problems.Add("built from $($info.sourceCommit), expected $ExpectedCommit")
  }
  $jarHash = Get-Sha256 (Join-Path $Path 'server\clixsell-backend.jar')
  if ($jarHash -ne $info.backendJar.sha256) { $problems.Add('server\clixsell-backend.jar differs from release.json') }
  $versionFile = Get-Content -LiteralPath (Join-Path $Path 'VERSION') -Raw
  if ($versionFile -notmatch "(?m)^commit=$($info.sourceCommit)\s*$") { $problems.Add('VERSION and release.json name different commits') }
}
if ($problems.Count) {
  Write-Host "`nINVALID ($($problems.Count) problems):" -ForegroundColor Red
  $problems | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
  exit 1
}
Write-Ok "layout, forbidden files and every SHA-256 checked"
Write-Ok "ClixSell POS $($info.version)+$($info.build) [$($info.channel)] commit $($info.sourceCommit) schema $($info.schemaLatest)"
Write-Ok "runtime: $($info.runtime.implementor) $($info.runtime.version) ($($info.runtime.mode), $(@($info.runtime.modules).Count) modules)"
if ((Get-ReleaseLayoutVersion $Path) -ge 2) {
  Write-Ok "service: $($info.service.id) ($($info.service.wrapper), account $($info.service.account)), wrapper SHA-256 $($info.service.sha256), Authenticode: $($info.service.authenticode)"
} else {
  Write-Ok 'layout 1 (P-A2.1): no service files (valid for that layout)'
}
Write-Host "`nVALID" -ForegroundColor Green
