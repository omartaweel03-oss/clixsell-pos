<#
.SYNOPSIS
  ClixSell POS - end-to-end test of the automatic updater on a DISPOSABLE Windows machine (GitHub Actions runner).
.DESCRIPTION
  Installs ClixSell_Setup.exe silently (TEST update configuration), then drives REAL updates through the installed
  ClixSellUpdater service (NT SERVICE\ClixSellUpdater) from a local test feed (http://127.0.0.1 only):
    -Mode Server : open shift -> deferred; manual setup refused while a shift is open (M-01); failed setup restores
                   the running installation (H-05); same-version setup with an interrupted update repaired first,
                   no file replaced, folder + database backup verified (M-02/M-03/M-04); gate refuses writes;
                   success A->B with data, keys and backups checked, updater service repointed to B (H-01);
                   broken release -> automatic rollback; power-failure recovery (journal); missing "current" link
                   repaired by the updater (H-01); schema-raising broken release -> stopped, HELD (server refuses
                   to start), needs attention (no downgrade), older setup refused, then resolved by an
                   administrator with "resolve --action restore-backup" (H-02); uninstall keeps data.
    -Mode Cashier: production configuration -> updater DISABLED (no request); test configuration -> waits for a
                   compatible store server (fake server reports its build) -> then installs (updater repointed);
                   missing "current" link repaired (H-01); uninstall.
  Every update package is signed with a THROW-AWAY TEST key created here and deleted at the end. Release B/C/... are
  derived from the real release A (release.json changed, SHA256SUMS regenerated): only TEST installations accept them.
  NEVER run this on a real store computer: it installs services and writes C:\Program Files and C:\ProgramData.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][ValidateSet('Server', 'Cashier')][string]$Mode,
  [Parameter(Mandatory = $true)][string]$Installer,
  [Parameter(Mandatory = $true)][string]$ReleaseZip,
  [Parameter(Mandatory = $true)][string]$WorkDir,
  [int]$FeedPort = 18765,
  [int]$FakeServerPort = 18080
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
if (-not $env:GITHUB_ACTIONS -and -not $env:CLIXSELL_E2E_DISPOSABLE_MACHINE) {
  throw 'refusing to run: this test installs services and is only for disposable machines (GitHub Actions runners)'
}

$AppDir = Join-Path $env:ProgramFiles 'ClixSell'
$DataDir = Join-Path $env:ProgramData 'ClixSell'
$UpdLog = Join-Path $DataDir 'updates\updater.log'
$Api = 'http://127.0.0.1:8080/api'
$script:Results = New-Object Collections.Generic.List[string]
$script:Failures = 0
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$Feed = Join-Path $WorkDir 'feed'
New-Item -ItemType Directory -Path $Feed -Force | Out-Null
$KeyDir = Join-Path $WorkDir 'throwaway-test-key'
New-Item -ItemType Directory -Path $KeyDir -Force | Out-Null
$Report = Join-Path $WorkDir "E2E-$Mode.txt"

function Note([string]$t) { $noteLine = "$(Get-Date -Format 'HH:mm:ss') $t"; Write-Host $noteLine; $script:Results.Add($noteLine) }
function Pass([string]$t) { Note "PASS  $t" }
function Check([bool]$ok, [string]$t) { if ($ok) { Pass $t } else { Note "FAIL  $t"; $script:Failures++ } }
function Must([bool]$ok, [string]$t) { if ($ok) { Pass $t } else { Note "FAIL  $t (cannot continue)"; $script:Failures++; throw "E2E stopped: $t" } }
# reads with FileShare.ReadWrite: the running store server keeps the database open
function Sha([string]$f) {
  $st = New-Object IO.FileStream($f, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try { $h = [Security.Cryptography.SHA256]::Create(); try { ([BitConverter]::ToString($h.ComputeHash($st)) -replace '-', '').ToLowerInvariant() } finally { $h.Dispose() } } finally { $st.Dispose() }
}
function Write-Utf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }

# ── release variants (TEST only) ────────────────────────────────────────────────────────────────
$Base = Join-Path $WorkDir 'A'
Expand-Archive -LiteralPath $ReleaseZip -DestinationPath $Base
$InfoA = Get-Content -Raw (Join-Path $Base 'release.json') | ConvertFrom-Json
$SchemaA = [int]("$($InfoA.schemaLatest)" -replace '[^0-9]', '')
$DirA = "$($InfoA.version)-$("$($InfoA.sourceCommit)".Substring(0, 7))"
$Java = Join-Path $Base 'runtime\bin\java.exe'
$Jar = Join-Path $Base 'updater\clixsell-updater.jar'
Note "release A: $DirA build $($InfoA.build) schema V$SchemaA"

function New-Variant([string]$Name, [string]$Version, [int]$Build, [string]$Commit, [int]$Schema, [switch]$BrokenServer) {
  $dir = Join-Path $WorkDir $Name
  Copy-Item -LiteralPath $Base -Destination $dir -Recurse
  $info = Get-Content -Raw (Join-Path $dir 'release.json') | ConvertFrom-Json
  $info.version = $Version; $info.build = $Build; $info.sourceCommit = $Commit; $info.schemaLatest = "V$Schema"
  $info.channel = 'test'
  Write-Utf8 (Join-Path $dir 'release.json') ($info | ConvertTo-Json -Depth 10)
  if ($BrokenServer) { Write-Utf8 (Join-Path $dir 'server\clixsell-backend.jar') 'E2E TEST: deliberately broken server (not a jar)' }
  $root = (Resolve-Path -LiteralPath $dir).Path.TrimEnd('\') + '\'
  $lines = Get-ChildItem -LiteralPath $dir -Recurse -File -Force | Sort-Object FullName | ForEach-Object {
    $rel = $_.FullName.Substring($root.Length).Replace('\', '/')
    if ($rel -ne 'SHA256SUMS') { "$(Sha $_.FullName)  $rel" }
  }
  Write-Utf8 (Join-Path $dir 'SHA256SUMS') (($lines -join "`n") + "`n")
  $verDir = "$Version-$($Commit.Substring(0, 7))"
  $zip = Join-Path $WorkDir "ClixSell-$verDir.zip"
  Compress-Archive -Path (Join-Path $dir '*') -DestinationPath $zip -CompressionLevel Fastest
  Remove-Item -Recurse -Force -LiteralPath $dir
  [pscustomobject]@{ Name = $Name; Zip = $zip; VerDir = $verDir; Build = $Build; Schema = $Schema; Extract = $null }
}

$TestKey = Join-Path $KeyDir 'test.key'
$TestTrust = Join-Path $KeyDir 'test-trust.json'
& $Java -jar $Jar keygen --environment test --private $TestKey --trust $TestTrust | Out-Host
Must ($LASTEXITCODE -eq 0) 'throw-away TEST key created (never a production key)'

function Publish($Variant, [int]$Sequence, [int]$MinServerBuild = 1) {
  Get-ChildItem -LiteralPath $Feed -File | Remove-Item -Force
  Copy-Item -LiteralPath $Variant.Zip -Destination $Feed
  $leaf = Split-Path -Leaf $Variant.Zip
  $rj = Join-Path $WorkDir "release-$($Variant.Name).json"
  Remove-Item -LiteralPath $rj -ErrorAction SilentlyContinue
  $tmp = Join-Path $WorkDir "rj-$($Variant.Name)"
  Expand-Archive -LiteralPath $Variant.Zip -DestinationPath $tmp -Force
  Copy-Item (Join-Path $tmp 'release.json') $rj
  Remove-Item -Recurse -Force -LiteralPath $tmp
  $man = Join-Path $Feed 'clixsell-manifest.json'
  & $Java -jar $Jar manifest --release-json $rj --package $Variant.Zip --url "http://127.0.0.1:$FeedPort/$leaf" --environment test --channel test --sequence $Sequence --min-server-build $MinServerBuild --valid-days 2 --out $man | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "manifest for $($Variant.VerDir) failed" }
  & $Java -jar $Jar sign --key $TestKey --trust $TestTrust --manifest $man | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "signing $($Variant.VerDir) failed" }
  Note "published $($Variant.VerDir) (build $($Variant.Build), schema V$($Variant.Schema), sequence $Sequence, min server build $MinServerBuild) on the local TEST feed"
}

