<#
.SYNOPSIS
  ClixSell POS - prepares a PRIVATE TEST update feed in a folder of YOUR choice (no administrator rights).
.DESCRIPTION
  Uses the updater of the INSTALLED ClixSell (the same program the ClixSellUpdater service runs) to:
    1. create a TEST signing key pair once (keys\test-release.key = PRIVATE, keys\test-trust.json = public key);
       the private key stays in this folder only (access limited to your Windows account); it is never copied into
       ClixSell, the feed, a ZIP or GitHub, and it can sign TEST updates only (a production installation refuses it);
    2. put the new release package (the ClixSell-<version>-<commit>.zip from the CI artifact
       "ClixSell-ReleaseCandidate-UNSIGNED-<commit>") into feed\;
    3. write feed\clixsell-manifest.json (environment test, channel test, sequence, 7 days validity, exact size and
       SHA-256 of the package) and sign it (feed\clixsell-manifest.json.sig, Ed25519);
    4. verify the signature AND the whole package exactly as an installation does (verify-package).
  It changes nothing in ClixSell, Windows, services, the firewall or the network.
.PARAMETER ReleaseZip   The release package of the NEWER version (ClixSell-<version>-<commit>.zip, e.g. ClixSell-1.0.1-abcdef1.zip).
.PARAMETER DemoDir      Work folder (default: Documents\ClixSellUpdateDemo).
.PARAMETER Sequence     Must be higher than any sequence this computer installed before (start with 1).
.PARAMETER ExpectedSha256  The SHA-256 of the release package as published in the CI report. When given, the package is
                           refused BEFORE anything is signed if it differs (a damaged or wrong download is never signed).
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\3-New-ClixSellDemoUpdateFeed.ps1 -ReleaseZip "$HOME\Downloads\rc\ClixSell-1.0.1-abcdef1.zip"
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ReleaseZip,
  [string]$DemoDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ClixSellUpdateDemo'),
  [long]$Sequence = 1,
  [int]$Port = 18765,
  [int]$ValidDays = 7,
  [string]$ExpectedSha256 = ''
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellUpdateDemo.Common.ps1')

if (-not (Test-Path -LiteralPath $ReleaseZip)) { throw "release package not found: $ReleaseZip" }
$ReleaseZip = (Resolve-Path -LiteralPath $ReleaseZip).Path
$DemoDir = Assert-CxDemoDir $DemoDir
if ($ExpectedSha256) {
  $got = Get-CxSha256 $ReleaseZip
  if ($got -ne $ExpectedSha256.Trim().ToLowerInvariant()) {
    Write-CxBad "the release package SHA-256 is $got, expected $ExpectedSha256. Download it again; nothing was signed."
    exit 2
  }
  Write-CxOk "release package SHA-256 matches the published value ($got)"
} else {
  Write-CxWarn 'no -ExpectedSha256 given: compare the SHA-256 printed below with the published one before the demo'
}
$keys = Join-Path $DemoDir 'keys'
$feed = Join-Path $DemoDir 'feed'
$work = Join-Path $DemoDir 'work'
foreach ($d in $DemoDir, $keys, $feed) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
$priv = Join-Path $keys 'test-release.key'
$trust = Join-Path $keys 'test-trust.json'

Write-CxTitle 'Installed release (its updater is used)'
$t = Get-CxUpdaterTools
Write-CxInfo "$($t.VersionDir): $($t.Jar)"

Write-CxTitle '1. TEST signing key'
if ((Test-Path -LiteralPath $priv) -and (Test-Path -LiteralPath $trust)) {
  Test-CxPrivateKeyAcl $priv
  Write-CxOk 'existing TEST key pair kept (the installation trusts this public key; private key readable by you only)'
} else {
  $r = Invoke-CxUpdater @('keygen', '--environment', 'test', '--private', $priv, '--trust', $trust)
  $r.Output | ForEach-Object { Write-CxInfo $_ }
  if ($r.ExitCode -ne 0) { throw 'keygen failed' }
  # the private key: readable by this Windows account only (and SYSTEM)
  try { Protect-CxPrivateKey $priv } catch { Remove-Item -LiteralPath $priv, $trust -Force -ErrorAction SilentlyContinue; throw }
  Write-CxOk 'TEST key pair created (private key protected; NEVER share it, NEVER put it in ClixSell or GitHub)'
}
$trustJson = Get-Content -Raw -LiteralPath $trust
if ($trustJson -cmatch 'PRIVATE KEY|privateKey') { throw 'the trust file looks like it contains a private key - stop' }
$tj = $trustJson | ConvertFrom-Json
Write-CxInfo "public key id: $(@($tj.keys)[0].keyId) (environment $(@($tj.keys)[0].environment))"

