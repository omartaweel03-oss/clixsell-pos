<#
.SYNOPSIS
  ClixSell POS - P-A2.1 commercial RELEASE STAGING build (Windows). Not the installer.

.DESCRIPTION
  Builds ONE Git commit into a versioned, self-checked staging folder that a future installer
  (P-A2.4) will package:

    ClixSell-Release-<version>-<commit7>\
      VERSION, release.json         version, exact source commit, toolchain, runtime modules, tests
      SHA256SUMS                    every file's SHA-256 ("<hash>  <path>", sha256sum format)
      BUILD-VERIFICATION.txt        what this build checked, with results
      THIRD-PARTY-NOTICES.txt       licences of what is bundled
      app\                          ClixSellPOS.exe and the Flutter runtime files
      server\clixsell-backend.jar   the backend built from the SAME commit (tests run)
      runtime\                      Java runtime made with jdeps + jlink (javaw.exe: no console)
      config\                       configuration TEMPLATES only (no passwords, no keys)
      service\                      WinSW (pinned, hash-checked) + PRODUCTION service template + checks

  How the source is made exact: the commit is checked out into a fresh, separate Git worktree and
  both the Flutter app and the backend are built from there. Uncommitted changes in your working
  folder are never included, and no older backend JAR is ever reused.

  Safety: no database is opened except a NEW disposable one in the build's own work folder for the
  smoke test (demo profile, 127.0.0.1 only), deleted afterwards. Nothing is installed in Windows,
  no tag or release is created, nothing is pushed.

.PARAMETER Revision
  Commit, branch or tag to build (default HEAD). The exact commit hash is recorded.
.PARAMETER OutputRoot
  Where the staging folder is created (default C:\ClixSell\release). Keep it short (Windows paths).
.PARAMETER DevBuild
  Development-only override: allows a commit that is not on GitHub (origin) and -SkipBackendTests.
  The release is then marked channel=dev and its folder name ends in -DEV. Never ship a DEV build.
.PARAMETER SkipBackendTests
  Only with -DevBuild: package the backend without running its tests.
.PARAMETER FullRuntime
  Use every JDK module instead of the jdeps list (larger; the verified fallback if the minimal
  runtime fails its checks - the build switches to it automatically and records why).
.PARAMETER Zip
  Also write ClixSell-Release-....zip and its .sha256 next to the folder.
.PARAMETER KeepWorkDir
  Keep the build work folder (worktree, logs) for troubleshooting.
.PARAMETER WinSWPath
  Optional local copy of WinSW-x64.exe 2.12.0 (offline build). Must match the pinned SHA-256 in
  tools/windows_service/winsw.lock.json of the commit being built.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\windows_release\Build-ClixSellRelease.ps1 -Revision origin/feature/windows-release-pa21 -Zip
#>
[CmdletBinding()]
param(
  [string]$Revision = 'HEAD',
  [string]$OutputRoot = 'C:\ClixSell\release',
  [switch]$DevBuild,
  [switch]$SkipBackendTests,
  [switch]$FullRuntime,
  [switch]$Zip,
  [switch]$KeepWorkDir,
  # optional local copy of the pinned WinSW file (offline builds); otherwise it is downloaded from the
  # official URL in tools/windows_service/winsw.lock.json. Either way its size and SHA-256 must match.
  [string]$WinSWPath
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ClixSellRelease.Common.ps1')
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$started = Get-Date
$checks = New-Object Collections.Generic.List[string]
function Add-Check([string]$Name, [string]$Result) { $checks.Add(('{0,-52} {1}' -f $Name, $Result)); Write-Ok "$Name : $Result" }

if ($SkipBackendTests -and -not $DevBuild) { Stop-Build '-SkipBackendTests is allowed only together with -DevBuild.' }

# ── 1. Tools ────────────────────────────────────────────────────────────────────────────────
Write-Step '1/9 Checking the build tools'
foreach ($tool in 'git', 'flutter', 'java', 'javac', 'jdeps', 'jlink', 'jar') {
  if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Stop-Build "$tool is not on PATH (see ClixSell_Windows_PA21_Build_Guide_AR.txt)." }
}
$javaVersion = Invoke-Capture 'java' @('-XshowSettings:properties', '-version')
$javaMajor = if ($javaVersion.Output -match 'java\.specification\.version = (\d+)') { [int]$Matches[1] } else { 0 }
$javaVendor = if ($javaVersion.Output -match 'java\.vendor = (.+)') { $Matches[1].Trim() } else { 'unknown' }
$javaRuntimeVersion = if ($javaVersion.Output -match 'java\.runtime\.version = (.+)') { $Matches[1].Trim() } else { 'unknown' }
$javaHome = if ($javaVersion.Output -match 'java\.home = (.+)') { $Matches[1].Trim() } else { '' }
if ($javaMajor -ne 21) { Stop-Build "JDK 21 is required for the bundled runtime (found Java $javaMajor). Set JAVA_HOME / PATH to a JDK 21 (Eclipse Temurin 21 recommended)." }
if (-not (Test-Path (Join-Path $javaHome 'jmods'))) { Stop-Build "The JDK at $javaHome has no jmods folder; jlink needs a full JDK (not a JRE)." }
if ($javaVendor -notmatch 'Eclipse Adoptium') { Write-Warn2 "JDK vendor is '$javaVendor', not Eclipse Adoptium (Temurin). Recorded in release.json; the plan proposes Temurin 21." }
Add-Check 'JDK for runtime and backend' "$javaVendor $javaRuntimeVersion"