# ── installed state helpers ─────────────────────────────────────────────────────────────────────
function Get-CurrentDir { (Get-Item -LiteralPath (Join-Path $AppDir 'current')).Target | ForEach-Object { Split-Path -Leaf $_ } | Select-Object -First 1 }
function Get-InstallState { Get-Content -Raw (Join-Path $DataDir 'config\install-state.json') | ConvertFrom-Json }
function Get-Reg([string]$n) { (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\ClixSell' -Name $n -ErrorAction SilentlyContinue).$n }
function Get-Health { try { (Invoke-RestMethod -Uri "$Api/health" -TimeoutSec 5).status } catch { $null } }
function Wait-Health([int]$Seconds = 240) {
  for ($i = 0; $i -lt $Seconds; $i += 3) { if ((Get-Health) -eq 'UP') { return $true }; Start-Sleep -Seconds 3 }
  $false
}
function Get-LogLines { if (Test-Path -LiteralPath $UpdLog) { @(Get-Content -LiteralPath $UpdLog -Encoding UTF8) } else { @() } }
function Wait-UpdaterRunning([int]$Seconds = 240) {
  for ($i = 0; $i -lt $Seconds; $i += 3) { if ((Get-Service ClixSellUpdater).Status -eq 'Running') { return $true }; Start-Sleep -Seconds 3 }
  $false
}

# One check by the INSTALLED service: restart it (start-up repair, then the first check after initialDelaySeconds)
# and return the outcome line it logs. INSTALLED: the service restarts itself (exit 75, recovery restart).
function Invoke-ServiceCheck([int]$TimeoutSeconds = 900) {
  $before = @(Get-LogLines).Count
  Restart-Service -Name ClixSellUpdater
  $end = (Get-Date).AddSeconds($TimeoutSeconds)
  while ((Get-Date) -lt $end) {
    Start-Sleep -Seconds 3
    $new = @(Get-LogLines | Select-Object -Skip $before)
    $startIdx = -1
    for ($i = 0; $i -lt $new.Count; $i++) { if ($new[$i] -match 'start-up repair: ') { $startIdx = $i } }
    if ($startIdx -lt 0) { continue }
    for ($i = $startIdx + 1; $i -lt $new.Count; $i++) {
      if ($new[$i] -match '^\S+ (next check in|restarting the updater service|automatic updates are DISABLED)') {
        $outcome = $null
        for ($j = $i - 1; $j -gt $startIdx; $j--) {
          if ($new[$j] -match '^\S+ (NO_UPDATE|REJECTED|DEFERRED|INSTALLED|ROLLED_BACK|ABORTED|FAILED_NEEDS_ATTENTION|BUSY|ERROR|REPAIRED|RESOLVED): (.*)$') { $outcome = $new[$j]; break }
        }
        if ($new[$i] -match 'DISABLED') { $outcome = $new[$i] }
        $new | ForEach-Object { Write-Host "    updater: $_" }
        if ($new[$i] -match 'restarting the updater service') {
          # exit 75 -> Windows service recovery starts it again after 1 min with the NEW updater
          $mark = @(Get-LogLines).Count
          $back = $false
          for ($k = 0; $k -lt 300 -and -not $back; $k += 5) {
            Start-Sleep -Seconds 5
            $back = @(Get-LogLines | Select-Object -Skip $mark | Where-Object { $_ -match 'ClixSell updater service started' }).Count -gt 0
          }
          Check ($back -and (Wait-UpdaterRunning 60)) 'updater service restarted itself after installing (exit 75 -> service recovery restart)'
          Start-Sleep -Seconds 15   # let its first check (initialDelaySeconds 5) finish before the next step
        }
        return "$outcome"
      }
    }
  }
  Get-LogLines | Select-Object -Skip $before | ForEach-Object { Write-Host "    updater: $_" }
  throw "the updater service logged no check result within $TimeoutSeconds s"
}

function Install-Setup([string[]]$SetupArgs, [string]$Name) {
  $log = Join-Path $WorkDir "setup-$Name.log"
  $script:SetupStartedAt = Get-Date
  $p = Start-Process -FilePath $Installer -ArgumentList (@('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"") + $SetupArgs) -PassThru
  Wait-Setup $p "setup ($Name)" $log
}

# Waits for an unattended setup/uninstall with a time limit: a setup that waits for a click on a test runner
# must fail the test with its log, not hang the job.
function Wait-Setup($Proc, [string]$What, [string]$Log, [int]$Minutes = 15) {
  if (-not $Proc.WaitForExit($Minutes * 60 * 1000)) {
    Get-Process -Name 'ClixSell_Setup*', 'unins*' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    if ($Log -and (Test-Path -LiteralPath $Log)) { Write-Host "== $Log"; Get-Content -LiteralPath $Log -Tail 60 | Out-Host }
    throw "$What did not finish within $Minutes minutes (stopped)"
  }
  Note "$What exit code $($Proc.ExitCode)"
  $Proc.ExitCode
}

function Show-Diagnostics {
  Write-Host '----- diagnostics -----'
  Get-Service ClixSell* -ErrorAction SilentlyContinue | Format-Table Name, Status, StartType | Out-Host
  Get-CimInstance Win32_Service -Filter "Name like 'ClixSell%'" | Format-Table Name, State, StartName, PathName -AutoSize | Out-Host
  foreach ($f in @($UpdLog) + @(Get-ChildItem (Join-Path $DataDir 'logs') -Filter 'setup-*.log' -ErrorAction SilentlyContinue | ForEach-Object FullName) +
      @(Get-ChildItem (Join-Path $DataDir 'updates\logs') -File -ErrorAction SilentlyContinue | ForEach-Object FullName)) {
    if ($f -and (Test-Path -LiteralPath $f)) { Write-Host "== $f"; Get-Content -LiteralPath $f -Tail 80 | Out-Host }
  }
  foreach ($f in @(Get-ChildItem $WorkDir -Filter 'setup-*.log' -ErrorAction SilentlyContinue | ForEach-Object FullName)) {
    Write-Host "== $f"; Get-Content -LiteralPath $f -Tail 40 | Out-Host
  }
  $j = Join-Path $DataDir 'updates\journal.json'
  if (Test-Path $j) { Write-Host "== journal"; Get-Content $j | Out-Host }
}

# Starts the (stopped) updater service and returns its "start-up repair: <OUTCOME>" line.
function Start-UpdaterAndRepair([int]$Seconds = 300) {
  $before = @(Get-LogLines).Count
  Start-Service ClixSellUpdater
  for ($i = 0; $i -lt $Seconds; $i += 3) {
    Start-Sleep -Seconds 3
    $l = @(Get-LogLines | Select-Object -Skip $before | Where-Object { $_ -match 'start-up repair: ' })
    if ($l.Count) { Get-LogLines | Select-Object -Skip $before | ForEach-Object { Write-Host "    updater: $_" }; return $l[0] }
  }
  throw 'the updater logged no start-up repair'
}
function Get-UpdaterXml { Get-Content -Raw -LiteralPath (Join-Path $AppDir 'service\ClixSellUpdater.xml') }
function Test-UpdaterRunsFrom([string]$VerDir) {
  $x = Get-UpdaterXml
  ($x -match [regex]::Escape("\versions\$VerDir\runtime\bin\java.exe")) -and ($x -match [regex]::Escape("\versions\$VerDir\updater\clixsell-updater.jar")) -and ($x -notmatch '\\current\\')
}
function Get-JournalPhase { $j = Join-Path $DataDir 'updates\journal.json'; if (Test-Path -LiteralPath $j) { "$((Get-Content -Raw $j | ConvertFrom-Json).phase)" } else { '' } }
function Remove-CurrentLink { & cmd.exe /d /c rmdir (Join-Path $AppDir 'current') | Out-Null }
# All helper logs the LAST setup run wrote (Prepare, Install*, StartUpdater...): setup-latest.log is only a copy of
# the last one, so a message of the Install step is not in it once StartUpdater has run.
function Get-SetupHelperLog {
  $dir = Join-Path $DataDir 'logs'
  if (-not (Test-Path -LiteralPath $dir)) { return '' }
  $since = if ($script:SetupStartedAt) { $script:SetupStartedAt.AddSeconds(-2) } else { [datetime]::MinValue }
  $files = @(Get-ChildItem -LiteralPath $dir -Filter 'setup-*.log' -File | Where-Object { $_.Name -ne 'setup-latest.log' -and $_.LastWriteTime -ge $since } | Sort-Object LastWriteTime)
  ($files | ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName }) -join "`n"
}
function Clear-Feed { Get-ChildItem -LiteralPath $Feed -File | Remove-Item -Force; Note 'local TEST feed emptied (the updater service cannot install anything in the background)' }

function Write-UpdaterConfig([string]$Path, [string]$Environment = 'test') {
  Write-Utf8 $Path (@{ environment = $Environment; channel = 'test'; feedUrl = "http://127.0.0.1:$FeedPort/"; checkIntervalHours = 6; initialDelaySeconds = 5; deferredRetryMinutes = 30 } | ConvertTo-Json)
}

# the store server starts WITH Windows (no "Automatic (Delayed Start)"; real Windows test 2026-12-14)
function Get-ServerStartSetting {
  $p = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\ClixSellServer' -ErrorAction SilentlyContinue
  if (-not $p) { return 'missing' }
  $delayed = if ($p.PSObject.Properties['DelayedAutostart']) { [int]$p.DelayedAutostart } else { 0 }
  "Start=$([int]$p.Start) DelayedAutostart=$delayed"
}

# ── least privilege, checked on the installed system ────────────────────────────────────────────
function Test-LeastPrivilege([bool]$ServerMode) {
  $u = Get-CimInstance Win32_Service -Filter "Name='ClixSellUpdater'"
  Must ($null -ne $u) 'ClixSellUpdater service installed'
  Check ($u.StartName -eq 'NT SERVICE\ClixSellUpdater') "updater runs as NT SERVICE\ClixSellUpdater (is '$($u.StartName)'), never LocalSystem"
  Check ($u.StartMode -eq 'Auto') "updater starts with Windows (StartMode $($u.StartMode))"
  $keys = (& icacls.exe (Join-Path $DataDir 'keys')) -join "`n"
  Check ($keys -notmatch 'ClixSellUpdater') 'updater has NO access to the keys folder'
  $cfg = (& icacls.exe (Join-Path $DataDir 'config')) -join "`n"
  Check ($cfg -notmatch 'ClixSellUpdater:\(OI\)\(CI\)\(M\)|ClixSellUpdater:\(OI\)\(CI\)\(F\)') 'updater cannot change the settings folder (read only)'
  $upd = (& icacls.exe (Join-Path $DataDir 'updates')) -join "`n"
  Check ($upd -notmatch 'ClixSellServer') 'the store server has no access to the updater folder'
  $svcAcl = (& icacls.exe (Join-Path $AppDir 'service')) -join "`n"
  Check ($svcAcl -notmatch 'ClixSellUpdater') 'updater cannot create files in the service folder (it may change only its own definition file)'
  $own = (& icacls.exe (Join-Path $AppDir 'service\ClixSellUpdater.xml')) -join "`n"
  Check ($own -match 'ClixSellUpdater:\(M\)') 'updater may modify its own service definition (to run a newly installed updater)'
  Check (-not (Test-Path -LiteralPath (Join-Path $AppDir 'current.new'))) 'no leftover current.new link'
  $acl = Get-Acl -Path 'HKLM:\SOFTWARE\ClixSell'
  $regRules = @($acl.Access | Where-Object { "$($_.IdentityReference)" -eq 'NT SERVICE\ClixSellUpdater' })
  Check ($regRules.Count -ge 1 -and -not ($regRules | Where-Object { "$($_.RegistryRights)" -match 'FullControl|Delete|ChangePermissions|TakeOwnership' })) "updater may only set values of HKLM\Software\ClixSell ($(($regRules | ForEach-Object { $_.RegistryRights }) -join ', '))"
  if ($ServerMode) {
    $sd = (& sc.exe sdshow ClixSellServer) -join ''
    $sid = (New-Object Security.Principal.NTAccount('NT SERVICE\ClixSellUpdater')).Translate([Security.Principal.SecurityIdentifier]).Value
    # Windows stores the rights in its own order (e.g. LCRPWPLORC): compare the set of two-letter rights
    $aces = @([regex]::Matches($sd, "\(A;;([A-Z]+);;;$([regex]::Escape($sid))\)") | ForEach-Object { $_.Groups[1].Value })
    $rights = @($aces | ForEach-Object { [regex]::Matches($_, '..') | ForEach-Object { $_.Value } } | Sort-Object -Unique)
    Check ($aces.Count -eq 1 -and (($rights -join ',') -eq 'LC,LO,RC,RP,WP')) "updater may only start/stop/query ClixSellServer (no change/delete of the service) ($($aces -join ' '))"
    $s = Get-CimInstance Win32_Service -Filter "Name='ClixSellServer'"
    Check ($s.StartName -eq 'NT SERVICE\ClixSellServer') "store server still runs as NT SERVICE\ClixSellServer"
  }
}

$feedProc = $null
$fakeProc = $null
try {
  # setup runs its helper with Windows PowerShell 5.1: the scripts must parse there, not only in PowerShell 7
  $repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
  $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  foreach ($f in @('tools\windows_installer\ClixSellSetupHelper.ps1', 'tools\windows_service\ClixSellService.Common.ps1')) {
    $full = Join-Path $repo $f
    $cmd = "`$e = `$null; [void][Management.Automation.Language.Parser]::ParseFile('$full', [ref]`$null, [ref]`$e); `$e | ForEach-Object { 'line ' + `$_.Extent.StartLineNumber + ': ' + `$_.Message }"
    $errs = @(& $ps51 -NoProfile -NonInteractive -Command $cmd)
    Must ($errs.Count -eq 0) "$f parses in Windows PowerShell 5.1$(if ($errs.Count) { ': ' + ($errs -join ' | ') })"
  }

  $feedProc = Start-Process -FilePath python -ArgumentList @('-m', 'http.server', "$FeedPort", '--bind', '127.0.0.1', '--directory', $Feed) -PassThru -WindowStyle Hidden
  Start-Sleep -Seconds 2
  $cfgFile = Join-Path $WorkDir 'updater-test.json'
  Write-UpdaterConfig $cfgFile

  if ($Mode -eq 'Server') {
    # ════════════════════════════ STORE SERVER ════════════════════════════
    $pw = Join-Path $WorkDir 'admin-password.txt'
    $sysPassword = 'E2e-Sys-Admin-' + (Get-Random -Minimum 100000 -Maximum 999999)
    Write-Utf8 $pw $sysPassword
    $code = Install-Setup @('/MODE=server', "/ADMINPASSWORDFILE=`"$pw`"", "/UPDATECONFIG=`"$cfgFile`"", "/UPDATETRUST=`"$TestTrust`"") 'A-server'
    Remove-Item -LiteralPath $pw -ErrorAction SilentlyContinue
    Must ($code -eq 0) 'store server installed silently from ClixSell_Setup.exe (release A, TEST update configuration)'
    Must (Wait-Health) 'store server healthy after setup'
    Check ((Get-CurrentDir) -eq $DirA) "current -> $DirA"
    Check ((Get-Service ClixSellUpdater).Status -eq 'Running') 'updater service running after setup'
    Check (Test-UpdaterRunsFrom $DirA) "updater service runs from versions\$DirA (not through current) (H-01)"
    Check ((Get-ServerStartSetting) -eq 'Start=2 DelayedAutostart=0') "store server starts with Windows at once, not delayed ($(Get-ServerStartSetting))"
    Test-LeastPrivilege $true
    $status = (& (Join-Path $AppDir 'current\runtime\bin\java.exe') -jar (Join-Path $AppDir 'current\updater\clixsell-updater.jar') status --app-dir $AppDir --data-dir $DataDir) -join "`n"
    Write-Host $status
    Check ($status -match 'environment test' -and $status -match 'trusted keys 1') 'updater reports a TEST installation with exactly one TEST key'
    $compat = Invoke-RestMethod "$Api/system/compatibility"
    Check ($compat.product -eq 'ClixSell POS' -and [int]$compat.build -eq [int]$InfoA.build) "compatibility endpoint reports build $($compat.build) (release A)"

    # data to preserve
    $sys = (Invoke-RestMethod -Method Post "$Api/auth/login" -ContentType 'application/json' -Body (@{ username = 'sysadmin'; password = $sysPassword } | ConvertTo-Json)).token
    $H = @{ Authorization = "Bearer $sys" }
    $store = Invoke-RestMethod -Method Post "$Api/admin/stores" -Headers $H -ContentType 'application/json' -Body '{"name":"E2E Store","address":"Test street"}'
    Invoke-RestMethod -Method Post "$Api/admin/stores/$($store.storeId)/admins" -Headers $H -ContentType 'application/json' -Body '{"username":"e2e.admin","fullName":"E2E Admin","password":"E2e-Store-Admin-1"}' | Out-Null
    $login = { (Invoke-RestMethod -Method Post "$Api/auth/login" -ContentType 'application/json' -Body '{"username":"e2e.admin","password":"E2e-Store-Admin-1"}').token }
    $AH = @{ Authorization = "Bearer $(& $login)" }
    $prod = Invoke-RestMethod -Method Post "$Api/products" -Headers $AH -ContentType 'application/json' -Body '{"name":"E2E Water","barcode":"4006381333931","category":"beverages","sellingPrice":2.5,"quantity":40,"minStock":1,"supplierName":"E2E Supplier"}'
    $drawer = Invoke-RestMethod -Method Post "$Api/drawers" -Headers $AH -ContentType 'application/json' -Body '{"name":"E2E Till"}'
    $shift = Invoke-RestMethod -Method Post "$Api/shifts" -Headers $AH -ContentType 'application/json' -Body "{`"drawerId`":$($drawer.drawerId),`"openingCash`":100}"
    # one sale and its receipt link: the receipt-link key in keys\ is created on first use and must survive updates
    $sale = Invoke-RestMethod -Method Post "$Api/sales" -Headers $AH -ContentType 'application/json' -Body "{`"items`":[{`"productId`":$($prod.productId),`"quantity`":1}],`"paymentMethod`":`"CASH`"}"
    $link = Invoke-RestMethod "$Api/sales/$($sale.saleId)/receipt-link" -Headers $AH
    Check ("$($link.path)" -like '/r/*') "receipt link created for sale $($sale.saleId) (invoice $($sale.invoiceNumber))"
    Pass "test data created: store $($store.storeId), product $($prod.productId), shift $($shift.shiftId) OPEN"
    $keyHashes = @{}; Get-ChildItem (Join-Path $DataDir 'keys') -File | ForEach-Object { $keyHashes[$_.Name] = Sha $_.FullName }
    Check (@($keyHashes.Keys).Count -ge 1) "encryption keys present ($($keyHashes.Keys -join ', '))"

    # first check: feed empty -> nothing installed
    $r = Invoke-ServiceCheck
    Check ($r -notmatch 'INSTALLED') "empty feed: nothing installed ($r)"

    # 1. open cash shift -> deferred, nothing changed, gate open again
    $B = New-Variant 'B' '1.0.1' ([int]$InfoA.build + 1) ('b1' + ('0' * 38)) $SchemaA
    Publish $B 1
    $r = Invoke-ServiceCheck
    Check ($r -match 'DEFERRED' -and $r -match 'OPEN_SHIFTS') "open cash shift: update DEFERRED ($r)"
    Check ((Get-CurrentDir) -eq $DirA -and (Get-Health) -eq 'UP') 'deferred: still on A, server running (sales not interrupted)'
    $w = Invoke-WebRequest -Method Post "$Api/products" -Headers $AH -ContentType 'application/json' -Body '{"name":"E2E Juice","barcode":"4006381333948","category":"beverages","sellingPrice":3,"quantity":5,"minStock":1,"supplierName":"E2E Supplier"}' -SkipHttpErrorCheck
    Check ($w.StatusCode -eq 201) "a refused update leaves the write gate open (new product: HTTP $($w.StatusCode))"
    # M-01: a MANUAL setup respects the open shift exactly like an automatic update (refused before any file changes)
    $dbHash = Sha (Join-Path $DataDir 'data\clixsell.db')
    $code = Install-Setup @('/MODE=server') 'A-same-version-open-shift'
    Check ($code -ne 0) "manual setup with an OPEN cash shift is refused (exit $code) (M-01)"
    Check ((Get-SetupHelperLog) -match 'close all open cash shifts') 'setup log names the reason: close the open cash shifts'
    Check ((Get-Health) -eq 'UP' -and (Get-CurrentDir) -eq $DirA) 'store server kept running on A (sales not interrupted)'
    Check ((Get-Service ClixSellUpdater).Status -eq 'Running') 'updater service running again after the refused setup'
    Check ((Sha (Join-Path $DataDir 'data\clixsell.db')) -eq $dbHash) 'database untouched by the refused setup'
    Invoke-RestMethod -Method Post "$Api/shifts/$($shift.shiftId)/close" -Headers $AH -ContentType 'application/json' -Body '{"countedCash":100,"note":"E2E test: one cash sale before the count"}' | Out-Null
    Pass 'cash shift closed'

    # 2. recent activity -> deferred (default quiet period 600 s)
    $r = Invoke-ServiceCheck
    Check ($r -match 'DEFERRED' -and $r -match 'RECENT_ACTIVITY') "writes during the quiet period: update DEFERRED ($r)"

    # 3. the update gate as installed (token file + loopback): blocks writes, then opens
    $token = (Get-Content -Raw (Join-Path $DataDir 'data\update-gate.token')).Trim()
    $g = Invoke-WebRequest -Method Post "$Api/system/update-gate" -Headers @{ 'X-ClixSell-Update-Token' = 'wrong' } -ContentType 'application/json' -Body '{"action":"open"}' -SkipHttpErrorCheck
    Check ($g.StatusCode -eq 403) "update gate refuses a wrong token (HTTP $($g.StatusCode))"

    # shorten the quiet period for the rest of the test (TEST machine only: service environment, admin)
    Set-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\ClixSellServer' -Name Environment -Type MultiString -Value @('CLIXSELL_UPDATE_QUIETPERIODSECONDS=15')
    Restart-Service ClixSellServer
    Must (Wait-Health) 'server restarted with a 15 s quiet period (test only)'
    $token = (Get-Content -Raw (Join-Path $DataDir 'data\update-gate.token')).Trim()
    Start-Sleep -Seconds 20
    $g = Invoke-WebRequest -Method Post "$Api/system/update-gate" -Headers @{ 'X-ClixSell-Update-Token' = $token } -ContentType 'application/json' -Body '{"action":"close","leaseSeconds":60}' -SkipHttpErrorCheck
    Check ($g.StatusCode -eq 200) "update gate closes when idle (HTTP $($g.StatusCode) $($g.Content))"
    $w = Invoke-WebRequest -Method Post "$Api/products" -Headers $AH -ContentType 'application/json' -Body '{"name":"E2E Blocked","barcode":"4006381333955","category":"beverages","sellingPrice":1,"quantity":1,"minStock":1,"supplierName":"E2E Supplier"}' -SkipHttpErrorCheck
    Check ($w.StatusCode -eq 503 -and $w.Content -match 'UPDATE_IN_PROGRESS') "closed gate refuses a new write with 503 UPDATE_IN_PROGRESS (HTTP $($w.StatusCode))"
    $list = Invoke-RestMethod "$Api/products" -Headers $AH
    $items = if ($list -and $list.PSObject.Properties['content']) { @($list.content) } else { @($list) }
    Check (-not ($items | Where-Object { $_ -and $_.PSObject.Properties['name'] -and $_.name -eq 'E2E Blocked' })) 'nothing was saved while the gate was closed; reads still work'
    $g = Invoke-WebRequest -Method Post "$Api/system/update-gate" -Headers @{ 'X-ClixSell-Update-Token' = $token } -ContentType 'application/json' -Body '{"action":"open"}' -SkipHttpErrorCheck
    Check ($g.StatusCode -eq 200) 'update gate opens again'
    # the setup runs below restart the updater service (first check 5 s later): with B still on the feed it would
    # install B in the background and step 4 would find nothing to do. B is published again before step 4.
    Clear-Feed
    Start-Sleep -Seconds 20

    # H-05: setup fails AFTER it stopped the server (a machine-wide variable the helper refuses) -> previous installation running again
    [Environment]::SetEnvironmentVariable('CLIXSELL_DB_PATH', 'C:\e2e-not-used.db', 'Machine')
    try { $code = Install-Setup @('/MODE=server') 'A-fails-after-stop' } finally { [Environment]::SetEnvironmentVariable('CLIXSELL_DB_PATH', $null, 'Machine') }
    Check ($code -eq 8) "setup reports the failed configuration (exit $code)"
    Check ((Get-SetupHelperLog) -match 'recovery: previous store server started') 'setup recovered the previous installation itself (H-05)'
    Check ((Wait-Health 240) -and (Get-CurrentDir) -eq $DirA) 'store server running again on A after the failed setup (not left stopped)'
    Check ((Get-Service ClixSellUpdater).Status -eq 'Running') 'updater service running again after the failed setup'
    $AH = @{ Authorization = "Bearer $(& $login)" }
    $w = Invoke-WebRequest -Method Post "$Api/products" -Headers $AH -ContentType 'application/json' -Body '{"name":"E2E After Failed Setup","barcode":"4006381333962","category":"beverages","sellingPrice":1,"quantity":1,"minStock":1,"supplierName":"E2E Supplier"}' -SkipHttpErrorCheck
    Check ($w.StatusCode -eq 201) "sales/writes work after the failed setup (HTTP $($w.StatusCode))"
    Start-Sleep -Seconds 20

    # M-03 + M-02 + M-04: same-version setup while an automatic update is recorded as interrupted
    Stop-Service ClixSellUpdater
    $journal = [ordered]@{ phase = 'STOPPING'; fromDir = $DirA; toDir = '1.0.8-d8d8d8d'; fromBuild = [int]$InfoA.build; toBuild = [int]$InfoA.build + 8
      fromSchema = $SchemaA; toSchema = $SchemaA; sequence = 8; backup = $null; message = 'E2E: interrupted before setup'; at = (Get-Date).ToUniversalTime().ToString('o') }
    Write-Utf8 (Join-Path $DataDir 'updates\journal.json') ($journal | ConvertTo-Json)
    $serverJar = Join-Path $AppDir "versions\$DirA\server\clixsell-backend.jar"
    $serverJarHash = Sha $serverJar; $serverJarTime = (Get-Item -LiteralPath $serverJar).LastWriteTimeUtc
    # an installation made by an earlier build: "Automatic (Delayed Start)"; the repair setup must correct it
    & sc.exe config ClixSellServer start= delayed-auto | Out-Null
    Check ((Get-ServerStartSetting) -eq 'Start=2 DelayedAutostart=1') "simulated earlier installation: store server on delayed start ($(Get-ServerStartSetting))"
    $code = Install-Setup @('/MODE=server') 'A-same-version-repair'
    Check ($code -eq 0) "same-version setup (repair) succeeds (exit $code)"
    Check ((Get-ServerStartSetting) -eq 'Start=2 DelayedAutostart=0') "setup removed the delayed start of the earlier installation ($(Get-ServerStartSetting))"
    Check ((Get-JournalPhase) -eq 'ABORTED') "the interrupted automatic update was repaired by setup first (journal $(Get-JournalPhase)) (M-03)"
    $hl = Get-SetupHelperLog
    Check ((Sha $serverJar) -eq $serverJarHash -and (Get-Item -LiteralPath $serverJar).LastWriteTimeUtc -eq $serverJarTime) 'no program file of the installed version was replaced (M-02)'
    Check ($hl -match 'verified against its SHA256SUMS') 'version folder verified against SHA256SUMS'
    Check ($hl -match 'pre-install backup checked by SQLite: OK integrity ok') 'pre-install database backup passed SQLite integrity_check (M-04)'
    Check ((Wait-Health) -and (Get-CurrentDir) -eq $DirA) 'store server healthy on A after the repair setup'
    $AH = @{ Authorization = "Bearer $(& $login)" }
    Check ((Invoke-RestMethod "$Api/products/$($prod.productId)" -Headers $AH).name -eq 'E2E Water') 'data intact after the repair setup'
    Start-Sleep -Seconds 20

    # 4. success A -> B  (backups\update-<from>-to-<to>-<time>\clixsell.db + BACKUP.json)
    # stop the updater service BEFORE B is on the feed: its own first check after the last setup could otherwise
    # install B in the background before Invoke-ServiceCheck restarts it (a race, not an updater fault)
    Stop-Service ClixSellUpdater
    Check ((Get-CurrentDir) -eq $DirA) 'still on A before step 4 (nothing was installed in the background)'
    Publish $B 1
    $dbBefore = Sha (Join-Path $DataDir 'data\clixsell.db')
    $r = Invoke-ServiceCheck
    Must ($r -match 'INSTALLED') "update A -> B INSTALLED ($r)"
    Must (Wait-Health) 'store server healthy on B'
    Check ((Get-CurrentDir) -eq $B.VerDir) "current -> $($B.VerDir)"
    $st = Get-InstallState
    Check ($st.versionDir -eq $B.VerDir -and [int]$st.build -eq $B.Build) "install-state.json: $($st.versionDir) build $($st.build)"
    Check ((Get-Reg 'VersionDir') -eq $B.VerDir -and [int](Get-Reg 'Build') -eq $B.Build) "registry (setup's downgrade guard): VersionDir $(Get-Reg 'VersionDir'), Build $(Get-Reg 'Build')"
    Check ([int](Invoke-RestMethod "$Api/system/compatibility").build -eq $B.Build) 'compatibility endpoint reports build B'
    Check (Test-Path -LiteralPath (Join-Path $AppDir "versions\$DirA\server\clixsell-backend.jar")) 'previous version folder kept unchanged'
    Check (Test-UpdaterRunsFrom $B.VerDir) "updater service definition repointed to versions\$($B.VerDir) (the new updater runs after the restart)"
    Check ((Get-Content -Raw $UpdLog) -match 'backup copy|verified backup') 'verified database backup logged'
    $bkJson = @(Get-ChildItem (Join-Path $DataDir 'backups') -Recurse -Filter 'BACKUP.json' | Where-Object { $_.Directory.Name -like "update-*-to-$($B.VerDir)-*" })
    Check ($bkJson.Count -ge 1 -and ((Get-Content -Raw $bkJson[0].FullName | ConvertFrom-Json).integrityCheck -match '^integrity ok')) "update backup checked by SQLite integrity_check (M-04)"
    $AH = @{ Authorization = "Bearer $(& $login)" }
    $p = Invoke-RestMethod "$Api/products/$($prod.productId)" -Headers $AH
    Check ($p.name -eq 'E2E Water') 'product created before the update is still there (database preserved)'
    $sh = Invoke-RestMethod "$Api/shifts/$($shift.shiftId)" -Headers $AH
    Check ("$($sh.shift.status)" -eq 'CLOSED') "cash shift history preserved (status $($sh.shift.status))"
    $same = $true; foreach ($k in $keyHashes.Keys) { if ((Sha (Join-Path $DataDir "keys\$k")) -ne $keyHashes[$k]) { $same = $false } }
    Check $same 'encryption keys unchanged'
    $bk = @(Get-ChildItem (Join-Path $DataDir 'backups') -Recurse -File | Where-Object { $_.Directory.Name -like "update-*-to-$($B.VerDir)-*" -and $_.Name -eq 'clixsell.db' })
    $hdr = if ($bk.Count) { [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($bk[0].FullName), 0, 15) } else { '' }
    Check ($bk.Count -ge 1 -and $hdr -eq 'SQLite format 3') "verified database backup made before switching ($(if ($bk.Count) { $bk[0].Name }))"
    Check ($bk.Count -ge 1 -and (Sha $bk[0].FullName) -eq $dbBefore) 'backup is byte-identical to the database before the update'
    Check (Test-Path -LiteralPath (Join-Path $DataDir 'config\clixsell-client.json')) 'settings file preserved'
    Test-LeastPrivilege $true
    $r = Invoke-ServiceCheck
    Check ($r -match 'NO_UPDATE') "next check: up to date ($r)"

    # 5. broken release, same schema -> automatic rollback
    $C = New-Variant 'C' '1.0.2' ([int]$InfoA.build + 2) ('c2' + ('0' * 38)) $SchemaA -BrokenServer
    Publish $C 2
    Start-Sleep -Seconds 20   # quiet period (15 s on this test machine) after the logins above
    $r = Invoke-ServiceCheck 1200
    Check ($r -match 'ROLLED_BACK') "broken release C: ROLLED_BACK ($r)"
    Must (Wait-Health) 'store server healthy again on B after the rollback'
    Check ((Get-CurrentDir) -eq $B.VerDir) "current -> $($B.VerDir) again"
    Check ((Get-InstallState).versionDir -eq $B.VerDir -and [int](Get-Reg 'Build') -eq $B.Build) 'install-state and registry still say B'
    $p = Invoke-RestMethod "$Api/products/$($prod.productId)" -Headers @{ Authorization = "Bearer $(& $login)" }
    Check ($p.name -eq 'E2E Water') 'data intact after the rollback'
    $r = Invoke-ServiceCheck
    Check ($r -match 'REJECTED' -and $r -match 'already failed') "a failed release is never retried ($r)"

    # 6. power failure while stopping the server -> repaired at the updater's next start
    Stop-Service ClixSellUpdater
    Stop-Service ClixSellServer
    $journal = [ordered]@{ phase = 'STOPPING'; fromDir = $B.VerDir; toDir = '1.0.9-d9d9d9d'; fromBuild = $B.Build; toBuild = $B.Build + 7
      fromSchema = $SchemaA; toSchema = $SchemaA; sequence = 9; backup = $null; message = 'E2E: simulated power failure'; at = (Get-Date).ToUniversalTime().ToString('o') }
    Write-Utf8 (Join-Path $DataDir 'updates\journal.json') ($journal | ConvertTo-Json)
    $before = @(Get-LogLines).Count
    Start-Service ClixSellUpdater
    $ok = $false
    for ($i = 0; $i -lt 300 -and -not $ok; $i += 3) { Start-Sleep -Seconds 3; $ok = @(Get-LogLines | Select-Object -Skip $before | Where-Object { $_ -match 'start-up repair: ' }).Count -gt 0 }
    Get-LogLines | Select-Object -Skip $before | ForEach-Object { Write-Host "    updater: $_" }
    Check (@(Get-LogLines | Select-Object -Skip $before | Where-Object { $_ -match 'start-up repair: ABORTED' }).Count -eq 1) 'interrupted update repaired at start-up (ABORTED, previous version restarted)'
    Check ((Wait-Health 120) -and (Get-CurrentDir) -eq $B.VerDir) 'store server running on B after the repair'

    # H-01: the "current" link is gone (power cut between removing and renaming it): the updater, which runs from
    # its own version folder, still starts and puts it back, then starts the store server
    Stop-Service ClixSellUpdater
    Stop-Service ClixSellServer
    Remove-CurrentLink
    Check (-not (Test-Path -LiteralPath (Join-Path $AppDir 'current'))) 'current link removed (simulated power cut)'
    $rep = Start-UpdaterAndRepair
    Check ($rep -match 'start-up repair: REPAIRED') "updater started without the current link and repaired it ($rep) (H-01)"
    Check ((Wait-Health 180) -and (Get-CurrentDir) -eq $B.VerDir) 'current -> B again and the store server running'

    # 7. broken release that raises the schema -> no automatic downgrade: stopped, needs attention, installer refuses older
    $E = New-Variant 'E' '1.0.3' ([int]$InfoA.build + 3) ('e3' + ('0' * 38)) ($SchemaA + 1) -BrokenServer
    Publish $E 3
    Start-Sleep -Seconds 20
    $r = Invoke-ServiceCheck 1200
    Check ($r -match 'FAILED_NEEDS_ATTENTION') "broken schema-raising release: FAILED_NEEDS_ATTENTION ($r)"
    Check ((Get-Service ClixSellServer).Status -eq 'Stopped') 'store server left STOPPED (a possibly migrated database never meets the older version)'
    Check ([int](Get-Reg 'Schema') -eq $SchemaA + 1) "registry Schema raised to V$($SchemaA + 1) before the switch (setup now refuses older releases)"
    $bk = @(Get-ChildItem (Join-Path $DataDir 'backups') -Recurse -File | Where-Object { $_.Directory.Name -like "update-*-to-$($E.VerDir)-*" -and $_.Name -eq 'clixsell.db' })
    Check ($bk.Count -ge 1) "database backup for manual restore exists ($(if ($bk.Count) { $bk[0].Name }))"
    $r = Invoke-ServiceCheck
    Check ($r -match 'FAILED_NEEDS_ATTENTION') "automatic updates stay off until a person acts ($r)"
    $code = Install-Setup @('/MODE=server') 'A-again-refused'
    Check ($code -ne 0) "setup of the older release A is refused after the schema was raised (exit $code)"

    # H-02: HELD - the store server refuses to start (Windows start, service recovery, a person) until resolved
    Check ($null -ne (Get-InstallState).PSObject.Properties['serverHold']) 'install-state.json records the server hold'
    # the dangerous case: the OLDER, working program (B) pointed at the possibly migrated database and started.
    # (E's own server is deliberately not a jar in this test, so B's real server is used to prove the refusal.)
    Remove-CurrentLink
    & cmd.exe /d /c mklink /J (Join-Path $AppDir 'current') (Join-Path $AppDir "versions\$($B.VerDir)") | Out-Null
    Start-Service ClixSellServer -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 40
    Check ((Get-Health) -ne 'UP') 'a held store server refuses to start (no older program on a possibly migrated database)'
    $held = @(Get-ChildItem (Join-Path $DataDir 'logs') -File -ErrorAction SilentlyContinue | Where-Object { (Get-Content -Raw -LiteralPath $_.FullName -ErrorAction SilentlyContinue) -match 'ON HOLD' })
    Check ($held.Count -ge 1) "the server log explains the hold ($(if ($held.Count) { $held[0].Name }))"
    Stop-Service ClixSellServer -ErrorAction SilentlyContinue
    Remove-CurrentLink
    & cmd.exe /d /c mklink /J (Join-Path $AppDir 'current') (Join-Path $AppDir "versions\$($E.VerDir)") | Out-Null
    $javaB = Join-Path $AppDir "versions\$($B.VerDir)\runtime\bin\java.exe"
    $updB = Join-Path $AppDir "versions\$($B.VerDir)\updater\clixsell-updater.jar"
    $status = (& $javaB -jar $updB status --app-dir $AppDir --data-dir $DataDir) -join "`n"
    Write-Host $status
    Check ($status -match 'SERVER HOLD' -and $status -match 'restore-backup') 'status explains the hold and the recovery procedure'
    Stop-Service ClixSellUpdater
    $out = (& $javaB -jar $updB resolve --action restore-backup --app-dir $AppDir --data-dir $DataDir 2>&1) -join "`n"
    Check ($LASTEXITCODE -eq 3 -and (Get-Health) -ne 'UP') "restore-backup without --confirm changes nothing ($out)"
    $out = (& $javaB -jar $updB resolve --action restore-backup --confirm RESTORE --app-dir $AppDir --data-dir $DataDir 2>&1) -join "`n"
    Write-Host $out
    Check ($LASTEXITCODE -eq 0 -and $out -match 'RESOLVED') 'administrator restored the pre-update backup (resolve restore-backup)'
    Check ((Wait-Health 240) -and (Get-CurrentDir) -eq $B.VerDir) 'store server running again on B with the pre-update database'
    Check ($null -eq (Get-InstallState).PSObject.Properties['serverHold'] -and (Get-JournalPhase) -eq 'RESOLVED') 'hold removed, journal RESOLVED'
    Check ([int](Get-Reg 'Schema') -eq $SchemaA -and (Get-Reg 'VersionDir') -eq $B.VerDir) "registry back on B / V$SchemaA"
    Check (@(Get-ChildItem (Join-Path $DataDir 'data') -Filter 'clixsell-before-restore-*.db').Count -ge 1) 'the database from before the restore is kept'
    $AH = @{ Authorization = "Bearer $(& $login)" }
    Check ((Invoke-RestMethod "$Api/products/$($prod.productId)" -Headers $AH).name -eq 'E2E Water') 'data intact after the restore'
    $r = Invoke-ServiceCheck
    Check ($r -match 'REJECTED' -and $r -match 'already failed') "the failed schema release is not installed again ($r)"
    $same = $true; foreach ($k in $keyHashes.Keys) { if ((Sha (Join-Path $DataDir "keys\$k")) -ne $keyHashes[$k]) { $same = $false } }
    Check $same 'encryption keys unchanged after all scenarios'
  } else {
    # ════════════════════════════ CASHIER ════════════════════════════
    $buildFile = Join-Path $WorkDir 'fake-server-build.txt'
    Write-Utf8 $buildFile "$($InfoA.build)"
    $py = Join-Path $WorkDir 'fake_store_server.py'
    Write-Utf8 $py @'
import http.server, json, sys
BUILD_FILE = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/api/system/compatibility":
            body = {"product": "ClixSell POS", "build": int(open(BUILD_FILE).read().strip()), "apiLevel": 1}
        elif self.path == "/api/health":
            body = {"status": "UP"}
        else:
            self.send_response(404); self.end_headers(); return
        data = json.dumps(body).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'@
    $fakeProc = Start-Process -FilePath python -ArgumentList @('-I', $py, "$FakeServerPort", $buildFile) -PassThru -WindowStyle Hidden
    Start-Sleep -Seconds 2

    # 1. production configuration (no production key exists) -> updater disabled, no request
    $code = Install-Setup @('/MODE=cashier', '/SERVERHOST=127.0.0.1', "/SERVERPORT=$FakeServerPort") 'A-cashier-production'
    Must ($code -eq 0) 'cashier installed silently (no update configuration = production)'
    Check ((Get-CurrentDir) -eq $DirA) "current -> $DirA"
    Check (-not (Test-Path -LiteralPath (Join-Path $AppDir "versions\$DirA\server"))) 'cashier computer has no store server program'
    Check ($null -eq (Get-Service ClixSellServer -ErrorAction SilentlyContinue)) 'cashier computer has no ClixSellServer service'
    Test-LeastPrivilege $false
    $prodCfg = Join-Path $DataDir 'config\updater.json'
    Write-Utf8 $prodCfg (@{ environment = 'production'; initialDelaySeconds = 5 } | ConvertTo-Json)   # admin; only the start-up delay is shortened
    $r = Invoke-ServiceCheck
    Check ($r -match 'automatic updates are DISABLED' -and $r -match 'no request made') "production without an approved key: DISABLED ($r)"
    Remove-Item -LiteralPath $prodCfg -Force

    # 2. TEST configuration: the store server is still older than the release needs -> wait
    $code = Install-Setup @('/MODE=cashier', "/UPDATECONFIG=`"$cfgFile`"", "/UPDATETRUST=`"$TestTrust`"") 'A-cashier-test'
    Must ($code -eq 0) 'cashier re-run with a TEST update configuration'
    $B = New-Variant 'B' '1.0.1' ([int]$InfoA.build + 1) ('b1' + ('0' * 38)) $SchemaA
    Publish $B 1 $B.Build
    $r = Invoke-ServiceCheck
    Check ($r -match 'REJECTED' -and $r -match 'must run build') "store server on build $($InfoA.build) < $($B.Build): cashier waits ($r)"
    Check ((Get-CurrentDir) -eq $DirA) 'cashier still on A'

    # 3. store server updated -> cashier installs
    Write-Utf8 $buildFile "$($B.Build)"
    $r = Invoke-ServiceCheck
    Check ($r -match 'INSTALLED') "store server on build $($B.Build): cashier INSTALLED ($r)"
    Check ((Get-CurrentDir) -eq $B.VerDir) "current -> $($B.VerDir) (used from the next app start)"
    Check ((Get-InstallState).versionDir -eq $B.VerDir -and (Get-Reg 'VersionDir') -eq $B.VerDir) 'install-state and registry say B'
    Check (Test-Path -LiteralPath (Join-Path $DataDir 'config\clixsell-client.json')) 'cashier settings preserved'
    Check (Test-UpdaterRunsFrom $B.VerDir) "updater service definition repointed to versions\$($B.VerDir)"
    $r = Invoke-ServiceCheck
    Check ($r -match 'NO_UPDATE') "next check: up to date ($r)"
    # H-01 on a cashier computer
    Stop-Service ClixSellUpdater
    Remove-CurrentLink
    $rep = Start-UpdaterAndRepair
    Check ($rep -match 'start-up repair: REPAIRED' -and (Get-CurrentDir) -eq $B.VerDir) "missing current link repaired by the updater ($rep) (H-01)"
  }

  # ── uninstall: programs and services go, store data stays ─────────────────────────────────────
  $dataBefore = @(Get-ChildItem $DataDir -Recurse -File -Include *.db, *.key, clixsell-client.json | ForEach-Object { "$($_.FullName)=$(Sha $_.FullName)" })
  $unins = Get-ChildItem $AppDir -Filter 'unins*.exe' | Select-Object -First 1
  $ulog = Join-Path $WorkDir 'setup-uninstall.log'
  $p = Start-Process -FilePath $unins.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$ulog`"" -PassThru
  $ucode = Wait-Setup $p 'uninstall' $ulog
  Start-Sleep -Seconds 5
  Check ($ucode -eq 0) "uninstall exit code $ucode"
  Check ($null -eq (Get-Service ClixSellUpdater -ErrorAction SilentlyContinue)) 'updater service removed'
  Check ($null -eq (Get-Service ClixSellServer -ErrorAction SilentlyContinue)) 'store server service removed'
  Check (-not (Test-Path -LiteralPath (Join-Path $AppDir 'versions'))) 'all version folders removed (including ones the updater added)'
  $dataAfter = @(Get-ChildItem $DataDir -Recurse -File -Include *.db, *.key, clixsell-client.json | ForEach-Object { "$($_.FullName)=$(Sha $_.FullName)" })
  Check ($dataBefore.Count -ge 1 -and (@(Compare-Object $dataBefore $dataAfter).Count -eq 0)) "store data kept byte-identical by uninstall ($($dataAfter.Count) files)"
} catch {
  Note "ERROR $($_.Exception.Message)"
  $script:Failures++
  Show-Diagnostics
} finally {
  foreach ($proc in $feedProc, $fakeProc) { if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } }
  Remove-Item -Recurse -Force -LiteralPath $KeyDir -ErrorAction SilentlyContinue        # the throw-away key never leaves the runner
  if (Test-Path -LiteralPath $KeyDir) { Note 'FAIL  throw-away key not deleted'; $script:Failures++ } else { Note 'throw-away TEST key deleted' }
  if ($script:Failures -gt 0) { Show-Diagnostics }
  $pass = @($script:Results | Where-Object { $_ -match ' PASS ' }).Count
  Note "SUMMARY $Mode`: $pass passed, $($script:Failures) failed"
  Write-Utf8 $Report (($script:Results -join "`r`n") + "`r`n")
  # logs for the uploaded artifact (one folder: the upload cannot mix drives); log files only, never data
  $logOut = Join-Path $WorkDir 'logs'
  New-Item -ItemType Directory -Force -Path $logOut | Out-Null
  foreach ($f in @($UpdLog) + @(Get-ChildItem (Join-Path $DataDir 'logs') -Filter 'setup-*.log' -ErrorAction SilentlyContinue | ForEach-Object FullName)) {
    if ($f -and (Test-Path -LiteralPath $f)) { Copy-Item -LiteralPath $f -Destination $logOut -Force -ErrorAction SilentlyContinue }
  }
}
if ($script:Failures -gt 0) { exit 1 }
exit 0
