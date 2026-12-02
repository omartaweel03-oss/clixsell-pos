<#
.SYNOPSIS
  ClixSell P-A2.2 S1: registers a TEMPORARY, MANUAL-START Windows test service. Does NOT start it.
.DESCRIPTION
  Run ONLY after the owner has explicitly approved a temporary service test on this computer.

  What it does (and nothing else):
    1. Checks: administrator, typed confirmation, no service named ClixSellS1Test yet, port 8480 free,
       no CLIXSELL_ADMIN_PASSWORD / CLIXSELL_DB_CREATE / CLIXSELL_DB_PATH set for the whole machine,
       a VALID P-A2.1 release folder (Verify rules), and the WinSW 2.12.0 file's SHA-256.
    2. Creates C:\ClixSell\service-test-s1\ (marked DISPOSABLE) with its OWN copies of the server JAR and
       Java runtime from the release folder, an empty demo-data folder and logs. The release folder is
       not changed (its SHA256SUMS stay valid).
    3. Writes service\ClixSellS1Test.xml from the template: startmode MANUAL (never starts with Windows),
       java.exe (graceful stop), 127.0.0.1:8480 only, demo profile, demo database inside the trial folder.
    4. Registers the service (ClixSellS1Test.exe install) and checks Windows shows StartMode = Manual;
       if not, it removes the service again at once.
  No firewall rule, no automatic start, no change to any other ClixSell folder or database.
  Next: Start-ClixSellS1TestService.ps1. Remove everything: Remove-ClixSellS1TestService.ps1.

.PARAMETER ReleasePath  A P-A2.1 staging folder, e.g. C:\ClixSell\release\ClixSell-Release-1.0.0-cdf749e
.PARAMETER WinSWPath    WinSW-x64.exe downloaded by you from https://github.com/winsw/winsw/releases/tag/v2.12.0
.PARAMETER WinSWSha256  The SHA-256 GitHub shows for WinSW-x64.exe on that release page (copy it from there).
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ReleasePath,
  [Parameter(Mandatory = $true)][string]$WinSWPath,
  [Parameter(Mandatory = $true)][string]$WinSWSha256
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'S1.Common.ps1')

Write-Step 'Safety checks'
Assert-Administrator
$existing = Get-S1Service
if ($existing) { Assert-S1ServiceIsOurs $existing; Stop-Build "The test service $S1ServiceId is already installed. Remove it first (Remove-ClixSellS1TestService.ps1)." }
if (-not (Test-PortFree $S1Port)) { Stop-Build "Port $S1Port is in use on this computer. Close what uses it first; the test never changes other programs." }
foreach ($n in 'CLIXSELL_ADMIN_PASSWORD', 'CLIXSELL_DB_CREATE', 'CLIXSELL_DB_PATH') {
  if ([Environment]::GetEnvironmentVariable($n, 'Machine')) { Stop-Build "$n is set for the whole machine; a service would inherit it. Not installing." }
}
if ((Test-Path -LiteralPath $S1TrialRoot) -and -not (Test-S1TrialFolder)) { Stop-Build "$S1TrialRoot exists and is not an S1 test folder: refusing to use it." }
if (Test-S1TrialFolder) { Stop-Build "$S1TrialRoot already exists from an earlier test. Remove it first: Remove-ClixSellS1TestService.ps1 -DeleteTrialFolder" }