$flutter = Invoke-Capture 'flutter' @('--version', '--machine')
if ($flutter.Code -ne 0) { Stop-Build "flutter --version failed:`n$($flutter.Output)" }
$flutterVersion = if ($flutter.Output -match '"frameworkVersion"\s*:\s*"([^"]+)"') { $Matches[1] } else { 'unknown' }
if ($flutterVersion -ne '3.47.9') { Write-Warn2 "Flutter $flutterVersion (the project is tested with 3.47.9)." }
Add-Check 'Flutter' $flutterVersion

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path $vswhere)) { Stop-Build 'Visual Studio Installer (vswhere.exe) not found: install Visual Studio 2022 with "Desktop development with C++".' }
$vs = Invoke-Capture $vswhere @('-latest', '-products', '*', '-requires', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64', '-property', 'displayName')
if ($vs.Code -ne 0 -or -not $vs.Output) { Stop-Build 'Visual Studio with the C++ x64 build tools was not found ("Desktop development with C++").' }
Add-Check 'Visual Studio C++ tools' $vs.Output.Split("`n")[0]

# ── 2. Exact source revision ────────────────────────────────────────────────────────────────
Write-Step '2/9 Resolving the source revision'
$rev = Invoke-Capture 'git' @('-C', $repo, 'rev-parse', '--verify', "$Revision^{commit}")
if ($rev.Code -ne 0) { Stop-Build "Unknown revision '$Revision'." }
$commit = $rev.Output.Trim()
$short = $commit.Substring(0, 7)
$commitDate = (Invoke-Capture 'git' @('-C', $repo, 'show', '-s', '--format=%cI', $commit)).Output
$describe = (Invoke-Capture 'git' @('-C', $repo, 'describe', '--tags', '--always', $commit)).Output
Invoke-Capture 'git' @('-C', $repo, 'fetch', '--quiet', 'origin') | Out-Null
$onRemote = (Invoke-Capture 'git' @('-C', $repo, 'branch', '-r', '--contains', $commit)).Output
$tagged = (Invoke-Capture 'git' @('-C', $repo, 'tag', '--points-at', $commit)).Output
$published = [bool]($onRemote -or $tagged)
if (-not $published -and -not $DevBuild) { Stop-Build "Commit $short is not on GitHub (origin) and has no tag. Push it first, or use -DevBuild for a development build." }
$dirtyHere = (Invoke-Capture 'git' @('-C', $repo, 'status', '--porcelain')).Output
if ($dirtyHere) { Write-Warn2 'Your working folder has uncommitted changes: they are NOT part of this build (it uses the commit only).' }
$channel = if ($DevBuild) { 'dev' } else { 'release-candidate' }
Add-Check 'Source commit' "$commit ($describe), on origin: $published, channel: $channel"

$pubspec = (Invoke-Capture 'git' @('-C', $repo, 'show', "${commit}:pubspec.yaml")).Output
if ($pubspec -notmatch '(?m)^version:\s*(\d+\.\d+\.\d+)\+(\d+)') { Stop-Build 'pubspec.yaml has no version like 1.2.3+4 in that commit.' }
$version = $Matches[1]; $buildNumber = $Matches[2]
$pom = (Invoke-Capture 'git' @('-C', $repo, 'show', "${commit}:backend/pom.xml")).Output
$pomVersion = if ($pom -match '<artifactId>clixsell-backend</artifactId>\s*<version>([^<]+)</version>') { $Matches[1] } else { '' }
if ($pomVersion -ne $version) { Stop-Build "Version mismatch in $short : app (pubspec.yaml) $version, backend (pom.xml) '$pomVersion'. Both must match for a release." }
$migrationFiles = (Invoke-Capture 'git' @('-C', $repo, 'ls-tree', '-r', '--name-only', $commit, 'backend/src/main')).Output.Split("`n") |
  Where-Object { $_ -match '/db/migration/V(\d+)__[^/]+\.(sql|java)$' }
$schema = ($migrationFiles | ForEach-Object { if ($_ -match '/V(\d+)__') { [int]$Matches[1] } } | Measure-Object -Maximum).Maximum
Add-Check 'Version' "$version+$buildNumber (app and backend), schema V$schema ($(@($migrationFiles).Count) migrations)"

$suffix = if ($DevBuild) { '-DEV' } else { '' }
$name = "ClixSell-Release-$version-$short$suffix"
$staging = Join-Path $OutputRoot $name
$work = Join-Path $OutputRoot "w-$short"
if (Test-Path $staging) { Stop-Build "$staging already exists. Delete it yourself (it is a build output) or build another commit." }
if (Test-Path $work) { Stop-Build "$work exists (an earlier build was interrupted). Remove it: git worktree remove --force `"$work\src`"; then delete the folder." }
New-Item -ItemType Directory -Path $work | Out-Null
$src = Join-Path $work 'src'
Invoke-Checked 'git worktree add' 'git' @('-C', $repo, 'worktree', 'add', '--detach', $src, $commit)
$wtHead = (Invoke-Capture 'git' @('-C', $src, 'rev-parse', 'HEAD')).Output
if ($wtHead -ne $commit -or (Invoke-Capture 'git' @('-C', $src, 'status', '--porcelain')).Output) { Stop-Build 'The build worktree is not exactly the requested commit.' }
Add-Check 'Clean build worktree' "$src = $short"

try {
  # ── 3. Backend from the same commit ──────────────────────────────────────────────────────
  Write-Step '3/9 Building the backend (Maven wrapper, dependencies from Maven Central over HTTPS)'
  Push-Location (Join-Path $src 'backend')
  try {
    $mvnArgs = @('-B', '-ntp', 'clean', 'package')
    if ($SkipBackendTests) { $mvnArgs += '-DskipTests' }
    # stderr merged into the log: allowed to contain normal messages (no PowerShell error for it)
    $oldPref = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
      & .\mvnw.cmd @mvnArgs 2>&1 | ForEach-Object { "$_" } | Tee-Object -FilePath (Join-Path $work 'maven.log')
      $mvnExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldPref }
    if ($mvnExit -ne 0) { Stop-Build "Backend build/tests failed (exit code $mvnExit). Log: $work\maven.log" }
  } finally { Pop-Location }
  $mavenLog = Get-Content (Join-Path $work 'maven.log') -Raw
  $testLine = ([regex]::Matches($mavenLog, 'Tests run: (\d+), Failures: (\d+), Errors: (\d+), Skipped: (\d+)\s*$', 'Multiline') | Select-Object -Last 1)
  $backendTests = if ($SkipBackendTests) { 'SKIPPED (-SkipBackendTests, DEV build)' }
    elseif ($testLine) { "run $($testLine.Groups[1].Value), failures $($testLine.Groups[2].Value), errors $($testLine.Groups[3].Value), skipped $($testLine.Groups[4].Value)" }
    else { 'unknown (no summary line)' }
  $jars = @(Get-ChildItem (Join-Path $src 'backend\target') -Filter "clixsell-backend-$version.jar")
  if ($jars.Count -ne 1) { Stop-Build "Expected exactly one backend\target\clixsell-backend-$version.jar from this build." }
  $backendJar = $jars[0].FullName
  if ($jars[0].LastWriteTime -lt $started) { Stop-Build 'The backend JAR is older than this build: refusing to use it.' }
  Add-Check 'Backend JAR built from the same commit' "$($jars[0].Name), tests: $backendTests"

  # automatic updater from the same commit, built and tested with the same pinned Maven wrapper
  if (-not (Test-Path (Join-Path $src 'updater\pom.xml'))) { Stop-Build "Commit $short has no updater\ (made before the auto-update work): build a newer commit." }
  Push-Location (Join-Path $src 'backend')
  try {
    $updArgs = @('-B', '-ntp', '-f', '..\updater\pom.xml', 'clean', 'package')
    if ($SkipBackendTests) { $updArgs += '-DskipTests' }
    $oldPref = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
      & .\mvnw.cmd @updArgs 2>&1 | ForEach-Object { "$_" } | Tee-Object -FilePath (Join-Path $work 'maven-updater.log')
      $updExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldPref }
    if ($updExit -ne 0) { Stop-Build "Updater build/tests failed (exit code $updExit). Log: $work\maven-updater.log" }
  } finally { Pop-Location }
  $updaterJar = Join-Path $src 'updater\target\clixsell-updater.jar'
  if (-not (Test-Path -LiteralPath $updaterJar) -or (Get-Item -LiteralPath $updaterJar).LastWriteTime -lt $started) { Stop-Build 'updater\target\clixsell-updater.jar was not built by this build.' }
  $updLog = Get-Content (Join-Path $work 'maven-updater.log') -Raw
  $updLine = ([regex]::Matches($updLog, 'Tests run: (\d+), Failures: (\d+), Errors: (\d+), Skipped: (\d+)\s*$', 'Multiline') | Select-Object -Last 1)
  $updaterTests = if ($SkipBackendTests) { 'SKIPPED (-SkipBackendTests, DEV build)' } elseif ($updLine) { "run $($updLine.Groups[1].Value), failures $($updLine.Groups[2].Value), skipped $($updLine.Groups[4].Value)" } else { 'unknown' }
  Add-Check 'Updater JAR built from the same commit' "clixsell-updater.jar, tests: $updaterTests"

  # ── 4. Flutter Windows app from the same commit ──────────────────────────────────────────
  Write-Step '4/9 Building the Windows app (flutter build windows --release)'
  Push-Location $src
  try {
    Invoke-Checked 'flutter pub get' 'flutter' @('pub', 'get', '--enforce-lockfile')
    Invoke-Checked 'flutter build windows' 'flutter' @('build', 'windows', '--release')
  } finally { Pop-Location }
  $release = Join-Path $src 'build\windows\x64\runner\Release'
  if (-not (Test-Path (Join-Path $release 'ClixSellPOS.exe'))) { Stop-Build "ClixSellPOS.exe not found in $release." }
  Add-Check 'Windows app (release)' 'ClixSellPOS.exe built'

  # ── 5. Java runtime: jdeps + jlink ───────────────────────────────────────────────────────
  Write-Step '5/9 Making the Java runtime (jdeps + jlink)'
  $exploded = Join-Path $work 'jar'
  New-Item -ItemType Directory -Path $exploded | Out-Null
  Push-Location $exploded
  try { Invoke-Checked 'jar extract' 'jar' @('xf', $backendJar) } finally { Pop-Location }
  $extra = Get-Content (Join-Path $PSScriptRoot 'runtime-modules-extra.txt') | Where-Object { $_ -and -not $_.StartsWith('#') } | ForEach-Object { $_.Trim() }
  $detected = Invoke-Capture 'jdeps' @('--ignore-missing-deps', '--print-module-deps', '--multi-release', '21', '--recursive',
    '--class-path', (Join-Path $exploded 'BOOT-INF\lib\*'), (Join-Path $exploded 'BOOT-INF\classes'))
  $runtimeMode = 'minimal'; $runtimeReason = ''
  $modules = @()
  if ($FullRuntime) { $runtimeMode = 'full'; $runtimeReason = '-FullRuntime requested' }
  else {
    # the module list is the last line (jdeps may print warnings before it)
    $moduleLine = @($detected.Output.Split("`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })[-1]
    if ($detected.Code -ne 0 -or $moduleLine -notmatch '^[a-z0-9.]+(,[a-z0-9.]+)*$') {
      $runtimeMode = 'full'; $runtimeReason = "jdeps could not list the modules: $moduleLine"
    } else {
      $modules = @(@($moduleLine.Split(',')) + @($extra) | Where-Object { $_ } | Sort-Object -Unique)
    }
  }

  function New-Runtime([string]$Mode, [string[]]$Modules) {
    $out = Join-Path $work "runtime-$Mode"
    if (Test-Path $out) { Remove-Item -Recurse -Force $out }
    $add = if ($Mode -eq 'full') { 'ALL-MODULE-PATH' } else { $Modules -join ',' }
    Invoke-Checked "jlink ($Mode)" 'jlink' @('--add-modules', $add, '--strip-debug', '--no-header-files', '--no-man-pages',
      '--compress=zip-6', '--output', $out)
    $out
  }

  # Starts the REAL backend with a runtime on a NEW disposable demo database (127.0.0.1 only),
  # checks health, login and products, then stops it. Returns $null when all is well, else why not.
  function Test-RuntimeWithBackend([string]$Runtime, [string]$Label) {
    $dir = Join-Path $work "smoke-$Label"
    New-Item -ItemType Directory -Path (Join-Path $dir 'data') -Force | Out-Null
    Set-Content -Path (Join-Path $dir 'DISPOSABLE-SMOKE-TEST.txt') -Value 'Disposable ClixSell build smoke test. Deleted after the build.'
    $port = Get-FreePort
    $log = Join-Path $dir 'server.log'
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $Runtime 'bin\java.exe'
    $psi.Arguments = ('-jar "{0}" --server.port={1} --server.address=127.0.0.1 --spring.profiles.active=demo "--clixsell.backup.dir={2}" "--logging.file.name={3}"' -f
      (Join-Path $staging 'server\clixsell-backend.jar'), $port, (Join-Path $dir 'backups'), $log)
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = $dir
    foreach ($n in @('CLIXSELL_ADMIN_PASSWORD', 'CLIXSELL_DB_CREATE', 'CLIXSELL_DB_PATH', 'CLIXSELL_RECEIPT_KEY_FILE', 'CLIXSELL_CORS_ORIGINS', 'JAVA_TOOL_OPTIONS', '_JAVA_OPTIONS')) {
      if ($psi.EnvironmentVariables.ContainsKey($n)) { $psi.EnvironmentVariables.Remove($n) }
    }
    $psi.EnvironmentVariables['CLIXSELL_DB_PATH'] = Join-Path $dir 'data\smoke.db'
    $psi.EnvironmentVariables['CLIXSELL_RECEIPT_KEY_FILE'] = Join-Path $dir 'data\receipt-link.key'
    $proc = [Diagnostics.Process]::Start($psi)
    try {
      $base = "http://127.0.0.1:$port/api"
      $up = $false
      for ($i = 0; $i -lt 180 -and -not $proc.HasExited; $i++) {
        Start-Sleep -Seconds 1
        try { if ((Invoke-RestMethod -Uri "$base/health" -TimeoutSec 3).status -eq 'UP') { $up = $true; break } } catch { }
      }
      if (-not $up) { return "the backend did not answer /api/health within 180 s (exited: $($proc.HasExited)); see $log" }
      # the demo profile adds its data just AFTER /health answers: retry login and products for up to 60 s
      $login = $null; $products = @()
      for ($i = 0; $i -lt 60; $i++) {
        try {
          if (-not $login) {
            $login = Invoke-RestMethod -Method Post -Uri "$base/auth/login" -ContentType 'application/json' -Body '{"username":"shini.cashier","password":"Cashier-Pass-1"}' -TimeoutSec 15
          }
          $products = @(Invoke-RestMethod -Uri "$base/products" -Headers @{ Authorization = "Bearer $($login.token)" } -TimeoutSec 15)
          if ($products.Count -ge 1) { break }
        } catch { $login = $null }
        Start-Sleep -Seconds 1
      }
      if (-not $login -or -not $login.token) { return 'demo login did not succeed within 60 s' }
      if ($products.Count -lt 1) { return 'the demo database returned no products within 60 s' }
      $text = if (Test-Path $log) { Get-Content $log -Raw } else { '' }
      foreach ($bad in 'ClassNotFoundException', 'NoClassDefFoundError', 'UnsatisfiedLinkError', 'NoSuchProviderException', 'module not found') {
        if ($text -match $bad) { return "the server log contains $bad (a runtime module is missing); see $log" }
      }
      $script:smokeDetail = "health UP, login OK, products listed (port $port, disposable DB)"
      return $null
    } catch {
      return "smoke test request failed: $($_.Exception.Message); see $log"
    } finally {
      if (-not $proc.HasExited) { $proc.Kill(); $proc.WaitForExit(15000) | Out-Null }
    }
  }

  # staging folder (server first: the smoke test runs the staged JAR itself)
  New-Item -ItemType Directory -Path $staging | Out-Null
  foreach ($d in 'app', 'server', 'config') { New-Item -ItemType Directory -Path (Join-Path $staging $d) | Out-Null }
  Copy-Item $backendJar (Join-Path $staging 'server\clixsell-backend.jar')

  # Algorithms and locale data loaded BY NAME (invisible to jdeps and to the HTTP smoke test):
  # compiled with the JDK's javac, run with the new runtime.
  $probeDir = Join-Path $work 'probe'
  New-Item -ItemType Directory -Path $probeDir | Out-Null
  Copy-Item (Join-Path $PSScriptRoot 'RuntimeProbe.java') $probeDir
  Invoke-Checked 'javac RuntimeProbe' 'javac' @('-d', $probeDir, (Join-Path $probeDir 'RuntimeProbe.java'))
  function Test-RuntimeProbe([string]$Runtime) {
    $r = Invoke-Capture (Join-Path $Runtime 'bin\java.exe') @('-cp', $probeDir, 'RuntimeProbe')
    if ($r.Code -ne 0) { return "runtime probe failed: $($r.Output)" }
    $script:probeDetail = @($r.Output.Split("`n") | Where-Object { $_ -like 'OK*' }).Count
    return $null
  }

  $runtime = New-Runtime $runtimeMode $modules
  $problem = Test-RuntimeProbe $runtime
  if (-not $problem) { $problem = Test-RuntimeWithBackend $runtime $runtimeMode }
  if ($problem -and $runtimeMode -eq 'minimal') {
    Write-Warn2 "Minimal runtime failed its check: $problem. Falling back to the full JDK module set."
    $runtimeReason = "minimal runtime failed: $problem"
    $runtimeMode = 'full'
    $runtime = New-Runtime 'full' @()
    $problem = Test-RuntimeProbe $runtime
    if (-not $problem) { $problem = Test-RuntimeWithBackend $runtime 'full' }
  }
  if ($problem) { Stop-Build "The backend does not run with the bundled runtime: $problem" }
  # the updater runs on the same runtime: it must have Ed25519 and the HTTP client
  $selftest = Invoke-Capture (Join-Path $runtime 'bin\java.exe') @('-jar', $updaterJar, 'selftest')
  if ($selftest.Code -ne 0 -or $selftest.Output -notmatch 'OK updater') { Stop-Build "The updater does not run with the bundled runtime: $($selftest.Output)" }
  Add-Check 'Updater self-test with the bundled runtime' (@($selftest.Output.Split("`n") | Where-Object { $_ -like 'OK updater*' })[0])
  Copy-Item $runtime (Join-Path $staging 'runtime') -Recurse
  if (-not (Test-Path (Join-Path $staging 'runtime\bin\javaw.exe'))) { Stop-Build 'runtime\bin\javaw.exe missing (needed to run without a console window).' }
  # only "module@version" lines (a JAVA_TOOL_OPTIONS notice on stderr is not a module)
  $runtimeModules = @((Invoke-Capture (Join-Path $staging 'runtime\bin\java.exe') @('--list-modules')).Output.Split("`n") |
    Where-Object { $_.Trim() -match '^[a-z][a-z0-9.]*@' } | ForEach-Object { ($_.Trim() -split '@')[0] })
  $runtimeRelease = Get-Content (Join-Path $staging 'runtime\release') -Raw
  $runtimeJavaVersion = if ($runtimeRelease -match 'JAVA_RUNTIME_VERSION="([^"]+)"') { $Matches[1] } else { $javaRuntimeVersion }
  $runtimeImplementor = if ($runtimeRelease -match 'IMPLEMENTOR="([^"]+)"') { $Matches[1] } else { $javaVendor }
  Add-Check 'Bundled runtime' "$runtimeMode, $(@($runtimeModules).Count) modules, $runtimeImplementor $runtimeJavaVersion$(if ($runtimeReason) { " ($runtimeReason)" })"
  Add-Check 'Runtime probe (Ed25519, EC/ECDH/X25519, ECDHE TLS, Arabic locale)' "$($script:probeDetail) checks OK"
  Add-Check 'Backend started with the bundled runtime' $script:smokeDetail

  # ── 6. App files and configuration templates ─────────────────────────────────────────────
  Write-Step '6/9 Copying the app, the configuration templates and the service files'
  Copy-Item -Path (Join-Path $release '*') -Destination (Join-Path $staging 'app') -Recurse
  Copy-Item -Path (Join-Path $PSScriptRoot 'templates\*') -Destination (Join-Path $staging 'config')
  New-Item -ItemType Directory -Path (Join-Path $staging 'updater') | Out-Null
  Copy-Item -LiteralPath $updaterJar -Destination (Join-Path $staging 'updater\clixsell-updater.jar')
  Add-Check 'App and templates copied' "$(@(Get-ChildItem (Join-Path $staging 'app') -Recurse -File).Count) app files"

  # Microsoft C++ runtime next to ClixSellPOS.exe (real Windows test 2026-12-14: a clean Windows 11 has no
  # MSVCP140.dll / VCRUNTIME140_1.dll). Official redistributable files of THIS build's Visual Studio, each
  # checked for a valid Microsoft signature; exactly the DLLs the app and its plugins import.
  $vcRuntime = Copy-VcRuntimeToApp (Join-Path $staging 'app')
  Add-Check 'Microsoft C++ runtime (app-local, Microsoft-signed)' "$(@($vcRuntime.Files | ForEach-Object { "$(Split-Path $_.file -Leaf) $($_.version)" }) -join ', ') from VC\Redist\MSVC\$($vcRuntime.Redist.Version) ($($vcRuntime.Redist.VisualStudio))"
  $nativeReport = New-Object Collections.Generic.List[string]
  $nativeProblems = Test-NativeDependencies $staging $nativeReport
  $nativeReport | ForEach-Object { Write-Host "      $_" }
  if ($nativeProblems.Count) { Stop-Build "A program in the release needs a DLL that a clean Windows does not have:`n  $($nativeProblems -join "`n  ")" }
  Add-Check 'Native dependencies (clean Windows 10/11)' "$($nativeReport.Count) programs: every DLL shipped or part of Windows"

  # service files: taken from the SAME commit (worktree), WinSW verified against the pinned lock
  $svcSrc = Join-Path $src 'tools\windows_service'
  if (-not (Test-Path (Join-Path $svcSrc 'winsw.lock.json'))) { Stop-Build "Commit $short has no tools/windows_service (made before P-A2.2 S2): build a newer commit." }
  $lock = Get-Content -LiteralPath (Join-Path $svcSrc 'winsw.lock.json') -Raw | ConvertFrom-Json
  $winswFile = Join-Path $work 'winsw\WinSW-x64.exe'
  New-Item -ItemType Directory -Path (Split-Path $winswFile) -Force | Out-Null
  if ($WinSWPath) {
    Copy-Item -LiteralPath $WinSWPath -Destination $winswFile
  } else {
    Write-Host "   downloading $($lock.url)"
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $lock.url -OutFile $winswFile -UseBasicParsing
  }
  $winswHash = Get-Sha256 $winswFile
  $winswSize = (Get-Item -LiteralPath $winswFile).Length
  if ($winswHash -ne $lock.sha256 -or $winswSize -ne [long]$lock.size) {
    Stop-Build "WinSW file does not match the pinned $($lock.product) $($lock.version) (SHA-256 $winswHash, $winswSize bytes; expected $($lock.sha256), $($lock.size) bytes)."
  }
  $winswSig = (Get-AuthenticodeSignature -LiteralPath $winswFile).Status
  if ($winswSig -eq 'HashMismatch') { Stop-Build 'WinSW carries a broken Authenticode signature.' }
  $svcOut = Join-Path $staging 'service'
  New-Item -ItemType Directory -Path $svcOut | Out-Null
  Copy-Item -LiteralPath $winswFile -Destination (Join-Path $svcOut 'ClixSellServer.exe')
  foreach ($f in 'ClixSellServer.xml.template', 'ClixSellUpdater.xml.template', 'ClixSellService.Common.ps1', 'New-ClixSellServiceConfig.ps1', 'winsw.lock.json') {
    Copy-Item -LiteralPath (Join-Path $svcSrc $f) -Destination (Join-Path $svcOut $f)
  }
  Copy-Item -LiteralPath (Join-Path $svcSrc $lock.licenseFile) -Destination (Join-Path $svcOut 'WinSW-LICENSE.txt')
  # the staged template must produce a valid definition for both install modes, and refuse unsafe input
  . (Join-Path $svcOut 'ClixSellService.Common.ps1')
  $null = New-ClixSellServiceXml 'C:\Program Files\ClixSell' 'C:\ProgramData\ClixSell' '127.0.0.1' 8080
  $null = New-ClixSellServiceXml 'C:\Program Files\ClixSell' 'C:\ProgramData\ClixSell' '0.0.0.0' 8080
  $refused = $false
  try { $null = New-ClixSellServiceXml 'C:\Program Files\ClixSell' 'C:\Program Files\ClixSell\data' '127.0.0.1' 8080 } catch { $refused = $true }
  if (-not $refused) { Stop-Build 'The service checks accepted store data inside the program folder.' }
  $null = New-ClixSellUpdaterXml 'C:\Program Files\ClixSell' 'C:\ProgramData\ClixSell' '1.0.0-0000000'
  Add-Check 'Service files (WinSW + production template)' "$($lock.product) $($lock.version) sha256 $winswHash, Authenticode: $winswSig; templates valid (server 127.0.0.1 and 0.0.0.0, updater), unsafe input refused"

  # ── 7. Notices, version information ──────────────────────────────────────────────────────
  Write-Step '7/9 Writing notices and version information'
  $libs = Get-ChildItem (Join-Path $exploded 'BOOT-INF\lib') -Filter *.jar | ForEach-Object { $_.Name } | Sort-Object
  $notices = @(
    'ClixSell POS - third-party components bundled in this release',
    '',
    "Java runtime (runtime\): $runtimeImplementor $runtimeJavaVersion, made with jlink. Licence: GNU GPL v2 with",
    'the Classpath Exception (OpenJDK). Full licences and notices of every module: runtime\legal\.',
    '',
    'Flutter engine and framework (app\): BSD 3-Clause (Google / The Flutter Authors); embedded',
    'third-party notices: app\data\flutter_assets\NOTICES.Z.',
    'Fonts: Roboto and Noto Sans Arabic, SIL Open Font License 1.1 (assets/fonts/*/OFL.txt in the source).',
    'Material Icons: Apache License 2.0.',
    "Microsoft Visual C++ runtime (app\$((@($vcRuntime.Files | ForEach-Object { Split-Path $_.file -Leaf })) -join ', app\')): version $(@($vcRuntime.Files)[0].version),",
    "Microsoft Visual C++ Redistributable files (Visual Studio, VC\Redist\MSVC\$($vcRuntime.Redist.Version)), redistributed",
    'unmodified as permitted by the Visual Studio licence terms (Distributable Code). (C) Microsoft Corporation.',
    "Windows service wrapper (service\ClixSellServer.exe): $($lock.product) $($lock.version), MIT License - full text in",
    'service\WinSW-LICENSE.txt. Unsigned upstream binary, pinned by SHA-256 in service\winsw.lock.json.',
    '',
    'Backend libraries (server\clixsell-backend.jar, BOOT-INF/lib), mostly Apache License 2.0 (Spring),',
    'see each library''s META-INF for its licence:'
  ) + ($libs | ForEach-Object { "  $_" })
  Write-Utf8NoBom (Join-Path $staging 'THIRD-PARTY-NOTICES.txt') (($notices -join "`r`n") + "`r`n")

  $releaseInfo = [ordered]@{
    product = 'ClixSell POS'; version = $version; build = [int]$buildNumber; channel = $channel
    sourceCommit = $commit; sourceDescribe = $describe; sourceCommitDate = $commitDate; sourcePublished = $published
    schemaLatest = "V$schema"; builtAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    flutter = $flutterVersion; jdk = "$javaVendor $javaRuntimeVersion"
    runtime = [ordered]@{ implementor = $runtimeImplementor; version = $runtimeJavaVersion; mode = $runtimeMode; reason = $runtimeReason; modules = @($runtimeModules) }
    backendJar = [ordered]@{ file = 'server/clixsell-backend.jar'; sha256 = (Get-Sha256 (Join-Path $staging 'server\clixsell-backend.jar')); tests = $backendTests }
    app = [ordered]@{ file = 'app/ClixSellPOS.exe'; sha256 = (Get-Sha256 (Join-Path $staging 'app\ClixSellPOS.exe')) }
    vcRuntime = [ordered]@{ deployment = 'app-local'; redistVersion = $vcRuntime.Redist.Version; visualStudio = $vcRuntime.Redist.VisualStudio; files = @($vcRuntime.Files) }
    layoutVersion = 3
    updater = [ordered]@{ file = 'updater/clixsell-updater.jar'; sha256 = (Get-Sha256 (Join-Path $staging 'updater\clixsell-updater.jar')); tests = $updaterTests
      service = 'ClixSellUpdater'; account = 'NT SERVICE\ClixSellUpdater'; template = 'service/ClixSellUpdater.xml.template' }
    service = [ordered]@{ id = 'ClixSellServer'; account = 'NT SERVICE\ClixSellServer'; wrapper = "$($lock.product) $($lock.version)"
      file = 'service/ClixSellServer.exe'; sha256 = $winswHash; size = $winswSize; authenticode = "$winswSig"; license = $lock.license
      template = 'service/ClixSellServer.xml.template' }
    layout = 'P-A2.1 staging (installer will place app/server/runtime under Program Files\ClixSell\versions\<version>; store data stays in ProgramData)'
  }
  Write-Utf8NoBom (Join-Path $staging 'release.json') ($releaseInfo | ConvertTo-Json -Depth 6)
  $versionText = @(
    "product=ClixSell POS", "version=$version", "build=$buildNumber", "channel=$channel",
    "commit=$commit", "describe=$describe", "schema=V$schema",
    "runtime=$runtimeImplementor $runtimeJavaVersion ($runtimeMode)", "flutter=$flutterVersion",
    "service=ClixSellServer ($($lock.product) $($lock.version), NT SERVICE\ClixSellServer)", "updater=ClixSellUpdater (NT SERVICE\ClixSellUpdater)", "layout=3",
    "built_utc=$($releaseInfo.builtAtUtc)"
  ) -join "`r`n"
  Write-Utf8NoBom (Join-Path $staging 'VERSION') ($versionText + "`r`n")
  Add-Check 'VERSION / release.json' "$version+$buildNumber, $short, V$schema"

  # ── 8. Verification report, then hashes ──────────────────────────────────────────────────
  Write-Step '8/9 Verification report and SHA-256 manifest'
  $forbidden = @(Get-ChildItem -LiteralPath $staging -Recurse -File -Force | Where-Object { $n = $_.Name; @($ForbiddenReleasePatterns | Where-Object { $n -like $_ }).Count -gt 0 })
  if ($forbidden.Count) { Stop-Build "Forbidden files in the staging folder: $($forbidden.FullName -join ', ')" }
  Add-Check 'No database, key, log or local settings file' 'none found'
  $report = @(
    'ClixSell POS - build verification (written by Build-ClixSellRelease.ps1)',
    "staging: $name", "commit:  $commit", "started: $($started.ToString('yyyy-MM-dd HH:mm:ss'))", ''
  ) + $checks + @('', 'Native dependencies of every program (imports; delay-loaded separately):') + @($nativeReport | ForEach-Object { "  $_" }) + @('', 'Not checked by this script (manual, see the build guide): the app window, login in the app,',
    'Arabic/English UI, sales, printing. SHA256SUMS covers every file except itself.')
  Write-Utf8NoBom (Join-Path $staging 'BUILD-VERIFICATION.txt') (($report -join "`r`n") + "`r`n")

  $lines = Get-ChildItem -LiteralPath $staging -Recurse -File -Force | Sort-Object FullName | ForEach-Object {
    $rel = Get-RelativePath $staging $_.FullName
    if ($rel -ne 'SHA256SUMS') { "$(Get-Sha256 $_.FullName)  $rel" }
  }
  Write-Utf8NoBom (Join-Path $staging 'SHA256SUMS') (($lines -join "`n") + "`n")

  # ── 9. Self-check, optional ZIP ──────────────────────────────────────────────────────────
  Write-Step '9/9 Checking the finished staging folder'
  $problems = Test-ReleaseFolder $staging
  if ($problems.Count) { Stop-Build "The staging folder is not valid:`n  $($problems -join "`n  ")" }
  Write-Ok "layout and $(@($lines).Count) SHA-256 hashes verified"
  if ($Zip) {
    $zipPath = "$staging.zip"
    Compress-Archive -Path $staging -DestinationPath $zipPath
    Write-Utf8NoBom "$zipPath.sha256" ("$(Get-Sha256 $zipPath)  $(Split-Path $zipPath -Leaf)`n")
    Write-Ok "ZIP: $zipPath"
  }
} finally {
  if (-not $KeepWorkDir) {
    Invoke-Capture 'git' @('-C', $repo, 'worktree', 'remove', '--force', $src) | Out-Null
    # a just-stopped Java process may hold its files for a moment: retry, then tidy Git's worktree list
    for ($i = 0; $i -lt 10 -and (Test-Path $work); $i++) {
      Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
      if (Test-Path $work) { Start-Sleep -Seconds 2 }
    }
    Invoke-Capture 'git' @('-C', $repo, 'worktree', 'prune') | Out-Null
    if (Test-Path $work) { Write-Warn2 "Could not delete $work (files in use). Delete it by hand before building this commit again." }
  }
}

Write-Host "`nDONE: $staging" -ForegroundColor Green
Write-Host "Check it any time:  powershell -ExecutionPolicy Bypass -File tools\windows_release\Verify-ClixSellRelease.ps1 -Path `"$staging`""
Write-Host "Try it (disposable demo data): powershell -ExecutionPolicy Bypass -File tools\windows_release\Start-ClixSellStagingTrial.ps1 -Path `"$staging`""
