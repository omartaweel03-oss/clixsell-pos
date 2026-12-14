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
  -Action Prepare         runs BEFORE setup copies any file (Inno PrepareToInstall): stops the updater, refuses while
                          another update/recovery holds the update lock, repairs an interrupted automatic update
                          with the installed updater, and on a store server closes the update gate (open cash
                          shifts, a write in progress or a sale in the last minute -> setup is refused and NOTHING
                          changes) before it stops the server gracefully. Review M-01/M-02/M-03.
  -Action Uninstall       stops and unregisters OUR service, removes the "current" link and the filled-in
                          service files. NEVER touches C:\ProgramData\ClixSell (database, keys, backups, settings).
  A failure after the store server was stopped is recovered (review H-05): before the new version started, the
  previous version is made current again and started; after a new version that changed the database schema
  started and failed, the server stays stopped and HELD (never an older version on a newer database).
  Never: deletes or overwrites a database, key, backup or existing settings file; adds firewall rules; uses
  LocalSystem; enables demo mode; writes a password to disk except the one-time hand-off file it deletes first.
  Exit code 0 = done; anything else = see the log in C:\ProgramData\ClixSell\logs\setup-*.log.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][ValidateSet('Prepare', 'InstallServer', 'InstallCashier', 'StartUpdater', 'Uninstall')][string]$Action,
  [Parameter(Mandatory = $true)][string]$AppDir,
  [string]$VersionDir,
  [ValidateSet('127.0.0.1', '0.0.0.0')][string]$BindAddress = '127.0.0.1',
  [string]$PasswordFile,
  [string]$ServerHost,
  [int]$ServerPort = 8080,
  [string]$UpdateConfigFile,
  [string]$UpdateTrustFile,
  [ValidateSet('server', 'cashier')][string]$InstallMode = 'server',   # -Action Prepare
  [string]$ResultFile                                                   # -Action Prepare: the reason shown by setup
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
function Fail([string]$Text) { Write-Log "FAILED: $Text"; Invoke-FailureRecovery; exit 2 }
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
  try { Invoke-FailureRecovery } catch { }
  exit 3
}

