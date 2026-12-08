<#
.SYNOPSIS
  ClixSell POS - builds the TEST-BUILD Windows installer ClixSell_Setup.exe from a verified release folder (P-A2.3).
.DESCRIPTION
  1. Verifies the release folder with the release rules (layout 3 with service and updater files, every SHA-256,
     no database / key / log / local settings file).
  2. Takes version, build, source commit and schema from its release.json (nothing typed by hand).
  3. Finds Inno Setup 6.3+ (ISCC.exe) and compiles tools\windows_installer\ClixSell.iss with those values.
  4. Writes ClixSell_Setup.exe, its .sha256 and INSTALLER-BUILD.txt into
     <OutputRoot>\<version>-<commit7>\ (refuses an existing output folder).
  It installs nothing, signs nothing, publishes nothing.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\windows_installer\Build-ClixSellInstaller.ps1 -ReleasePath C:\ClixSell\release\ClixSell-Release-1.0.0-6990810
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ReleasePath,
  [string]$OutputRoot = 'C:\ClixSell\installer',
  [string]$IsccPath
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\windows_release\ClixSellRelease.Common.ps1')
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path

Write-Step '1/4 Verifying the release folder'
$ReleasePath = (Resolve-Path -LiteralPath $ReleasePath).Path
$problems = Test-ReleaseFolder $ReleasePath
if ($problems.Count -gt 0) { Stop-Build "The release folder is not valid:`n  $($problems -join "`n  ")" }
if ((Get-ReleaseLayoutVersion $ReleasePath) -lt 3) { Stop-Build 'This release has no automatic updater (layout 1 or 2). Build a release from this branch or newer.' }
$info = Get-Content -LiteralPath (Join-Path $ReleasePath 'release.json') -Raw | ConvertFrom-Json
$version = "$($info.version)"; $build = [int]$info.build; $commit = "$($info.sourceCommit)"; $short = $commit.Substring(0, 7)
$schema = [int]("$($info.schemaLatest)" -replace '[^0-9]', '')
if ($version -notmatch '^\d+\.\d+\.\d+$' -or $build -lt 1 -or $schema -lt 1) { Stop-Build "release.json has unexpected values (version '$version', build $build, schema '$($info.schemaLatest)')." }
$verDir = "$version-$short"
Write-Ok "release $version+$build, commit $commit, schema V$schema, channel $($info.channel)"

Write-Step '2/4 Finding Inno Setup (6.3 or newer)'
if (-not $IsccPath) {
  foreach ($c in @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe")) {
    if (Test-Path -LiteralPath $c) { $IsccPath = $c; break }
  }
}
if (-not $IsccPath -or -not (Test-Path -LiteralPath $IsccPath)) { Stop-Build 'ISCC.exe not found. Install Inno Setup 6 (https://jrsoftware.org/isinfo.php) or pass -IsccPath.' }
# The Inno Setup version, from the most reliable source available. ISCC.exe's own file version can read 0.0.0.0
# (seen on GitHub's windows-2022 image with Inno Setup 6.7.1), so it is used only as a last resort.
function Get-InnoSetupVersion([string]$Iscc) {
  foreach ($key in 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Inno Setup 6_is1',
                   'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Inno Setup 6_is1') {
    $item = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue   # $null when the key is absent
    if (-not $item) { continue }
    $v = $item.PSObject.Properties['DisplayVersion']                           # StrictMode-safe
    if ($v -and "$($v.Value)" -match '^(\d+\.\d+(\.\d+)?)') { return $Matches[1] }
  }
  $banner = (Invoke-Capture $Iscc @('/?')).Output
  if ($banner -match 'Inno Setup (\d+\.\d+\.\d+)') { return $Matches[1] }
  $file = "$((Get-Item -LiteralPath $Iscc).VersionInfo.ProductVersion)" -replace '[^0-9.].*$', ''
  if ($file -and $file -ne '0.0.0.0') { return $file }
  return ''
}
$isccVersion = Get-InnoSetupVersion $IsccPath
if (-not $isccVersion) { Stop-Build "Could not determine the Inno Setup version of $IsccPath." }
if ([version]$isccVersion -lt [version]'6.3') { Stop-Build "Inno Setup $isccVersion is too old: 6.3 or newer is needed (x64compatible)." }
Write-Ok "ISCC $isccVersion"

$installerCommit = (Invoke-Capture 'git' @('-C', $repo, 'rev-parse', 'HEAD')).Output
$dirty = [bool](Invoke-Capture 'git' @('-C', $repo, 'status', '--porcelain', '--', 'tools/windows_installer')).Output
if ($dirty) { Write-Warn2 'tools/windows_installer has uncommitted changes: recorded as DIRTY in INSTALLER-BUILD.txt.' }

Write-Step '3/4 Compiling the installer'
$out = Join-Path $OutputRoot $verDir
if (Test-Path -LiteralPath $out) { Stop-Build "$out already exists. Delete it yourself (build output) or build another release." }
New-Item -ItemType Directory -Path $out | Out-Null
$iss = Join-Path $PSScriptRoot 'ClixSell.iss'
Invoke-Checked 'ISCC' $IsccPath @("/DReleaseDir=$ReleasePath", "/DAppVersion=$version", "/DAppBuild=$build", "/DShortCommit=$short",
  "/DSchemaNumber=$schema", "/DVerDir=$verDir", "/O$out", '/Q', $iss)
$setup = Join-Path $out 'ClixSell_Setup.exe'
if (-not (Test-Path -LiteralPath $setup)) { Stop-Build 'ISCC did not produce ClixSell_Setup.exe.' }

Write-Step '4/4 Hash and build record'
$hash = Get-Sha256 $setup
Write-Utf8NoBom "$setup.sha256" "$hash  ClixSell_Setup.exe`n"
$sig = (Get-AuthenticodeSignature -LiteralPath $setup).Status
$record = @(
  'ClixSell_Setup.exe - TEST BUILD (not signed, not approved for production)',
  "installer sha256:   $hash",
  "installer size:     $((Get-Item -LiteralPath $setup).Length) bytes",
  "authenticode:       $sig",
  "release:            $version+$build  commit $commit  schema V$schema  ($ReleasePath)",
  "installer sources:  commit $installerCommit$(if ($dirty) { ' (DIRTY)' })",
  "inno setup:         $isccVersion",
  "version folder:     versions\$verDir",
  "built:              $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))"
)
Write-Utf8NoBom (Join-Path $out 'INSTALLER-BUILD.txt') (($record -join "`r`n") + "`r`n")
Write-Ok "ClixSell_Setup.exe  sha256 $hash  (Authenticode: $sig)"
Write-Host "`nDONE: $setup`nTEST BUILD: install it only on a disposable Windows test computer or virtual machine." -ForegroundColor Green