Write-CxTitle '2. Release package'
Get-ChildItem -LiteralPath $feed -File | Remove-Item -Force
$leaf = Split-Path -Leaf $ReleaseZip
if ($leaf -notmatch '^[A-Za-z0-9._-]{1,120}\.zip$') { throw "unexpected package file name: $leaf" }
Copy-Item -LiteralPath $ReleaseZip -Destination (Join-Path $feed $leaf)
$pkg = Join-Path $feed $leaf
if (Test-Path -LiteralPath $work) { Remove-Item -Recurse -Force -LiteralPath $work }
New-Item -ItemType Directory -Path $work -Force | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem
$z = [IO.Compression.ZipFile]::OpenRead($pkg)
try {
  $entry = $z.Entries | Where-Object { $_.FullName -eq 'release.json' } | Select-Object -First 1
  if (-not $entry) { throw 'the package has no release.json at its root (is it the ClixSell-<version>-<commit>.zip release package?)' }
  $rj = Join-Path $work 'release.json'
  [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $rj, $true)
} finally { $z.Dispose() }
$info = Get-Content -Raw -LiteralPath $rj | ConvertFrom-Json
$newDir = "$($info.version)-$("$($info.sourceCommit)".Substring(0, 7))"
Write-CxInfo "package : $leaf ($((Get-Item -LiteralPath $pkg).Length) bytes, SHA-256 $(Get-CxSha256 $pkg))"
Write-CxInfo "release : $newDir, build $($info.build), schema $($info.schemaLatest)"
$inst = Get-CxUpdateInfo
if ([int]$info.build -le [int]$inst.Build) {
  Write-CxBad "build $($info.build) is NOT newer than the installed build $($inst.Build): the updater would refuse it (anti-downgrade). Use a newer release."
  exit 3
}

Write-CxTitle '3. Signed manifest'
$man = Join-Path $feed 'clixsell-manifest.json'
$url = "http://127.0.0.1:$Port/$leaf"
$r = Invoke-CxUpdater @('manifest', '--release-json', $rj, '--package', $pkg, '--url', $url, '--environment', 'test', '--channel', 'test',
  '--sequence', "$Sequence", '--valid-days', "$ValidDays", '--out', $man)
$r.Output | ForEach-Object { Write-CxInfo $_ }
if ($r.ExitCode -ne 0) { throw 'manifest failed' }
$r = Invoke-CxUpdater @('sign', '--key', $priv, '--trust', $trust, '--manifest', $man)
$r.Output | ForEach-Object { Write-CxInfo $_ }
if ($r.ExitCode -ne 0) { throw 'signing failed' }

Write-CxTitle '4. Verification (exactly the checks the installation makes)'
$vwork = Join-Path $work 'verify'
New-Item -ItemType Directory -Path $vwork -Force | Out-Null
$r = Invoke-CxUpdater @('verify-package', '--manifest', $man, '--sig', "$man.sig", '--trust', $trust, '--environment', 'test', '--channel', 'test',
  '--package', $pkg, '--work', $vwork)
$r.Output | Select-Object -Last 5 | ForEach-Object { Write-CxInfo $_ }
if ($r.ExitCode -ne 0) { throw 'package verification FAILED - do not use this feed' }
Remove-Item -Recurse -Force -LiteralPath $work
$leftover = @(Get-ChildItem -LiteralPath $feed -File | Where-Object { $_.Name -notin @($leaf, 'clixsell-manifest.json', 'clixsell-manifest.json.sig') })
if ($leftover.Count) { throw "unexpected files in the feed: $($leftover.Name -join ', ')" }
Write-CxOk "feed ready: $feed (package + manifest + signature only; the private key is NOT in it)"
Write-CxInfo "trust file for the installation (public key only): $trust"
Write-CxInfo "next: 5-Start-ClixSellDemoFeed.ps1 (and once: 4-Enable-ClixSellTestUpdates.ps1)"