# ── Failure recovery (review H-05) ──────────────────────────────────────────────────────────────
# Filled in as the installation goes on; Fail and the trap call Invoke-FailureRecovery once.
$script:Recovery = $null
$script:InRecovery = $false
function Invoke-FailureRecovery {
  if (-not $script:Recovery -or $script:InRecovery) { return }
  $script:InRecovery = $true
  $r = $script:Recovery
  try {
    if ($r.Phase -eq 'new-started' -and $r.SchemaChanged) {
      # a newer schema may already be in the database: never the previous program on it; stopped + held
      Stop-Service -Name $ServiceId -ErrorAction SilentlyContinue
      Set-ServerHold "setup of $($r.NewDir) (schema V$($r.NewSchema)) did not become healthy; the database may already be migrated. Pre-install backup: $($r.Backup)"
      Write-Log "recovery: the store server is left STOPPED and HELD (no automatic downgrade); see $LogDir"
    } elseif ($r.Phase -eq 'before-start' -and $r.PreviousDir) {
      $now = $(try { Get-CurrentTarget } catch { 'unknown' })
      $prevTarget = Format-PathKey (Join-Path $AppDir "versions\$($r.PreviousDir)")
      if ($now -ne $prevTarget -and (Test-Path -LiteralPath (Join-Path $AppDir "versions\$($r.PreviousDir)"))) {
        Set-CurrentLink $r.PreviousDir
        Write-Log "recovery: current -> $($r.PreviousDir) again (the previous installation)"
      }
      if ($r.Mode -eq 'server' -and (Get-OurService)) {
        Start-Service -Name $ServiceId -ErrorAction SilentlyContinue
        Write-Log "recovery: previous store server started; healthy: $(Wait-Health $Port 180)"
      }
    }
    if (Get-UpdaterService) { Start-Service -Name $UpdaterId -ErrorAction SilentlyContinue; Write-Log 'recovery: updater service started again' }
  } catch {
    Write-Log "recovery step failed: $($_.Exception.Message)"
  }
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
  try { Set-CurrentLink $Dir } catch { Fail $_.Exception.Message }
  Write-Log "current -> $(Join-Path $AppDir "versions\$Dir")"
}
# The new link is made first (current.new), then the old one removed and the new one renamed: the moment without a
# "current" link is as short as Windows allows (H-01; the updater puts a missing link back at its start). Throws.
function Set-CurrentLink([string]$Dir) {
  $c = Join-Path $AppDir 'current'
  $n = Join-Path $AppDir 'current.new'
  $target = Join-Path $AppDir "versions\$Dir"
  if (-not (Test-Path -LiteralPath $target)) { throw "version folder missing: $target" }
  $had = $false
  if (Test-Path -LiteralPath $c) {
    $item = Get-Item -LiteralPath $c -Force
    if ($item.LinkType -ne 'Junction') { throw "$c exists but is not a junction: not touched" }
    $had = $true
  }
  if (Test-Path -LiteralPath $n) {
    if ((Get-Item -LiteralPath $n -Force).LinkType -ne 'Junction') { throw "$n exists but is not a junction: not touched" }
    & cmd.exe /d /c rmdir "$n" | Out-Null
  }
  & cmd.exe /d /c mklink /J "$n" "$target" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "could not create $n" }
  if ($had) { & cmd.exe /d /c rmdir "$c" | Out-Null }
  & cmd.exe /d /c ren "$n" current | Out-Null
  if ((Get-CurrentTarget) -ne (Format-PathKey $target)) { throw "could not point $c to $target" }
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
# H-02: the store server (this release on) refuses to start while install-state.json carries "serverHold".
# The file is rewritten in place: it keeps its permissions (the updater may change only this file).
function Write-StateObject($Obj) {
  $file = Join-Path $DataDir 'config\install-state.json'
  $text = ($Obj | ConvertTo-Json -Depth 6)
  $fs = New-Object IO.FileStream($file, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::Read)
  try { $b = (New-Object Text.UTF8Encoding $false).GetBytes($text); $fs.Write($b, 0, $b.Length); $fs.Flush($true) } finally { $fs.Dispose() }
}
function Set-ServerHold([string]$Reason) {
  $st = Read-State
  if (-not $st) { return }
  $hold = [ordered]@{ reason = $Reason; versionDir = $VersionDir; since = (Get-Date).ToUniversalTime().ToString('o'); by = 'setup';
    resolveWith = 'clixsell-updater status / resolve, or setup of a fixed release (see docs/AUTO_UPDATE.md)' }
  $st | Add-Member -NotePropertyName serverHold -NotePropertyValue ([pscustomobject]$hold) -Force
  Write-StateObject $st
}
function Clear-ServerHold {
  $st = Read-State
  if ($st -and $st.PSObject.Properties['serverHold']) {
    Write-Log "server hold removed by setup (an administrator is installing $VersionDir): $($st.serverHold.reason)"
    $st.PSObject.Properties.Remove('serverHold')
    Write-StateObject $st
  }
}
$JournalFile = Join-Path $DataDir 'updates\journal.json'
$FinalPhases = 'DONE', 'ABORTED', 'ROLLED_BACK', 'FAILED_NEEDS_ATTENTION', 'RESOLVED'
function Read-Journal { if (Test-Path -LiteralPath $JournalFile) { Get-Content -LiteralPath $JournalFile -Raw | ConvertFrom-Json } else { $null } }
# a FAILED_NEEDS_ATTENTION update that this (newer, verified) setup replaced: recorded as resolved
function Resolve-FailedJournal {
  $j = Read-Journal
  if ($j -and "$($j.phase)" -eq 'FAILED_NEEDS_ATTENTION') {
    $j.phase = 'RESOLVED'; $j.message = "resolved by setup of ${VersionDir}: $($j.message)"; $j.at = (Get-Date).ToUniversalTime().ToString('o')
    [IO.File]::WriteAllText($JournalFile, ($j | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
    Write-Log "the failed automatic update $($j.toDir) is recorded as resolved by this setup"
  }
}

# M-02: version folders are immutable (setup copies a file only when it is missing). The folder must match its own
# SHA256SUMS: a damaged folder is reported, never half replaced while a program runs from it.
$InstalledReleaseFiles = '^((app|server|runtime|service|updater)/.+|VERSION|release\.json|SHA256SUMS|THIRD-PARTY-NOTICES\.txt)$'
function Test-VersionFolder([string]$Dir, [bool]$ServerMode) {
  $root = Join-Path $AppDir "versions\$Dir"
  $sums = Join-Path $root 'SHA256SUMS'
  if (-not (Test-Path -LiteralPath $sums)) { Fail "versions\$Dir has no SHA256SUMS" }
  $bad = New-Object Collections.Generic.List[string]
  foreach ($line in [IO.File]::ReadAllLines($sums)) {
    if ($line -notmatch '^([0-9a-f]{64})  (.+)$') { continue }
    $rel = $Matches[2]; $want = $Matches[1]
    # exactly what ClixSell.iss [Files] puts in versions\<dir>; release-only files (config templates, build notes) are not installed
    if ($rel -notmatch $InstalledReleaseFiles) { continue }
    $f = Join-Path $root ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $f)) {
      if (-not $ServerMode -and $rel.StartsWith('server/')) { continue }   # cashier computers get no server program
      $bad.Add("missing $rel"); continue
    }
    if ((Get-Sha256 $f) -ne $want) { $bad.Add("changed $rel") }
  }
  if ($bad.Count -gt 0) { Fail "the program folder versions\$Dir is damaged ($(($bad | Select-Object -First 5) -join ', ')). Uninstall ClixSell (store data is kept) and run setup again." }
  Write-Log "versions\$Dir verified against its SHA256SUMS"
}

