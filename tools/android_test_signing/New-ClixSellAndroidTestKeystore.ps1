<#
.SYNOPSIS
  Creates the owner's PERSISTENT Android TEST/DEMO signing keystore for ClixSell (graduation demo only).

.DESCRIPTION
  Run this ONCE, yourself, on your own computer. It does not need administrator rights and changes nothing in
  ClixSell, Windows services, the firewall or GitHub.

  What it does:
    1. Finds keytool (from a Java JDK, e.g. Android Studio's bundled JBR, or -KeytoolPath).
    2. Asks you for a password (typed hidden, twice). The password is passed to keytool through a process-only
       environment variable, never on the command line, never written to a file, never printed.
    3. Creates <OutDir>\clixsell-android-test.p12 (RSA 3072, 25 years, alias clixsell-test,
       "CN=ClixSell DEMO TEST, O=ClixSell Graduation Test") and limits the folder to your user account.
    4. Writes <OutDir>\clixsell-android-test.p12.base64.txt (the file content for the GitHub secret) and
       prints the certificate SHA-256 fingerprint (public, safe to share).

  The keystore is a TEST key: it is not a Play Store / production key. Keep it and its password private.
  If you lose it, new DEMO APKs can no longer update old ones in place (uninstall + install again).

  Afterwards, only if you decide to (see ClixSell_Owner_Next_Steps.txt), add 4 repository secrets in GitHub
  (Settings > Secrets and variables > Actions > New repository secret):
     CLIXSELL_ANDROID_TEST_KEYSTORE_B64    = the whole content of the .base64.txt file
     CLIXSELL_ANDROID_TEST_KEYSTORE_PASSWORD = your password
     CLIXSELL_ANDROID_TEST_KEY_PASSWORD      = the same password
     CLIXSELL_ANDROID_TEST_KEY_ALIAS         = clixsell-test
  and optionally the repository VARIABLE (not secret) CLIXSELL_ANDROID_TEST_CERT_SHA256 = the printed fingerprint,
  so CI refuses an APK signed with any other key. Then delete the .base64.txt file.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\New-ClixSellAndroidTestKeystore.ps1
#>
[CmdletBinding()]
param(
  [string]$OutDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ClixSellAndroidTestKey'),
  [string]$KeytoolPath = ''
)
$ErrorActionPreference = 'Stop'

function Find-Keytool {
  if ($KeytoolPath) { if (Test-Path -LiteralPath $KeytoolPath -PathType Leaf) { return $KeytoolPath } else { throw "keytool not found at $KeytoolPath" } }
  $candidates = @()
  if ($env:JAVA_HOME) { $candidates += (Join-Path $env:JAVA_HOME 'bin\keytool.exe') }
  $candidates += @(
    "$env:ProgramFiles\Android\Android Studio\jbr\bin\keytool.exe",
    "$env:ProgramFiles\Android\Android Studio\jre\bin\keytool.exe"
  )
  foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c } }
  $cmd = Get-Command keytool -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  throw 'keytool was not found. Install a Java JDK (or Android Studio) or pass -KeytoolPath "C:\...\bin\keytool.exe".'
}

function ConvertTo-Plain([Security.SecureString]$s) {
  $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
  try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
}

$keystore = Join-Path $OutDir 'clixsell-android-test.p12'
$b64File = "$keystore.base64.txt"
if (Test-Path -LiteralPath $keystore) {
  Write-Host "A TEST keystore already exists: $keystore" -ForegroundColor Yellow
  Write-Host 'Nothing was changed. Keep using it (replacing it breaks in-place updates of installed DEMO APKs).'
  exit 3
}
$keytool = Find-Keytool
Write-Host "keytool: $keytool"

$p1 = ConvertTo-Plain (Read-Host 'New keystore password (min. 12 characters)' -AsSecureString)
$p2 = ConvertTo-Plain (Read-Host 'Repeat the password' -AsSecureString)
if ($p1 -ne $p2) { Write-Host 'The passwords differ. Nothing was created.' -ForegroundColor Red; exit 2 }
if ($p1.Length -lt 12) { Write-Host 'Use at least 12 characters. Nothing was created.' -ForegroundColor Red; exit 2 }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
# folder readable by the current user (and SYSTEM) only; inherited permissions removed
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
& icacls.exe $OutDir /inheritance:r /grant:r "${me}:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls failed ($LASTEXITCODE): the folder permissions could not be limited; nothing was created" }

$env:CLIXSELL_KS_PW = $p1
try {
  & $keytool -genkeypair -keystore $keystore -storetype PKCS12 -alias clixsell-test -keyalg RSA -keysize 3072 `
    -validity 9125 -dname 'CN=ClixSell DEMO TEST, O=ClixSell Graduation Test' `
    -storepass:env CLIXSELL_KS_PW -keypass:env CLIXSELL_KS_PW -noprompt
  if ($LASTEXITCODE -ne 0) { throw "keytool failed ($LASTEXITCODE)" }
  $list = & $keytool -list -v -keystore $keystore -storetype PKCS12 -alias clixsell-test -storepass:env CLIXSELL_KS_PW
  $fp = @($list | Where-Object { $_ -match 'SHA256:' } | Select-Object -First 1)
} finally {
  Remove-Item Env:\CLIXSELL_KS_PW -ErrorAction SilentlyContinue
  $p1 = $null; $p2 = $null
}
[IO.File]::WriteAllText($b64File, [Convert]::ToBase64String([IO.File]::ReadAllBytes($keystore)))

Write-Host ''
Write-Host 'OK  persistent Android TEST keystore created' -ForegroundColor Green
Write-Host "    keystore : $keystore   (PRIVATE: never commit, upload or share it)"
Write-Host "    secret   : $b64File   (paste into the GitHub secret, then DELETE this file)"
if ($fp.Count) { Write-Host "    certificate $($fp[0].Trim())   (public)" }
$sha = (Get-FileHash -LiteralPath $keystore -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Host "    keystore file SHA-256: $sha"
Write-Host ''
Write-Host 'Next: see ClixSell_Owner_Next_Steps.txt (GitHub secrets: optional, your decision).'
