# Shared helpers of the ClixSell Windows release tools (P-A2.1). Dot-sourced by the scripts here.
# Written for Windows PowerShell 5.1 (the default on Windows 10/11) and PowerShell 7.

Set-StrictMode -Version 2.0
# native DLL dependencies (Microsoft C++ runtime shipped next to the app; real Windows test 2026-12-14)
. (Join-Path $PSScriptRoot 'NativeDependencies.ps1')

function Write-Step([string]$Text) { Write-Host "`n== $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "   OK  $Text" -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host "   WARN $Text" -ForegroundColor Yellow }

# Stops the script with a clear message (exit code 1). Nothing after it runs.
function Stop-Build([string]$Text) {
  Write-Host "`nSTOPPED: $Text" -ForegroundColor Red
  exit 1
}

# Runs a program and returns its exit code and combined output, WITHOUT turning its stderr into a
# PowerShell error (java -version, git and others write normal output to stderr).
function Invoke-Capture([string]$Exe, [string[]]$Arguments = @()) {
  $old = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $out = & $Exe @Arguments 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
  } finally { $ErrorActionPreference = $old }
  [pscustomobject]@{ Code = $code; Output = (@($out) -join "`n").Trim() }
}

# Runs a program with its output shown live; stops the build when it fails.
function Invoke-Checked([string]$What, [string]$Exe, [string[]]$Arguments = @()) {
  # Out-Host: the program's output is shown, never returned (a function's return value stays clean)
  & $Exe @Arguments | Out-Host
  if ($LASTEXITCODE -ne 0) { Stop-Build "$What failed (exit code $LASTEXITCODE). See the messages above." }
}

function Get-Sha256([string]$Path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant() }