# M-04: SQLite's own integrity check of a database COPY, with the store server program being installed
# (read-only "db-check"; no server, no Spring). Fails setup when the copy is not sound.
function Test-DatabaseCopy([string]$Copy) {
  $rel = Join-Path $AppDir "versions\$VersionDir"
  $tmp = Join-Path $DataDir 'updates\tmp'
  New-Item -ItemType Directory -Path $tmp -Force | Out-Null
  $out = @(& (Join-Path $rel 'runtime\bin\java.exe') "-Djava.io.tmpdir=$tmp" "-Dorg.sqlite.tmpdir=$tmp" -jar (Join-Path $rel 'server\clixsell-backend.jar') db-check --database $Copy 2>&1 | ForEach-Object { "$_" })
  $last = if ($out.Count) { $out[-1] } else { '' }
  if ($LASTEXITCODE -ne 0 -or -not $last.StartsWith('OK ')) { Fail "the pre-install backup failed the SQLite integrity check: $last" }
  Write-Log "pre-install backup checked by SQLite: $last"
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
  $updCfg = [ordered]@{}
  foreach ($p in $cfg.PSObject.Properties) { $updCfg[$p.Name] = $p.Value }
  $updCfg['testTrustFile'] = $trustCopy
  [IO.File]::WriteAllText((Join-Path $DataDir 'config\updater.json'), ($updCfg | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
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
  $xml = New-ClixSellUpdaterXml $AppDir $DataDir $VersionDir             # throws if any safety rule fails (runs from versions\<VersionDir>)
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
  # its own service definition ONLY (it repoints it to a newly installed version; no right to create files there)
  Invoke-Icacls (Join-Path $svcDir "$UpdaterId.xml") @('/grant', "${who}:M")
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

# ── Update lock, interrupted automatic update, update gate (review M-01 / M-03) ─────────────────
$UpdLockFile = Join-Path $DataDir 'updates\updater.lock'
# The updater holds updates\updater.lock while it works; setup holds it (no sharing) while it installs, so an updater
# started by anyone in the meantime refuses instead of changing the same files.
function Lock-Updates {
  if (-not (Test-Path -LiteralPath (Join-Path $DataDir 'updates'))) { return $null }
  try { return [IO.File]::Open($UpdLockFile, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
  catch { return 'busy' }
}
# The installed updater repairs an update that a power failure or a stop interrupted (as it would at its own start).
function Repair-InterruptedUpdate {
  $j = Read-Journal
  if (-not $j -or $FinalPhases -contains "$($j.phase)") { return $null }
  $st = Read-State
  $cands = @()
  if ($st -and $st.PSObject.Properties['versionDir']) { $cands += "$($st.versionDir)" }
  $cands += "$($j.fromDir)"
  $rel = $null
  foreach ($c in $cands) {
    $d = Join-Path $AppDir "versions\$c"
    if ((Test-Path -LiteralPath (Join-Path $d 'updater\clixsell-updater.jar')) -and (Test-Path -LiteralPath (Join-Path $d 'runtime\bin\java.exe'))) { $rel = $d; break }
  }
  if (-not $rel) { return "an automatic update was interrupted ($($j.phase)) and no installed updater can repair it" }
  Write-Log "an automatic update was interrupted ($($j.phase) $($j.fromDir) -> $($j.toDir)): repairing it with the installed updater first"
  $out = @(& (Join-Path $rel 'runtime\bin\java.exe') -jar (Join-Path $rel 'updater\clixsell-updater.jar') recover --app-dir $AppDir --data-dir $DataDir 2>&1 | ForEach-Object { "$_" })
  Write-Log "updater recover (exit $LASTEXITCODE): $($out -join ' | ')"
  $j = Read-Journal
  if ($j -and $FinalPhases -notcontains "$($j.phase)") { return "the interrupted automatic update could not be repaired (journal $($j.phase)); see $LogDir" }
  return $null
}
# POST /api/system/update-gate on this computer with the server's own token (administrators can read it).
function Invoke-UpdateGate([string]$Body) {
  $tokenFile = Join-Path $DataDir 'data\update-gate.token'
  if (-not (Test-Path -LiteralPath $tokenFile)) { return @{ Status = 404; Body = '' } }
  $token = (Get-Content -LiteralPath $tokenFile -Raw).Trim()
  $req = [Net.HttpWebRequest]::Create("http://127.0.0.1:$Port/api/system/update-gate")
  $req.Method = 'POST'; $req.ContentType = 'application/json'; $req.Timeout = 15000; $req.Proxy = $null
  $req.Headers.Add('X-ClixSell-Update-Token', $token)
  $bytes = [Text.Encoding]::UTF8.GetBytes($Body); $req.ContentLength = $bytes.Length
  $resp = $null
  try {
    $rs = $req.GetRequestStream(); $rs.Write($bytes, 0, $bytes.Length); $rs.Close()
    $resp = $req.GetResponse()
  } catch [Net.WebException] {
    $resp = $_.Exception.Response
    if (-not $resp) { return @{ Status = 0; Body = '' } }
  }
  try { $code = [int]$resp.StatusCode; $txt = (New-Object IO.StreamReader($resp.GetResponseStream())).ReadToEnd() } finally { $resp.Close() }
  @{ Status = $code; Body = $txt }
}
# M-01: a running store server is stopped only through the update gate, exactly like an automatic update:
# no open cash shift, no write in progress, no sale in the last minute; new writes are refused from then on.
# Returns $null (gate closed or nothing to protect) or the reason setup must stop.
function Close-GateForSetup {
  if ((Get-Health $Port) -ne 'UP') { Write-Log 'store server not answering: nothing to protect'; return $null }
  $g = Invoke-UpdateGate '{"action":"close","leaseSeconds":1800,"quietSeconds":60}'
  if ($g.Status -eq 200) { Write-Log 'update gate CLOSED for setup (new writes refused until the server restarts)'; return $null }
  if ($g.Status -eq 409) {
    $why = @()
    if ($g.Body -match 'OPEN_SHIFTS') { $why += 'close all open cash shifts first' }
    if ($g.Body -match 'WRITE_IN_PROGRESS|RECENT_ACTIVITY') { $why += 'the store is selling right now: wait one minute after the last sale' }
    return "ClixSell is in use: $($why -join '; '). Nothing was changed; run setup again afterwards."
  }
  if ($g.Status -eq 404) { Write-Log 'WARNING: this server version has no update gate; stopping it without that protection'; return $null }
  return "the store server's update gate did not answer (HTTP $($g.Status)); nothing was changed"
}
function Write-Result([string]$Text) { if ($ResultFile) { [IO.File]::WriteAllText($ResultFile, $Text, (New-Object Text.UTF8Encoding $false)) } }

# ── Prepare (before setup copies any file) ──────────────────────────────────────────────────────
if ($Action -eq 'Prepare') {
  Write-Log "prepare ($InstallMode): updater, interrupted updates, update gate"
  $refuse = $null
  Stop-Updater
  $lk = Lock-Updates
  if ($lk -eq 'busy') { $refuse = 'another ClixSell update or recovery is running on this computer; try again in a few minutes' }
  elseif ($lk) { $lk.Dispose() }
  if (-not $refuse) { $refuse = Repair-InterruptedUpdate }
  if (-not $refuse -and $InstallMode -eq 'server') {
    $svc = Get-OurService
    Assert-ServiceIsOurs $svc
    if ($svc -and $svc.State -ne 'Stopped') {
      $refuse = Close-GateForSetup
      if (-not $refuse) {
        Stop-Service -Name $ServiceId
        Write-Log 'store server stopped (graceful) before setup copies files'
      }
    }
  }
  if ($refuse) {
    Write-Log "REFUSED: $refuse"
    Write-Result $refuse
    if (Get-UpdaterService) { Start-Service -Name $UpdaterId -ErrorAction SilentlyContinue }
    exit 10
  }
  Write-Result ''
  exit 0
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
  foreach ($l in 'current', 'current.new') {
    $c = Join-Path $AppDir $l
    if (Test-Path -LiteralPath $c) {
      if ((Get-Item -LiteralPath $c -Force).LinkType -ne 'Junction') { Fail "$c exists but is not a junction: not touched" }
      & cmd.exe /d /c rmdir "$c" | Out-Null; Write-Log "removed the $l link (link only)"
    }
  }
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
$pending = Repair-InterruptedUpdate                                       # normally done already by -Action Prepare
if ($pending) { Fail $pending }
$state = Read-State
# H-05: from here on a failure restores what -Action Prepare stopped (previous version current, server, updater)
$script:Recovery = @{ Mode = $(if ($Action -eq 'InstallServer') { 'server' } else { 'cashier' }); Phase = 'before-start';
  PreviousDir = $(if ($state -and $state.PSObject.Properties['versionDir']) { "$($state.versionDir)" } else { '' }) }
$UpdLock = Lock-Updates                                                   # M-03: no updater run while setup works
if ($UpdLock -eq 'busy') { Fail 'another ClixSell update or recovery holds the update lock; try again in a few minutes' }
Write-Log "$Action $($newInfo.version)+$($newInfo.build) commit $($newInfo.sourceCommit) schema $($newInfo.schemaLatest); previous: $(if ($state) { $state.versionDir } else { 'none' })"

# never go back to an older release or schema (a migrated database must not meet older programs)
if ($state -and $state.PSObject.Properties['build'] -and [int]$state.build -gt [int]$newInfo.build) { Fail "installed build $($state.build) is newer than $($newInfo.build): no downgrade" }
if ($state -and $state.PSObject.Properties['schema'] -and [int]$state.schema -gt (Get-SchemaNumber $newInfo)) { Fail "installed schema V$($state.schema) is newer than $($newInfo.schemaLatest): no downgrade" }

# ── Cashier ─────────────────────────────────────────────────────────────────────────────────────
if ($Action -eq 'InstallCashier') {
  if (Get-OurService) { Fail "this computer runs the $ServiceId service (store server): use Store server mode, or uninstall first" }
  Test-VersionFolder $VersionDir $false
  $script:Recovery = @{ Mode = 'cashier'; Phase = 'before-start'; PreviousDir = $(if ($state -and $state.PSObject.Properties['versionDir']) { "$($state.versionDir)" } else { '' }) }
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
  $script:Recovery = $null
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
$script:Recovery = @{ Mode = 'server'; Phase = 'before-start'; PreviousDir = $(if ($svc) { $previousDir } else { '' }); NewDir = $VersionDir;
  NewSchema = (Get-SchemaNumber $newInfo); SchemaChanged = ($state -and $state.PSObject.Properties['schema'] -and [int]$state.schema -ne (Get-SchemaNumber $newInfo)); Backup = '' }

if ($svc) {
  # upgrade / repair: normally already stopped by -Action Prepare through the update gate (M-01)
  if ($svc.State -ne 'Stopped') {
    $why = Close-GateForSetup
    if ($why) { $script:Recovery = $null; if (Get-UpdaterService) { Start-Service -Name $UpdaterId -ErrorAction SilentlyContinue }; Fail $why }
    Stop-Service -Name $ServiceId; Write-Log 'service stopped (graceful)'
  }
} elseif (-not (Test-PortFree $Port)) {
  Fail "port $Port is already used by another program on this computer"
}
Test-VersionFolder $VersionDir $true
if (Test-Path -LiteralPath $db) {
  # any existing database (upgrade, repair, or reinstall after an uninstall) is copied BEFORE a possibly newer
  # server starts and migrates it; it must have been closed cleanly, and the copy is checked byte for byte AND by
  # SQLite itself (M-04)
  foreach ($sfx in '-journal', '-wal') {
    $f = "$db$sfx"
    if ((Test-Path -LiteralPath $f) -and (Get-Item -LiteralPath $f).Length -gt 0) { Fail "the store database was not closed cleanly ($(Split-Path -Leaf $f) is not empty): start the installed version once so it repairs the database, then run setup again" }
  }
  $copy = Join-Path $DataDir ('backups\pre-install-{0}-{1}.db' -f $VersionDir, (Get-Date -Format 'yyyyMMdd-HHmmss'))
  Copy-Item -LiteralPath $db -Destination $copy
  if ((Get-Sha256 $copy) -ne (Get-Sha256 $db)) { Fail 'the pre-install backup copy does not match the database' }
  Test-DatabaseCopy $copy
  $script:Recovery.Backup = $copy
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
# The store server starts WITH Windows, not "Automatic (Delayed Start)": after a restart the app opened right after
# logon found no server for about two minutes (real Windows test 2026-12-14). Also corrects installations made by
# earlier builds (Windows keeps a registered service's start settings when setup runs again).
& sc.exe config $ServiceId start= auto | Out-Null
$svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceId"
$svcProps = Get-ItemProperty -LiteralPath $svcKey -ErrorAction SilentlyContinue
if ($svcProps -and $svcProps.PSObject.Properties['DelayedAutostart'] -and [int]$svcProps.DelayedAutostart -ne 0) {
  Set-ItemProperty -LiteralPath $svcKey -Name DelayedAutostart -Value 0 -Type DWord
}
$svcProps = Get-ItemProperty -LiteralPath $svcKey -ErrorAction SilentlyContinue
$delayedNow = if ($svcProps -and $svcProps.PSObject.Properties['DelayedAutostart']) { [int]$svcProps.DelayedAutostart } else { 0 }
if ([int]$svcProps.Start -ne 2 -or $delayedNow -ne 0) { Fail "the store server could not be set to start with Windows (Start $($svcProps.Start), DelayedAutostart $delayedNow)" }
Write-Log 'service start: Automatic with Windows (no delayed start)'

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

Clear-ServerHold                                                          # an administrator is installing: the hold ends here
$script:Recovery.Phase = 'new-started'
Start-Service -Name $ServiceId
if (-not (Wait-Health $Port 180)) {
  Write-Log "the new version did not answer /api/health within 180 s"
  if ($svc -and $previousDir -and $oldInfo -and (Get-SchemaNumber $oldInfo) -eq (Get-SchemaNumber $newInfo) -and $previousDir -ne $VersionDir) {
    $script:Recovery.SchemaChanged = $false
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
Resolve-FailedJournal
$script:Recovery = $null
Write-Log "store server ready: http://127.0.0.1:$Port/api/health = UP"
exit 0
