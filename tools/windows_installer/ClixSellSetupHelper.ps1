<#
.SYNOPSIS
  ClixSell POS installer helper (P-A2.3, TEST BUILD). Called by ClixSell_Setup.exe (Inno Setup); not for manual use.
.DESCRIPTION
  -Action InstallServer   store's main computer: ProgramData folders, "current" -> this version, the
                          ClixSellServer service (WinSW, NT SERVICE\ClixSellServer, validated definition),
                          a NEW store database + first System Admin ONLY when none exists, folder ACLs, start,
                          /api/health. Upgrades: graceful stop, file copy backup of the database first, and
                          switch back to the previous version if the new one does not come up (same schema only).
  -Action InstallCashier  cashier computer: app only, "current" -> this version, the server address (written
                          only when no settings file exists yet). No store server, no database.
  Both modes also install the automatic updater service ClixSellUpdater (NT SERVICE\ClixSellUpdater, least
  privilege, see Install-Updater). It is stopped first whenever setup runs. Production stays switched off until an
  approved production release key is built into the updater; -UpdateConfigFile/-UpdateTrustFile configure a TEST
  installation (test-signed updates only).
  -Action Uninstall       stops and unregisters OUR service, removes the "current" link and the filled-in
                          service files. NEVER touches C:\ProgramData\ClixSell (database, keys, backups, settings).
  Never: deletes or overwrites a database, key, backup or existing settings file; adds firewall rules; uses
  LocalSystem; enables demo mode; writes a password to disk except the one-time hand-off file it deletes first.
  Exit code 0 = done; anything else = see the log in C:\ProgramData\ClixSell\logs\setup-*.log.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][ValidateSet('InstallServer', 'InstallCashier', 'StartUpdater', 'Uninstall')][string]$Action,
  [Parameter(Mandatory = $true)][string]$AppDir,
  [string]$VersionDir,
  [ValidateSet('127.0.0.1', '0.0.0.0')][string]$BindAddress = '127.0.0.1',
  [string]$PasswordFile,
  [string]$ServerHost,
  [int]$ServerPort = 8080,
  [string]$UpdateConfigFile,
  [string]$UpdateTrustFile
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
# Windows PowerShell 5.1 started from PowerShell 7 inherits its module path and can load the wrong modules
# (seen in CI: the file-hash cmdlet was "not recognized"): use only the machine's own module path.
$machineModules = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
if ($machineModules) { $env:PSModulePath = $machineModules }