# "relative/path" with forward slashes, relative to $Root.
function Get-RelativePath([string]$Root, [string]$Path) {
  $r = (Resolve-Path -LiteralPath $Root).Path.TrimEnd('\') + '\'
  $p = (Resolve-Path -LiteralPath $Path).Path
  if (-not $p.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)) { throw "$Path is not inside $Root" }
  $p.Substring($r.Length).Replace('\', '/')
}

# A TCP port nobody listens on right now (for the disposable smoke-test server).
function Get-FreePort {
  $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
  $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
  $port
}

# Writes UTF-8 WITHOUT a byte order mark (PowerShell 5.1's "-Encoding utf8" adds one).
function Write-Utf8NoBom([string]$Path, [string]$Text) {
  [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
}

# The files every release staging folder must contain (relative paths). Used by the build and by
# Verify-ClixSellRelease.ps1, so both check the same layout.
$script:RequiredReleaseFiles = @(
  'VERSION',
  'release.json',
  'SHA256SUMS',
  'BUILD-VERIFICATION.txt',
  'THIRD-PARTY-NOTICES.txt',
  'app/ClixSellPOS.exe',
  'app/flutter_windows.dll',
  'app/data/icudtl.dat',
  'app/data/app.so',
  'app/data/flutter_assets/AssetManifest.bin',
  'server/clixsell-backend.jar',
  'runtime/bin/java.exe',
  'runtime/bin/javaw.exe',
  'runtime/release',
  'runtime/legal',
  'config/clixsell-client.store-server.json',
  'config/clixsell-client.cashier.json',
  'config/README.txt'
)

# Layout 2 (P-A2.2 S2) adds the Windows service files. Releases without "layoutVersion" are layout 1
# (P-A2.1) and stay valid without them.
$script:RequiredServiceFiles = @(
  'service/ClixSellServer.exe',
  'service/ClixSellServer.xml.template',
  'service/ClixSellService.Common.ps1',
  'service/New-ClixSellServiceConfig.ps1',
  'service/winsw.lock.json',
  'service/WinSW-LICENSE.txt'
)

# Layout 3 (automatic updates) adds the updater and its service definition.
$script:RequiredUpdaterFiles = @(
  'updater/clixsell-updater.jar',
  'service/ClixSellUpdater.xml.template'
)

# Names that must never appear in a release folder (databases, keys, local settings, backups, and a
# filled-in service definition, which is machine-specific and written only by the installer).
$script:ForbiddenReleasePatterns = @('*.db', '*.db-journal', '*.db-wal', '*.db-shm', '*.server-lock', '*.key', '*.pem',
  '*.p12', '*.pfx', '*.jks', 'receipt-link.key', 'shared_preferences.json', '*.log', '.env', 'settings.xml',
  'ClixSellServer.xml', 'clixsell-client.json', 'installation.json')

# The release layout version recorded in release.json (1 when absent: P-A2.1 releases).
function Get-ReleaseLayoutVersion([string]$Root) {
  $file = Join-Path $Root 'release.json'
  if (-not (Test-Path -LiteralPath $file)) { return 1 }
  $info = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
  $prop = $info.PSObject.Properties['layoutVersion']   # StrictMode-safe: no error when it is absent
  if ($prop) { return [int]$prop.Value } else { return 1 }
}

# Checks a staging folder: required files, nothing forbidden, every file listed in SHA256SUMS with
# the right hash and no unlisted file. Returns a list of problems (empty = valid).
function Test-ReleaseFolder([string]$Root) {
  $problems = New-Object Collections.Generic.List[string]
  foreach ($f in $script:RequiredReleaseFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $Root $f))) { $problems.Add("missing: $f") }
  }
  if ((Get-ReleaseLayoutVersion $Root) -ge 2) {
    foreach ($f in $script:RequiredServiceFiles) {
      if (-not (Test-Path -LiteralPath (Join-Path $Root $f))) { $problems.Add("missing: $f") }
    }
    $exe = Join-Path $Root 'service\ClixSellServer.exe'
    $lockFile = Join-Path $Root 'service\winsw.lock.json'
    if ((Test-Path -LiteralPath $exe) -and (Test-Path -LiteralPath $lockFile)) {
      $lock = Get-Content -LiteralPath $lockFile -Raw | ConvertFrom-Json
      $info = Get-Content -LiteralPath (Join-Path $Root 'release.json') -Raw | ConvertFrom-Json
      $hash = Get-Sha256 $exe
      if ($hash -ne $lock.sha256) { $problems.Add("service\ClixSellServer.exe is not the pinned $($lock.product) $($lock.version)") }
      if ($hash -ne $info.service.sha256) { $problems.Add('service\ClixSellServer.exe differs from release.json') }
      # the pin in the release must also be the pin this repository trusts (when run from the repository)
      $repoLock = Join-Path $PSScriptRoot '..\windows_service\winsw.lock.json'
      if ((Test-Path -LiteralPath $repoLock) -and ((Get-Content -LiteralPath $repoLock -Raw | ConvertFrom-Json).sha256 -ne $lock.sha256)) {
        $problems.Add('service\winsw.lock.json pins a different WinSW than tools/windows_service/winsw.lock.json')
      }
    }
  }
  if ((Get-ReleaseLayoutVersion $Root) -ge 3) {
    foreach ($f in $script:RequiredUpdaterFiles) {
      if (-not (Test-Path -LiteralPath (Join-Path $Root $f))) { $problems.Add("missing: $f") }
    }
  }
  $all = Get-ChildItem -LiteralPath $Root -Recurse -File -Force
  foreach ($file in $all) {
    foreach ($pattern in $script:ForbiddenReleasePatterns) {
      if ($file.Name -like $pattern) { $problems.Add("forbidden file in a release: $(Get-RelativePath $Root $file.FullName)") }
    }
  }
  $sums = Join-Path $Root 'SHA256SUMS'
  if (Test-Path -LiteralPath $sums) {
    $listed = @{}
    foreach ($line in [IO.File]::ReadAllLines($sums)) {
      if ($line -notmatch '^([0-9a-f]{64})  (.+)$') { $problems.Add("bad SHA256SUMS line: $line"); continue }
      $listed[$Matches[2]] = $Matches[1]
    }
    foreach ($file in $all) {
      $rel = Get-RelativePath $Root $file.FullName
      if ($rel -eq 'SHA256SUMS') { continue }
      if (-not $listed.ContainsKey($rel)) { $problems.Add("not in SHA256SUMS: $rel"); continue }
      if ((Get-Sha256 $file.FullName) -ne $listed[$rel]) { $problems.Add("hash mismatch: $rel") }
      $listed.Remove($rel)
    }
    foreach ($rel in $listed.Keys) { $problems.Add("listed in SHA256SUMS but missing: $rel") }
  }
  # every program must start on a CLEAN Windows: each DLL it needs is shipped or part of Windows itself
  foreach ($n in (Test-NativeDependencies $Root)) { $problems.Add("native dependency: $n") }
  foreach ($n in (Test-VcRuntimeSignatures $Root)) { $problems.Add($n) }
  , $problems
}
