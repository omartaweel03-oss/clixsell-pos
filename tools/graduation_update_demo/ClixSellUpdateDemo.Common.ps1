# ClixSell POS - graduation update demo toolkit: shared helpers (Windows PowerShell 5.1 and PowerShell 7).
# Dot-sourced by the scripts in this folder. Defines functions and paths only; changes nothing.
Set-StrictMode -Version 2.0

$script:CxAppDir = Join-Path $env:ProgramFiles 'ClixSell'
$script:CxDataDir = Join-Path $env:ProgramData 'ClixSell'
$script:CxApi = 'http://127.0.0.1:8080/api'
$script:CxRegKey = 'HKLM:\SOFTWARE\ClixSell'
$script:CxDefaultFeedPort = 18765

function Write-CxTitle([string]$Text) { Write-Host ''; Write-Host "== $Text ==" -ForegroundColor Cyan }
function Write-CxOk([string]$Text) { Write-Host "  OK    $Text" -ForegroundColor Green }
function Write-CxWarn([string]$Text) { Write-Host "  NOTE  $Text" -ForegroundColor Yellow }
function Write-CxBad([string]$Text) { Write-Host "  STOP  $Text" -ForegroundColor Red }
function Write-CxInfo([string]$Text) { Write-Host "        $Text" }

function Test-CxAdmin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Read-CxJson([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  try { Get-Content -Raw -LiteralPath $Path -ErrorAction Stop | ConvertFrom-Json } catch { $null }
}

function Get-CxProp($Object, [string]$Name) {
  if ($null -eq $Object) { return $null }
  $p = $Object.PSObject.Properties[$Name]
  if ($p) { $p.Value } else { $null }
}

function Get-CxSha256([string]$Path) {
  $st = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try {
    $h = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($h.ComputeHash($st)) -replace '-', '').ToLowerInvariant() } finally { $h.Dispose() }
  } finally { $st.Dispose() }
}