$ServiceId = 'ClixSellServer'
$Port = 8080
$AppDir = $AppDir.TrimEnd('\')
$DataDir = Join-Path $env:ProgramData 'ClixSell'
$LogDir = Join-Path $DataDir 'logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$Log = Join-Path $LogDir ('setup-{0}-{1}.log' -f $Action, (Get-Date -Format 'yyyyMMdd-HHmmss'))

function Write-Log([string]$Text) {
  $line = '{0} {1}' -f (Get-Date -Format 'HH:mm:ss'), $Text
  Add-Content -LiteralPath $Log -Value $line
  Copy-Item -LiteralPath $Log -Destination (Join-Path $LogDir 'setup-latest.log') -Force
}
function Fail([string]$Text) { Write-Log "FAILED: $Text"; exit 2 }
# SHA-256 of a file (lower case), with .NET only: no dependence on module auto-loading.
function Get-Sha256([string]$Path) {
  $sha = [Security.Cryptography.SHA256]::Create(); $fs = [IO.File]::OpenRead($Path)
  try { ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $fs.Dispose(); $sha.Dispose() }
}
# Any unexpected error: recorded in the setup log with its line (setup only sees the exit code).
trap {
  $msg = "FAILED (unexpected error): $($_.Exception.Message) [helper line $($_.InvocationInfo.ScriptLineNumber)]"
  try { Write-Log $msg } catch { }
  [Console]::Error.WriteLine($msg)
  exit 3
}

function Get-OurService { Get-CimInstance Win32_Service -Filter "Name='$ServiceId'" -ErrorAction SilentlyContinue }
function Assert-ServiceIsOurs($svc) {
  $expected = Join-Path $AppDir "service\$ServiceId.exe"
  if ($svc -and ($svc.PathName -notlike "*$expected*")) { Fail "a service named $ServiceId exists but runs '$($svc.PathName)': not ours, not touched" }
}
function Test-PortFree([int]$P) {
  try { $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Any, $P); $l.Start(); $l.Stop(); return $true } catch { return $false }
}
function Get-Health([int]$P) {
  try { return (Invoke-RestMethod -Uri "http://127.0.0.1:$P/api/health" -TimeoutSec 3).status } catch { return $null }
}
function Wait-Health([int]$P, [int]$Seconds) {
  for ($i = 0; $i -lt $Seconds; $i++) { if ((Get-Health $P) -eq 'UP') { return $true }; Start-Sleep -Seconds 1 }
  return $false
}
# A directory junction "current" -> versions\<dir>. Removing it with "cmd /c rmdir" deletes ONLY the link,
# never the files it points to (Remove-Item -Recurse on a junction could delete the target in older PowerShell).
function Get-CurrentTarget {
  $c = Join-Path $AppDir 'current'
  if (-not (Test-Path -LiteralPath $c)) { return $null }
  $item = Get-Item -LiteralPath $c -Force
  if ($item.LinkType -ne 'Junction') { Fail "$c exists but is not a junction: not touched" }
  return (Format-PathKey "$(@($item.Target)[0])")
}
# Comparable form of a path: no \\?\ prefix, no trailing backslash, lower case.
function Format-PathKey([string]$P) { ($P -replace '^\\\\\?\\', '').TrimEnd('\').ToLowerInvariant() }
function Set-Current([string]$Dir) {
  $c = Join-Path $AppDir 'current'
  $target = Join-Path $AppDir "versions\$Dir"
  if (-not (Test-Path -LiteralPath $target)) { Fail "version folder missing: $target" }
  if (Test-Path -LiteralPath $c) { Get-CurrentTarget | Out-Null; & cmd.exe /d /c rmdir "$c" | Out-Null }
  & cmd.exe /d /c mklink /J "$c" "$target" | Out-Null
  if ((Get-CurrentTarget) -ne (Format-PathKey $target)) { Fail "could not point $c to $target" }
  Write-Log "current -> $target"
}
function Read-ReleaseInfo([string]$Dir) {
  $f = Join-Path $AppDir "versions\$Dir\release.json"
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
}
function Get-SchemaNumber($info) { if ($info) { [int]("$($info.schemaLatest)" -replace '[^0-9]', '') } else { 0 } }

function Save-State([hashtable]$State) {
  $file = Join-Path $DataDir 'config\install-state.json'
  [IO.File]::WriteAllText($file, ($State | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
}
function Read-State {
  $file = Join-Path $DataDir 'config\install-state.json'
  if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file -Raw | ConvertFrom-Json } else { $null }
}

# Settings file of the app: written ONLY when none exists (never overwrites the store's settings).
function Write-ClientConfigIfMissing([hashtable]$Config) {
  $file = Join-Path $DataDir 'config\clixsell-client.json'
  if (Test-Path -LiteralPath $file) { Write-Log "kept existing $file (not overwritten)"; return }
  [IO.File]::WriteAllText($file, ($Config | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
  Write-Log "wrote $file"
}

# Restricted folders: inheritance removed; Administrators + SYSTEM full, the service account modify.
function Set-RestrictedAcl([string]$Dir) {
  & icacls.exe "$Dir" /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' "NT SERVICE\${ServiceId}:(OI)(CI)M" | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "icacls failed on $Dir" }
  if (@(Get-ChildItem -LiteralPath $Dir -Force).Count -gt 0) {
    & icacls.exe "$Dir\*" /reset /T /C | Out-Null    # existing files inherit the folder's rules
  }
  Write-Log "ACL set: $Dir (Administrators, SYSTEM full; NT SERVICE\$ServiceId modify; no other users)"
}

# Settings: readable by every user (the app reads them), changeable only by administrators.
function Set-ConfigAcl([bool]$WithService) {
  $grants = @('*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-545:(OI)(CI)RX')
  if ($WithService) { $grants += "NT SERVICE\${ServiceId}:(OI)(CI)RX" }
  & icacls.exe (Join-Path $DataDir 'config') /inheritance:r /grant:r @grants | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail 'icacls failed on the config folder' }
  Write-Log 'ACL set: config (Administrators, SYSTEM full; Users read)'
}

# ── Automatic updater (ClixSellUpdater service) ─────────────────────────────────────────────────
# Least privilege: the updater runs as the virtual account NT SERVICE\ClixSellUpdater and gets ONLY:
#   versions\ modify (new version folders) | the program folder: add a subfolder (the "current" link) |
#   the "current" link: delete (to switch it) | updates\ modify (its own folder) | config\install-state.json
#   modify | HKLM\Software\ClixSell set values (the installer's downgrade guard) | server computer only:
#   data\ read (database copy, gate token), backups\ modify, and start/stop/query of the ClixSellServer service.
# Not: the keys folder, logs, settings files, other services, or anything as LocalSystem.
$UpdaterId = 'ClixSellUpdater'
$UpdaterAccount = "NT SERVICE\$UpdaterId"
function Get-UpdaterService { Get-CimInstance Win32_Service -Filter "Name='$UpdaterId'" -ErrorAction SilentlyContinue }
function Assert-UpdaterIsOurs($svc) {
  $expected = Join-Path $AppDir "service\$UpdaterId.exe"
  if ($svc -and ($svc.PathName -notlike "*$expected*")) { Fail "a service named $UpdaterId exists but runs '$($svc.PathName)': not ours, not touched" }
}
# Stops the updater BEFORE setup changes anything (it may be in the middle of an update; it finishes or
# records its step, and repairs it at its next start).
function Stop-Updater {
  $u = Get-UpdaterService
  if (-not $u) { return }
  Assert-UpdaterIsOurs $u
  if ($u.State -ne 'Stopped') { Stop-Service -Name $UpdaterId; Write-Log 'updater service stopped' }
}
function Invoke-Icacls([string]$Path, [string[]]$IcaclsArgs) {
  & icacls.exe $Path @IcaclsArgs | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "icacls $($IcaclsArgs -join ' ') failed on $Path" }
}
function Get-UpdaterSid { (New-Object Security.Principal.NTAccount($UpdaterAccount)).Translate([Security.Principal.SecurityIdentifier]).Value }

# Test installations only: an administrator passes a test update configuration and a TEST trust file.
function Write-UpdaterTestConfig {
  if (-not $UpdateConfigFile) { return }
  $cfg = Get-Content -LiteralPath $UpdateConfigFile -Raw | ConvertFrom-Json
  $allowed = 'environment', 'channel', 'feedUrl', 'checkIntervalHours', 'initialDelaySeconds', 'deferredRetryMinutes'
  foreach ($p in $cfg.PSObject.Properties) { if ($allowed -notcontains $p.Name) { Fail "updater configuration: unknown setting '$($p.Name)'" } }
  if ("$($cfg.environment)" -ne 'test') { Fail 'only a TEST update configuration can be passed to setup (production needs no configuration)' }
  if (-not $UpdateTrustFile -or -not (Test-Path -LiteralPath $UpdateTrustFile)) { Fail 'a test update configuration needs -UpdateTrustFile (test public keys)' }
  $trust = Get-Content -LiteralPath $UpdateTrustFile -Raw | ConvertFrom-Json
  foreach ($k in @($trust.keys)) { if ("$($k.environment)" -ne 'test') { Fail 'the trust file may contain TEST keys only' } }
  if ((Get-Content -LiteralPath $UpdateTrustFile -Raw) -cmatch 'PRIVATE KEY|privateKey') { Fail 'the trust file looks like it contains a private key' }
  $trustCopy = Join-Path $DataDir 'config\update-test-trust.json'
  Copy-Item -LiteralPath $UpdateTrustFile -Destination $trustCopy -Force
  $out = [ordered]@{}
  foreach ($p in $cfg.PSObject.Properties) { $out[$p.Name] = $p.Value }
  $out['testTrustFile'] = $trustCopy
  [IO.File]::WriteAllText((Join-Path $DataDir 'config\updater.json'), ($out | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
  Write-Log "TEST update configuration written (channel $($cfg.channel), feed $($cfg.feedUrl)): this computer accepts TEST-signed updates only"
}

# Registers the updater service (if needed) and grants its rights. Call after every other ACL change.
function Install-Updater([bool]$ServerMode) {
  $versionRoot = Join-Path $AppDir "versions\$VersionDir"
  . (Join-Path $versionRoot 'service\ClixSellService.Common.ps1')
  $lock = Get-WinSWLock
  $exeSrc = Join-Path $versionRoot "service\$ServiceId.exe"
  if ((Get-Sha256 $exeSrc) -ne $lock.sha256) { Fail "service wrapper is not the pinned $($lock.product) $($lock.version)" }
  if (-not (Test-Path -LiteralPath (Join-Path $versionRoot 'updater\clixsell-updater.jar'))) { Fail 'this release has no updater\clixsell-updater.jar' }
  $svcDir = Join-Path $AppDir 'service'
  New-Item -ItemType Directory -Path $svcDir -Force | Out-Null
  Copy-Item -LiteralPath $exeSrc -Destination (Join-Path $svcDir "$UpdaterId.exe") -Force
  $xml = New-ClixSellUpdaterXml $AppDir $DataDir                         # throws if any safety rule fails
  [IO.File]::WriteAllText((Join-Path $svcDir "$UpdaterId.xml"), $xml, (New-Object Text.UTF8Encoding $false))
  $updates = Join-Path $DataDir 'updates'
  New-Item -ItemType Directory -Path (Join-Path $updates 'logs') -Force | Out-Null
  $u = Get-UpdaterService
  Assert-UpdaterIsOurs $u
  if (-not $u) {
    & (Join-Path $svcDir "$UpdaterId.exe") install | Out-Null
    $u = Get-UpdaterService
    if (-not $u) { Fail 'the updater service was not registered' }
    if ($u.StartName -ne $UpdaterAccount) { & (Join-Path $svcDir "$UpdaterId.exe") uninstall | Out-Null; Fail "the updater would run as '$($u.StartName)', not $UpdaterAccount`: removed again" }
    Write-Log "updater service registered: StartMode $($u.StartMode), account $($u.StartName)"
  }
  $who = "${UpdaterAccount}"
  # its own folder: administrators, SYSTEM and the updater only (the server account has no access)
  Invoke-Icacls $updates @('/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F', "${who}:(OI)(CI)M")
  if (@(Get-ChildItem -LiteralPath $updates -Force).Count -gt 0) { & icacls.exe "$updates\*" /reset /T /C | Out-Null }
  Invoke-Icacls (Join-Path $AppDir 'versions') @('/grant', "${who}:(OI)(CI)M")
  Invoke-Icacls $AppDir @('/grant', "${who}:(AD)")                       # this folder only: may create the "current" link
  Invoke-Icacls (Join-Path $AppDir 'current') @('/grant', "${who}:(D)", '/L')   # the link itself (not its target)
  Invoke-Icacls (Join-Path $DataDir 'config') @('/grant', "${who}:(OI)(CI)RX")
  # the installer's record (downgrade guard): the updater may set values, nothing else
  # (.NET registry API: the Get-Acl cmdlet could not resolve this registry path in Windows PowerShell 5.1)
  $regKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('SOFTWARE\ClixSell', [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree)
  try {
    $acl = $regKey.GetAccessControl()
    $rule = New-Object Security.AccessControl.RegistryAccessRule($who, 'QueryValues,SetValue,ReadKey', 'Allow')
    $acl.AddAccessRule($rule); $regKey.SetAccessControl($acl)
  } finally { $regKey.Close() }
  if ($ServerMode) {
    Invoke-Icacls (Join-Path $DataDir 'data') @('/grant', "${who}:(OI)(CI)RX")      # database copy, gate token
    Invoke-Icacls (Join-Path $DataDir 'backups') @('/grant', "${who}:(OI)(CI)M")    # pre-update backups
    # start / stop / query ClixSellServer (RP start, WP stop, LC query status, LO interrogate, RC read control)
    $sid = Get-UpdaterSid
    $sddl = ((& sc.exe sdshow $ServiceId) | Where-Object { $_ -match '^D:' } | Select-Object -First 1)
    if (-not $sddl) { Fail "could not read the permissions of the $ServiceId service" }
    $sddl = "$sddl".Trim()
    if ($sddl -notmatch [regex]::Escape(";;;$sid)")) {
      $ace = "(A;;RPWPLCLORC;;;$sid)"
      $new = if ($sddl.Contains('S:')) { $sddl.Replace('S:', "${ace}S:") } else { "$sddl$ace" }
      & sc.exe sdset $ServiceId $new | Out-Null
      if ($LASTEXITCODE -ne 0) { Fail "could not allow the updater to start/stop $ServiceId" }
    }
  }
  Write-UpdaterTestConfig
  Write-Log "updater rights granted to $who (versions, current link, updates, install record$(if ($ServerMode) { ', data read, backups, start/stop of the server' }))"
}

# After install-state.json exists: the updater may rewrite that one file, then it starts.
# Setup starts the service only AFTER it has written its registry record (-Action StartUpdater), so an update
# can never be overwritten by setup's own record of the older version.
function Grant-UpdaterInstallState {
  Invoke-Icacls (Join-Path $DataDir 'config\install-state.json') @('/grant', "${UpdaterAccount}:M")
}

function Remove-Updater {
  $u = Get-UpdaterService
  if ($u) {
    Assert-UpdaterIsOurs $u
    if ($u.State -ne 'Stopped') { Stop-Service -Name $UpdaterId; Write-Log 'updater service stopped' }
    $exe = Join-Path $AppDir "service\$UpdaterId.exe"
    if (Test-Path -LiteralPath $exe) { & $exe uninstall | Out-Null } else { & sc.exe delete $UpdaterId | Out-Null }
    for ($i = 0; $i -lt 20 -and (Get-UpdaterService); $i++) { Start-Sleep -Seconds 1 }
    Write-Log "updater service unregistered: $(-not (Get-UpdaterService))"
  }
  foreach ($f in "service\$UpdaterId.xml", "service\$UpdaterId.exe") {
    $p = Join-Path $AppDir $f
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
  }
}

# ── Uninstall ───────────────────────────────────────────────────────────────────────────────────
if ($Action -eq 'Uninstall') {
  Write-Log "uninstall (ProgramData is never touched)"
  Remove-Updater                                                          # first: it must not start an update now
  $svc = Get-OurService
  if ($svc) {
    Assert-ServiceIsOurs $svc
    if ($svc.State -ne 'Stopped') { Stop-Service -Name $ServiceId; Write-Log 'service stopped (graceful)' }
    $exe = Join-Path $AppDir "service\$ServiceId.exe"
    if (Test-Path -LiteralPath $exe) { & $exe uninstall | Out-Null } else { & sc.exe delete $ServiceId | Out-Null }
    for ($i = 0; $i -lt 20 -and (Get-OurService); $i++) { Start-Sleep -Seconds 1 }
    Write-Log "service unregistered: $(-not (Get-OurService))"
  }
  $c = Join-Path $AppDir 'current'
  if (Test-Path -LiteralPath $c) { Get-CurrentTarget | Out-Null; & cmd.exe /d /c rmdir "$c" | Out-Null; Write-Log 'removed the current link (link only)' }
  foreach ($f in "service\$ServiceId.xml", "service\$ServiceId.exe") {
    $p = Join-Path $AppDir $f
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
  }
  Write-Log "done; store data kept in $DataDir"
  exit 0
}

if ($Action -eq 'StartUpdater') {
  $u = Get-UpdaterService
  if (-not $u) { Fail 'the updater service is not installed' }
  Assert-UpdaterIsOurs $u
  if ($u.StartName -ne $UpdaterAccount) { Fail "the updater runs as '$($u.StartName)', not $UpdaterAccount" }
  Start-Service -Name $UpdaterId
  Write-Log "updater service started (first check after its start-up delay, then every few hours; production stays off until a production key is approved)"
  exit 0
}

# ── Common install checks ───────────────────────────────────────────────────────────────────────
if (-not $VersionDir) { Fail '-VersionDir missing' }
$newInfo = Read-ReleaseInfo $VersionDir
if (-not $newInfo) { Fail "release.json missing in versions\$VersionDir" }
foreach ($d in 'config', 'logs') { New-Item -ItemType Directory -Path (Join-Path $DataDir $d) -Force | Out-Null }
Stop-Updater                                                              # before anything changes
$state = Read-State
Write-Log "$Action $($newInfo.version)+$($newInfo.build) commit $($newInfo.sourceCommit) schema $($newInfo.schemaLatest); previous: $(if ($state) { $state.versionDir } else { 'none' })"

# never go back to an older release or schema (a migrated database must not meet older programs)
if ($state -and $state.PSObject.Properties['build'] -and [int]$state.build -gt [int]$newInfo.build) { Fail "installed build $($state.build) is newer than $($newInfo.build): no downgrade" }
if ($state -and $state.PSObject.Properties['schema'] -and [int]$state.schema -gt (Get-SchemaNumber $newInfo)) { Fail "installed schema V$($state.schema) is newer than $($newInfo.schemaLatest): no downgrade" }

# ── Cashier ─────────────────────────────────────────────────────────────────────────────────────
if ($Action -eq 'InstallCashier') {
  if (Get-OurService) { Fail "this computer runs the $ServiceId service (store server): use Store server mode, or uninstall first" }
  Set-Current $VersionDir
  if ($ServerHost) {
    if ($ServerHost -notmatch '^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$' -or $ServerPort -lt 1 -or $ServerPort -gt 65535) { Fail "invalid server address '$($ServerHost):$ServerPort'" }
    Write-ClientConfigIfMissing @{ mode = 'cashier'; serverUrl = "http://$($ServerHost):$ServerPort/api" }
  }
  Set-ConfigAcl $false
  Install-Updater $false
  Save-State @{ mode = 'cashier'; version = $newInfo.version; build = [int]$newInfo.build; schema = (Get-SchemaNumber $newInfo);
    versionDir = $VersionDir; sourceCommit = $newInfo.sourceCommit; installedAt = (Get-Date).ToString('s') }
  Grant-UpdaterInstallState
  Write-Log 'cashier installation done (app and updater; no store server, no database)'
  exit 0
}

# ── Store server ────────────────────────────────────────────────────────────────────────────────
foreach ($n in 'CLIXSELL_ADMIN_PASSWORD', 'CLIXSELL_DB_CREATE', 'CLIXSELL_DB_PATH', 'SPRING_PROFILES_ACTIVE') {
  if ([Environment]::GetEnvironmentVariable($n, 'Machine')) { Fail "$n is set for the whole machine; remove it first (the server must not inherit it)" }
}
$versionRoot = Join-Path $AppDir "versions\$VersionDir"
. (Join-Path $versionRoot 'service\ClixSellService.Common.ps1')   # New-ClixSellServiceXml + checks, from THIS release
$lock = Get-WinSWLock
$svcExeSrc = Join-Path $versionRoot "service\$ServiceId.exe"
$hash = Get-Sha256 $svcExeSrc
if ($hash -ne $lock.sha256) { Fail "service wrapper is not the pinned $($lock.product) $($lock.version)" }

foreach ($d in 'data', 'keys', 'backups', 'logs', 'config', 'updates') { New-Item -ItemType Directory -Path (Join-Path $DataDir $d) -Force | Out-Null }
$db = Join-Path $DataDir 'data\clixsell.db'
$svc = Get-OurService
Assert-ServiceIsOurs $svc
$previousDir = if ($state -and $state.PSObject.Properties['versionDir']) { "$($state.versionDir)" } else { '' }
$oldInfo = if ($previousDir) { Read-ReleaseInfo $previousDir } else { $null }

if ($svc) {
  # upgrade / repair: graceful stop first, so nothing writes the database while it is copied
  if ($svc.State -ne 'Stopped') { Stop-Service -Name $ServiceId; Write-Log 'service stopped (graceful)' }
} elseif (-not (Test-PortFree $Port)) {
  Fail "port $Port is already used by another program on this computer"
}
if (Test-Path -LiteralPath $db) {
  # any existing database (upgrade, repair, or reinstall after an uninstall) is copied BEFORE a possibly newer
  # server starts and migrates it; the copy is checked byte for byte
  $copy = Join-Path $DataDir ('backups\pre-install-{0}-{1}.db' -f $VersionDir, (Get-Date -Format 'yyyyMMdd-HHmmss'))
  Copy-Item -LiteralPath $db -Destination $copy
  if ((Get-Sha256 $copy) -ne (Get-Sha256 $db)) { Fail 'the pre-install backup copy does not match the database' }
  Write-Log "pre-install backup of the existing database: $copy"
}

Set-Current $VersionDir
$svcDir = Join-Path $AppDir 'service'
New-Item -ItemType Directory -Path $svcDir -Force | Out-Null
Copy-Item -LiteralPath $svcExeSrc -Destination (Join-Path $svcDir "$ServiceId.exe") -Force
$xml = New-ClixSellServiceXml $AppDir $DataDir $BindAddress $Port            # throws if any safety rule fails
[IO.File]::WriteAllText((Join-Path $svcDir "$ServiceId.xml"), $xml, (New-Object Text.UTF8Encoding $false))
Write-Log "service definition written and validated (bind $BindAddress, account NT SERVICE\$ServiceId)"

if (-not $svc) {
  & (Join-Path $svcDir "$ServiceId.exe") install | Out-Null
  $svc = Get-OurService
  if (-not $svc) { Fail 'the service was not registered' }
  if ($svc.StartName -ne "NT SERVICE\$ServiceId") { & (Join-Path $svcDir "$ServiceId.exe") uninstall | Out-Null; Fail "the service would run as '$($svc.StartName)', not NT SERVICE\${ServiceId}: removed again" }
  Write-Log "service registered: StartMode $($svc.StartMode), account $($svc.StartName)"
}

# programs readable by the service account (explicit, in addition to the default Users rule)
& icacls.exe (Join-Path $AppDir 'versions') /grant "NT SERVICE\${ServiceId}:(OI)(CI)RX" | Out-Null
& icacls.exe $svcDir /grant "NT SERVICE\${ServiceId}:(OI)(CI)RX" | Out-Null

if (-not (Test-Path -LiteralPath $db)) {
  # NEW store: create the database and the first System Admin once, with the owner's password.
  if (-not $PasswordFile -or -not (Test-Path -LiteralPath $PasswordFile)) { Fail 'no database yet and no administrator password was given' }
  $password = @(Get-Content -LiteralPath $PasswordFile -Encoding UTF8)[0]
  Remove-Item -LiteralPath $PasswordFile -Force                          # gone from disk before Java starts
  $initPort = 0
  $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $l.Start(); $initPort = $l.LocalEndpoint.Port; $l.Stop()
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = Join-Path $AppDir 'current\runtime\bin\java.exe'
  $psi.Arguments = ('-jar "{0}" --server.port={1} --server.address=127.0.0.1 --spring.profiles.active=production --clixsell.demo-data=false --clixsell.db.create-if-missing=true --clixsell.system-admin.allow-demo-password=false "--logging.file.name={2}"' -f
    (Join-Path $AppDir 'current\server\clixsell-backend.jar'), $initPort, (Join-Path $LogDir 'first-start.log'))
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = (Join-Path $DataDir 'data')
  foreach ($n in 'JAVA_TOOL_OPTIONS', '_JAVA_OPTIONS', 'SPRING_PROFILES_ACTIVE') { if ($psi.EnvironmentVariables.ContainsKey($n)) { $psi.EnvironmentVariables.Remove($n) } }
  $psi.EnvironmentVariables['CLIXSELL_DB_PATH'] = $db
  $psi.EnvironmentVariables['CLIXSELL_RECEIPT_KEY_FILE'] = Join-Path $DataDir 'keys\receipt-link.key'
  $psi.EnvironmentVariables['CLIXSELL_ADMIN_PASSWORD'] = $password      # this one process only, never saved
  $proc = [Diagnostics.Process]::Start($psi)
  $password = $null
  $ok = $false
  try {
    $body = (@{ username = 'sysadmin'; password = $psi.EnvironmentVariables['CLIXSELL_ADMIN_PASSWORD'] } | ConvertTo-Json)
    for ($i = 0; $i -lt 180 -and -not $proc.HasExited; $i++) {
      Start-Sleep -Seconds 1
      try { if ((Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$initPort/api/auth/login" -ContentType 'application/json' -Body $body -TimeoutSec 5).token) { $ok = $true; break } } catch { }
    }
    $body = $null
  } finally {
    # the admin is committed once its login works; the idle process is then ended (SQLite commits are atomic)
    if (-not $proc.HasExited) { Start-Sleep -Seconds 3; $proc.Kill(); $proc.WaitForExit(15000) | Out-Null }
    $psi.EnvironmentVariables.Remove('CLIXSELL_ADMIN_PASSWORD')
  }
  if (-not $ok) { Fail "the new store database could not be initialised (see $LogDir\first-start.log)" }
  Write-Log 'new store database created; first System Admin "sysadmin" created with the owner''s password'
} else {
  if ($PasswordFile -and (Test-Path -LiteralPath $PasswordFile)) { Remove-Item -LiteralPath $PasswordFile -Force }
  Write-Log "existing store database kept: $db"
}

foreach ($d in 'data', 'keys', 'backups', 'logs') { Set-RestrictedAcl (Join-Path $DataDir $d) }
Set-ConfigAcl $true
Install-Updater $true                                                     # after the ACLs above (they reset folders)
Write-ClientConfigIfMissing @{ mode = 'store-server'; serverUrl = "http://127.0.0.1:$Port/api"; server = @{ autoStart = $false } }

Start-Service -Name $ServiceId
if (-not (Wait-Health $Port 180)) {
  Write-Log "the new version did not answer /api/health within 180 s"
  if ($svc -and $previousDir -and $oldInfo -and (Get-SchemaNumber $oldInfo) -eq (Get-SchemaNumber $newInfo) -and $previousDir -ne $VersionDir) {
    Stop-Service -Name $ServiceId -ErrorAction SilentlyContinue
    Set-Current $previousDir
    Start-Service -Name $ServiceId
    $back = Wait-Health $Port 180
    Fail "switched back to $previousDir (same schema); previous version healthy: $back"
  }
  Fail "the service is not healthy. Nothing was rolled back automatically (a newer schema may already be in the database). Logs: $LogDir"
}
Save-State @{ mode = 'server'; version = $newInfo.version; build = [int]$newInfo.build; schema = (Get-SchemaNumber $newInfo);
  versionDir = $VersionDir; previousVersionDir = $previousDir; bindAddress = $BindAddress; sourceCommit = $newInfo.sourceCommit;
  installedAt = (Get-Date).ToString('s') }
Grant-UpdaterInstallState
Write-Log "store server ready: http://127.0.0.1:$Port/api/health = UP"
exit 0
