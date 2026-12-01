<#
ClixSell POS - P-A1 Windows TEST package (native desktop app, NOT the commercial installer).

Run on a Windows 10/11 computer that has: Flutter 3.47.9 with Windows desktop, Visual Studio 2022
("Desktop development with C++"), and JDK 21 (for jlink). From the repository root:

  powershell -ExecutionPolicy Bypass -File tools\windows_pa1\Build-PA1-TestPackage.ps1 -CreateShortcut

What it makes (in -Output, default C:\ClixSell\ClixSell_PA1):
  ClixSellPOS.exe + Flutter files   the native app (no browser)
  runtime\                          a private Java runtime made with jlink (no Java install needed)
  server\clixsell-backend.jar       the existing ClixSell server (SHA-256 checked)
  demo-data\                        a NEW throw-away demo database is created here at first start
  clixsell-client.json              Mode A: start the server on port 8280 with the demo profile
  clixsell-client.cashier.json      Mode B example (not used unless started with --config=)

Network: by default the test server listens ONLY on this computer (127.0.0.1): it is a demo server with
publicly known demo passwords. -AllowLan lets other computers of the store network reach it (needed only
for the Mode B cashier test, W-13); then allow the port in Windows Firewall for PRIVATE networks only.

Safety: it refuses to use an existing -Output folder (it never overwrites a database), it only uses
the demo profile with its own database in demo-data, and it installs nothing in Windows (no service,
no firewall rule, no registry). The desktop shortcut is optional (-CreateShortcut).
#>
[CmdletBinding()]
param(
  [string]$Output = 'C:\ClixSell\ClixSell_PA1',
  [string]$JarPath = 'C:\ClixSell\ClixSell_Windows_Test\clixsell-backend.jar',
  # clixsell-backend.jar built from main 9bdca1f (backend unchanged since, also on this branch)
  [string]$ExpectedJarSha256 = '1A6C152BF82C0300E0F457481F238BB1575287BDCF5CB7AE80B5F9701550E521',
  [int]$Port = 8280,
  [switch]$AllowLan,
  [switch]$CreateShortcut
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path

function Step($text) { Write-Host "`n== $text" -ForegroundColor Cyan }
function Fail($text) { Write-Host "STOPPED: $text" -ForegroundColor Red; exit 1 }
function Write-Utf8NoBom($path, $text) { [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false)) }

Step 'Checking the tools'
foreach ($tool in 'flutter', 'jlink', 'git') {
  if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Fail "$tool is not on PATH (see docs\WINDOWS_DESKTOP_PA1.md)." }
}
if (Test-Path $Output) { Fail "$Output already exists. Choose another -Output folder, or delete it yourself after checking it holds nothing you need." }
if (-not (Test-Path $JarPath)) { Fail "clixsell-backend.jar not found at $JarPath (use -JarPath)." }
$hash = (Get-FileHash -Algorithm SHA256 $JarPath).Hash
if ($hash -ne $ExpectedJarSha256) { Fail "clixsell-backend.jar is not the verified version (SHA-256 $hash)." }

Step 'Building the native Windows app (flutter build windows --release)'
Push-Location $repo
try {
  flutter build windows --release
  if ($LASTEXITCODE -ne 0) { Fail 'flutter build windows failed (see the messages above).' }
  $commit = (git rev-parse HEAD).Trim()
  $dirty = if (git status --porcelain -- lib windows pubspec.yaml pubspec.lock) { 'yes' } else { 'no' }
} finally { Pop-Location }
$release = Join-Path $repo 'build\windows\x64\runner\Release'
if (-not (Test-Path (Join-Path $release 'ClixSellPOS.exe'))) { Fail "ClixSellPOS.exe not found in $release." }

Step "Creating $Output"
New-Item -ItemType Directory -Path $Output | Out-Null
Copy-Item -Path (Join-Path $release '*') -Destination $Output -Recurse
New-Item -ItemType Directory -Path (Join-Path $Output 'server') | Out-Null
Copy-Item $JarPath (Join-Path $Output 'server\clixsell-backend.jar')
New-Item -ItemType Directory -Path (Join-Path $Output 'demo-data\logs') -Force | Out-Null

Step 'Making the private Java runtime (jlink)'
jlink --add-modules ALL-MODULE-PATH --strip-debug --no-header-files --no-man-pages --output (Join-Path $Output 'runtime')
if ($LASTEXITCODE -ne 0) { Fail 'jlink failed.' }
if (-not (Test-Path (Join-Path $Output 'runtime\bin\javaw.exe'))) { Fail 'runtime\bin\javaw.exe was not created.' }

Step 'Writing the settings files'
$demo = Join-Path $Output 'demo-data'
$serverArgs = @('--spring.profiles.active=demo', "--clixsell.backup.dir=$demo\backups")
if (-not $AllowLan) { $serverArgs += '--server.address=127.0.0.1' }
$store = [ordered]@{
  mode      = 'store-server'
  serverUrl = "http://127.0.0.1:$Port/api"
  server    = [ordered]@{
    autoStart   = $true
    java        = 'runtime/bin/javaw.exe'
    jar         = 'server/clixsell-backend.jar'
    database    = 'demo-data/clixsell-pa1-demo.db'
    logFile     = 'demo-data/logs/server.log'
    arguments   = $serverArgs
    environment = [ordered]@{ CLIXSELL_RECEIPT_KEY_FILE = "$demo\receipt-link.key" }
  }
}
Write-Utf8NoBom (Join-Path $Output 'clixsell-client.json') ($store | ConvertTo-Json -Depth 5)
$cashier = [ordered]@{ mode = 'cashier'; serverUrl = "http://192.168.1.20:$Port/api" }
Write-Utf8NoBom (Join-Path $Output 'clixsell-client.cashier.json') ($cashier | ConvertTo-Json)
$version = @"
ClixSell POS - P-A1 Windows test package (not the commercial installer)
app commit: $commit (uncommitted changes in lib/windows/pubspec: $dirty)
server: clixsell-backend.jar SHA-256 $hash
server port: $Port, demo profile, database: $demo\clixsell-pa1-demo.db
reachable from: $(if ($AllowLan) { 'the store network (-AllowLan)' } else { 'this computer only (127.0.0.1)' })
built: $(Get-Date -Format 'yyyy-MM-dd HH:mm')
"@
Write-Utf8NoBom (Join-Path $Output 'VERSION.txt') $version

if ($CreateShortcut) {
  Step 'Creating the desktop shortcut "ClixSell POS (P-A1 test)"'
  $shell = New-Object -ComObject WScript.Shell
  $lnk = $shell.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'ClixSell POS (P-A1 test).lnk'))
  $lnk.TargetPath = Join-Path $Output 'ClixSellPOS.exe'
  $lnk.WorkingDirectory = $Output
  $lnk.IconLocation = (Join-Path $Output 'ClixSellPOS.exe') + ',0'
  $lnk.Save()
}

Step 'Done'
Write-Host "Start: $Output\ClixSellPOS.exe$(if ($CreateShortcut) { ' (or the desktop shortcut)' })"
Write-Host 'Stop the test server afterwards: tools\windows_pa1\Stop-PA1-Server.ps1'