# The demo work folder must be a dedicated folder: never a drive root, the user profile, Documents/Desktop/Downloads
# themselves or a Windows/ClixSell system folder. The toolkit only ever deletes inside <DemoDir>\feed and <DemoDir>\work.
function Assert-CxDemoDir([string]$Path) {
  $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
  $bad = @([IO.Path]::GetPathRoot($full).TrimEnd('\'), $env:USERPROFILE, [Environment]::GetFolderPath('MyDocuments'),
    [Environment]::GetFolderPath('Desktop'), (Join-Path $env:USERPROFILE 'Downloads'), $env:SystemRoot, $env:ProgramFiles,
    ${env:ProgramFiles(x86)}, $env:ProgramData, (Join-Path $env:ProgramData 'ClixSell')) | Where-Object { $_ } |
    ForEach-Object { $_.TrimEnd('\') }
  if ($bad -contains $full) { throw "DemoDir must be a dedicated folder (for example Documents\ClixSellUpdateDemo), not $full" }
  foreach ($sys in @($env:SystemRoot, $env:ProgramFiles, (Join-Path $env:ProgramData 'ClixSell'))) {
    if ($sys -and $full.StartsWith($sys.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { throw "DemoDir must not be inside $sys" }
  }
  return $full
}

# Limits a private key file to the current user (+ SYSTEM) and verifies it: no other account may read it.
function Protect-CxPrivateKey([string]$Path) {
  $me = [Security.Principal.WindowsIdentity]::GetCurrent()
  & icacls.exe $Path /inheritance:r /grant:r "$($me.Name):(R,W)" /grant:r '*S-1-5-18:(F)' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "icacls could not protect $Path (exit $LASTEXITCODE)" }
  Test-CxPrivateKeyAcl $Path
}
function Test-CxPrivateKeyAcl([string]$Path) {
  $meSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  $allowed = @($meSid, 'S-1-5-18', 'S-1-5-32-544')   # me, SYSTEM, Administrators
  $acl = Get-Acl -LiteralPath $Path
  $others = @($acl.Access | Where-Object { $_.AccessControlType -eq 'Allow' } | ForEach-Object {
      try { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { "$($_.IdentityReference)" }
    } | Where-Object { $allowed -notcontains $_ })
  if ($others.Count) { throw "the private key $Path is readable by other accounts ($($others -join ', ')); run the script again after fixing it" }
}

function Write-CxUtf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }

# The version folder "current" points to (e.g. 1.0.0-03d38cc), or $null.
function Get-CxCurrentDir {
  $cur = Join-Path $script:CxAppDir 'current'
  if (-not (Test-Path -LiteralPath $cur)) { return $null }
  $t = (Get-Item -LiteralPath $cur -Force).Target
  if ($t) { Split-Path -Leaf (@($t)[0]) } else { $null }
}

# The Java runtime + updater of the INSTALLED release (the same files the ClixSellUpdater service runs).
function Get-CxUpdaterTools {
  $dir = Get-CxCurrentDir
  if (-not $dir) { throw 'ClixSell is not installed on this computer (no "current" version folder).' }
  $root = Join-Path $script:CxAppDir "versions\$dir"
  $java = Join-Path $root 'runtime\bin\java.exe'
  $jar = Join-Path $root 'updater\clixsell-updater.jar'
  if (-not (Test-Path -LiteralPath $java) -or -not (Test-Path -LiteralPath $jar)) { throw "The installed release $dir has no updater (runtime\bin\java.exe / updater\clixsell-updater.jar)." }
  [pscustomobject]@{ VersionDir = $dir; Root = $root; Java = $java; Jar = $jar }
}

function Invoke-CxUpdater([string[]]$Arguments) {
  $t = Get-CxUpdaterTools
  # Windows PowerShell 5.1 turns a native program's error output into a terminating error under 'Stop':
  # read it as text and judge the exit code instead
  $ErrorActionPreference = 'Continue'
  $out = @(& $t.Java -jar $t.Jar @Arguments 2>&1 | ForEach-Object { "$_" })
  [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $out }
}

function Get-CxReg([string]$Name) {
  try { (Get-ItemProperty -LiteralPath $script:CxRegKey -Name $Name -ErrorAction Stop).$Name } catch { $null }
}

function Get-CxJsonUrl([string]$Url) {
  try { Invoke-RestMethod -Uri $Url -TimeoutSec 5 -ErrorAction Stop } catch { $null }
}

# Everything the read-only scripts report, as one object (no secrets: the trust file holds PUBLIC keys only).
function Get-CxUpdateInfo {
  $cfgDir = Join-Path $script:CxDataDir 'config'
  $updCfgPath = Join-Path $cfgDir 'updater.json'
  $updCfg = Read-CxJson $updCfgPath
  $env = if ($updCfg -and (Get-CxProp $updCfg 'environment')) { "$(Get-CxProp $updCfg 'environment')" } else { 'production' }
  $trustPath = Get-CxProp $updCfg 'testTrustFile'
  $trust = if ($trustPath) { Read-CxJson $trustPath } else { $null }
  $testKeys = @()
  if ($trust -and (Get-CxProp $trust 'keys')) { $testKeys = @($trust.keys | Where-Object { "$(Get-CxProp $_ 'environment')" -eq 'test' }) }
  $state = Read-CxJson (Join-Path $cfgDir 'install-state.json')
  $cur = Get-CxCurrentDir
  $rel = if ($cur) { Read-CxJson (Join-Path $script:CxAppDir "versions\$cur\release.json") } else { $null }
  $svc = @{}
  foreach ($n in 'ClixSellServer', 'ClixSellUpdater') {
    $s = Get-CimInstance Win32_Service -Filter "Name='$n'" -ErrorAction SilentlyContinue
    $svc[$n] = if ($s) { [pscustomobject]@{ State = $s.State; StartMode = $s.StartMode; Account = $s.StartName } } else { $null }
  }
  $health = Get-CxJsonUrl "$script:CxApi/health"
  $compat = Get-CxJsonUrl "$script:CxApi/system/compatibility"
  $ready = Get-CxJsonUrl "$script:CxApi/system/update-readiness"
  $log = Join-Path $script:CxDataDir 'updates\updater.log'
  $logTail = @()
  $logReadable = $false
  try { $logTail = @(Get-Content -LiteralPath $log -Tail 15 -Encoding UTF8 -ErrorAction Stop | ForEach-Object { [string]$_ }); $logReadable = $true } catch { }
  [pscustomobject]@{
    Installed          = [bool]$cur
    Mode               = Get-CxProp $state 'mode'
    CurrentDir         = $cur
    Version            = Get-CxProp $rel 'version'
    Build              = Get-CxProp $rel 'build'
    SourceCommit       = Get-CxProp $rel 'sourceCommit'
    Schema             = Get-CxProp $rel 'schemaLatest'
    RegistryVersion    = Get-CxReg 'Version'
    RegistryBuild      = Get-CxReg 'Build'
    RegistrySchema     = Get-CxReg 'Schema'
    InstallStateBuild  = Get-CxProp $state 'build'
    PreviousVersionDir = Get-CxProp $state 'previousVersionDir'
    UpdatedBy          = Get-CxProp $state 'updatedBy'
    UpdatedAt          = Get-CxProp $state 'updatedAt'
    ServerHold         = [bool](Get-CxProp $state 'serverHold')
    UpdaterConfigFile  = [bool]$updCfg
    Environment        = $env
    Channel            = if ($updCfg) { Get-CxProp $updCfg 'channel' } else { 'stable' }
    FeedUrl            = if ($updCfg) { Get-CxProp $updCfg 'feedUrl' } else { $null }
    TestKeyCount       = $testKeys.Count
    TestKeyIds         = @($testKeys | ForEach-Object { "$(Get-CxProp $_ 'keyId')" })
    UpdatesEnabled     = ($env -eq 'test' -and $testKeys.Count -gt 0)
    ServerService      = $svc['ClixSellServer']
    UpdaterService     = $svc['ClixSellUpdater']
    Healthy            = ("$(Get-CxProp $health 'status')" -eq 'UP')
    ServerBuild        = Get-CxProp $compat 'build'
    SafeToUpdate       = Get-CxProp $ready 'safeToUpdate'
    NotSafeReasons     = @(Get-CxProp $ready 'reasons')
    OpenShifts         = Get-CxProp $ready 'openShifts'
    SchemaVersion      = Get-CxProp $ready 'schemaVersion'
    LogReadable        = $logReadable
    LogTail            = $logTail
  }
}