$ReleasePath = (Resolve-Path -LiteralPath $ReleasePath).Path
$problems = Test-ReleaseFolder $ReleasePath
if ($problems.Count) { Stop-Build "The release folder is not valid (run Verify-ClixSellRelease.ps1):`n  $($problems -join "`n  ")" }
$info = Get-Content -LiteralPath (Join-Path $ReleasePath 'release.json') -Raw | ConvertFrom-Json
Write-Ok "release $($info.version)+$($info.build) commit $($info.sourceCommit) is valid"

$WinSWPath = (Resolve-Path -LiteralPath $WinSWPath).Path
$hash = Get-Sha256 $WinSWPath
if ($hash -ne $WinSWSha256.Trim().ToLowerInvariant().Replace('sha256:', '')) { Stop-Build "WinSW SHA-256 is $hash, not the value you gave. Download WinSW-x64.exe again from the official v2.12.0 release." }
$ver = (Get-Item -LiteralPath $WinSWPath).VersionInfo.FileVersion
Write-Ok "WinSW file hash matches ($hash), file version $ver"
$sig = Get-AuthenticodeSignature -LiteralPath $WinSWPath
Write-Ok "WinSW Authenticode status: $($sig.Status) (recorded; the hash is the check)"

Write-Host "`nThis registers a TEMPORARY Windows service '$S1ServiceName' (manual start only, demo data,"
Write-Host "127.0.0.1:$S1Port). It does not start it and does not start with Windows. Remove it after the test."
if ((Read-Host 'Type INSTALL to continue') -ne 'INSTALL') { Write-Host 'Nothing was changed.'; exit 0 }

Write-Step "Creating $S1TrialRoot (disposable)"
foreach ($d in 'service', 'server', 'demo-data', 'logs') { New-Item -ItemType Directory -Path (Join-Path $S1TrialRoot $d) -Force | Out-Null }
Set-Content -Path (Join-Path $S1TrialRoot $S1Marker) -Value "Disposable ClixSell S1 service test of $($info.sourceCommit). Demo data only. Safe to delete after Remove-ClixSellS1TestService.ps1."
Copy-Item -LiteralPath (Join-Path $ReleasePath 'server\clixsell-backend.jar') -Destination (Join-Path $S1TrialRoot 'server\clixsell-backend.jar')
Copy-Item -LiteralPath (Join-Path $ReleasePath 'runtime') -Destination (Join-Path $S1TrialRoot 'runtime') -Recurse
if ((Get-Sha256 (Join-Path $S1TrialRoot 'server\clixsell-backend.jar')) -ne $info.backendJar.sha256) { Stop-Build 'The copied server JAR does not match release.json.' }
$java = Join-Path $S1TrialRoot 'runtime\bin\java.exe'
if (-not (Test-Path $java)) { Stop-Build 'runtime\bin\java.exe missing in the copy.' }
$exe = Join-Path $S1TrialRoot "service\$S1ServiceId.exe"
Copy-Item -LiteralPath $WinSWPath -Destination $exe

# every value is XML-escaped before it goes into the template
$values = [ordered]@{
  '{{SERVICE_ID}}'   = $S1ServiceId
  '{{SERVICE_NAME}}' = $S1ServiceName
  '{{PORT}}'         = "$S1Port"
  '{{JAVA_EXE}}'     = $java
  '{{JAR}}'          = (Join-Path $S1TrialRoot 'server\clixsell-backend.jar')
  '{{TRIAL}}'        = $S1TrialRoot
}
$xml = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'ClixSellS1Test.xml.template') -Raw
foreach ($k in $values.Keys) { $xml = $xml.Replace($k, [Security.SecurityElement]::Escape($values[$k])) }
if ($xml -match '\{\{') { Stop-Build 'A template value was not filled in.' }
[xml]$check = $xml   # must be well-formed XML
if ($check.service.startmode -ne 'Manual' -or $check.service.executable -notlike '*\java.exe' -or $xml -notmatch '--server\.address=127\.0\.0\.1') {
  Stop-Build 'The service definition failed its safety check (Manual / java.exe / 127.0.0.1).'
}
Write-Utf8NoBom (Join-Path $S1TrialRoot "service\$S1ServiceId.xml") $xml
Write-Ok 'service definition written and checked (Manual, java.exe, 127.0.0.1)'

Write-Step 'Registering the service (not starting it)'
Invoke-Checked 'WinSW install' $exe @('install')
$svc = Get-S1Service
if (-not $svc) { Stop-Build 'The service was not registered.' }
if ($svc.StartMode -ne 'Manual') {
  & $exe uninstall | Out-Host
  Stop-Build "Windows shows StartMode '$($svc.StartMode)', not Manual: the service was removed again."
}
Write-Ok "registered: $($svc.Name), StartMode $($svc.StartMode), State $($svc.State), account $($svc.StartName)"
Write-Host "`nDONE. Not started. Start it with: Start-ClixSellS1TestService.ps1   Remove it with: Remove-ClixSellS1TestService.ps1 -DeleteTrialFolder" -ForegroundColor Green
