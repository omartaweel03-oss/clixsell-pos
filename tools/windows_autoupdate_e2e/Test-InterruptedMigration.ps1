<#
.SYNOPSIS
  ClixSell POS - INTERRUPTED V10 -> V11 update and its recovery, on a DISPOSABLE Windows machine (GitHub Actions
  runner) with the REAL installed services, the REAL updater and a populated V10 test store.
.DESCRIPTION
  OLD = the delivered 7464511 installer (1.0.1 build 2, schema V10), installed like the owner's computer.
  NEW = the UNMODIFIED 3600731 release package (1.0.2 build 3, schema V11), SHA-256 checked BEFORE it is signed with
        an ephemeral TEST key by the owner toolkit. No ClixSell binary is changed for any scenario.

  The failure is an OUTSIDE condition created by tools\windows_autoupdate_e2e\interrupt\fault_helper.py (a process
  owned by this test) at the moment the updater's journal says the old server is stopped and the pre-update backup
  is written (deterministic: the helper polls the journal and records the phase and time it armed):
    BeforeSchema        exclusive database lock: the new server cannot read the database -> it stops before the V11
                        pre-flight, before the V11 backup, before any schema write (an exception, not a crash)
    InsideMigration     pending-write lock: pre-flight passes, the V11 backup is written, the first schema statement
                        inside the V11 transaction fails with SQLITE_BUSY and is rolled back (an exception)
    InsideMigrationKill same lock; when the V11 backup file is complete the test terminates the EXACT java.exe of the
                        new store server (found by its command line) while it waits at the first schema statement:
                        an ABRUPT PROCESS EXIT inside the migration before commit. Not a power-loss test.
    AfterCommit         the server port is held: the new server migrates to V11 and COMMITS, then cannot open its
                        port and exits, so the updater's health check fails after the commit
    Chain               no fault: 03d38cc (build 1) -> 7464511 (build 2) -> 3600731 (build 3) on the SAME store
  Recovery (documented: docs\AUTO_UPDATE.md section "held"): the updater must answer FAILED_NEEDS_ATTENTION and hold
  the server; recovery is an OPERATOR step (resolve), never claimed as automatic:
    RestoreBackup  resolve restore-backup: the OLD program and the verified V10 snapshot are put back TOGETHER
    RetryNew       resolve retry-new after the cause is gone: V11 once, no duplicate migration or product
  -InvalidBackupCase: before the real restore, the pre-update backup is corrupted on purpose; restore must refuse and
  change nothing; the original bytes are then put back.
  Every check line carries a stable ID [IM-nnn] for the results ledger. NEVER run this on a real store computer.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$OldInstaller,
  [Parameter(Mandatory = $true)][string]$OldReleaseZip,
  [Parameter(Mandatory = $true)][string]$NewReleaseZip,
  [Parameter(Mandatory = $true)][string]$WorkDir,
  [Parameter(Mandatory = $true)][ValidateSet('BeforeSchema', 'InsideMigration', 'InsideMigrationKill', 'AfterCommit', 'Chain')][string]$Scenario,
  [ValidateSet('RestoreBackup', 'RetryNew', 'None')][string]$Recovery = 'RestoreBackup',
  [switch]$InvalidBackupCase,
  [string]$MidReleaseZip,                                  # Chain only: the 7464511 release package
  [string]$ExpectedOldInstallerSha256 = '39b182cc8ef483c5fe56b6875a2cba7c8ed223abf82477f65afa5f8929ca4e70',
  [string]$ExpectedOldCommit = '7464511c338e8285088de754a8e121021296a1ad',
  [string]$ExpectedNewPackageSha256 = 'd41d6439d12c42781f937bc51a8f16d5f361cc20b40ef5020ed9bc9dfd273feb',
  [string]$ExpectedNewCommit = '36007315bb4285e0ec915fb2e76ea2da61f95525',
  [string]$ExpectedMidCommit = '7464511c338e8285088de754a8e121021296a1ad',
  [int]$FeedPort = 18765
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'refusing to run: this test installs services and is only for disposable GitHub Actions runners' }

$AppDir = Join-Path $env:ProgramFiles 'ClixSell'
$DataDir = Join-Path $env:ProgramData 'ClixSell'
$DbFile = Join-Path $DataDir 'data\clixsell.db'
$UpdLog = Join-Path $DataDir 'updates\updater.log'
$Journal = Join-Path $DataDir 'updates\journal.json'
$ServerLog = Join-Path $DataDir 'logs\server.log'
$Api = 'http://127.0.0.1:8080/api'
$Repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$Toolkit = Join-Path $Repo 'tools\graduation_update_demo'
$Helper = Join-Path $PSScriptRoot 'interrupt\fault_helper.py'
$Probe = Join-Path $PSScriptRoot 'interrupt\db_probe.py'
$Ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$Ev = Join-Path $WorkDir 'evidence'
New-Item -ItemType Directory -Path $Ev -Force | Out-Null
$DemoDir = Join-Path $WorkDir 'owner-demo'
$FeedLog = Join-Path $DemoDir 'feed.log'
$Report = Join-Path $WorkDir "E2E-InterruptedMigration-$Scenario-$Recovery.txt"
$script:Results = New-Object Collections.Generic.List[string]
$script:Failures = 0
$script:HelperProc = $null
$Python = (Get-Command python -ErrorAction Stop).Source

function Note([string]$t) { $l = "$(Get-Date -Format 'HH:mm:ss') $t"; Write-Host $l; $script:Results.Add($l) }
function C([string]$id, [bool]$ok, [string]$t) { if ($ok) { Note "PASS  [$id] $t" } else { Note "FAIL  [$id] $t"; $script:Failures++ } }
function M([string]$id, [bool]$ok, [string]$t) { if ($ok) { Note "PASS  [$id] $t" } else { Note "FAIL  [$id] $t (cannot continue)"; $script:Failures++; throw "test stopped: $id $t" } }
function Sha([string]$f) {
  $st = New-Object IO.FileStream($f, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try { $h = [Security.Cryptography.SHA256]::Create(); try { ([BitConverter]::ToString($h.ComputeHash($st)) -replace '-', '').ToLowerInvariant() } finally { $h.Dispose() } } finally { $st.Dispose() }
}
function Write-Utf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }
function Get-CurrentDir { (Get-Item -LiteralPath (Join-Path $AppDir 'current')).Target | ForEach-Object { Split-Path -Leaf $_ } | Select-Object -First 1 }
function Get-InstallState { Get-Content -Raw (Join-Path $DataDir 'config\install-state.json') | ConvertFrom-Json }
function Get-Health { try { (Invoke-RestMethod -Uri "$Api/health" -TimeoutSec 5).status } catch { $null } }
function Wait-Health([int]$Seconds = 300) { for ($i = 0; $i -lt $Seconds; $i += 3) { if ((Get-Health) -eq 'UP') { return $true }; Start-Sleep -Seconds 3 }; $false }
function Get-LogLines { if (Test-Path -LiteralPath $UpdLog) { @(Get-Content -LiteralPath $UpdLog -Encoding UTF8) } else { @() } }
function Get-ServerLogLines { if (Test-Path -LiteralPath $ServerLog) { @(Get-Content -LiteralPath $ServerLog -Encoding UTF8) } else { @() } }
function Get-JournalPhase { try { "$((Get-Content -Raw -LiteralPath $Journal | ConvertFrom-Json).phase)" } catch { '' } }
function Get-Journal { Get-Content -Raw -LiteralPath $Journal | ConvertFrom-Json }
$OutcomeRx = '^\S+ (NO_UPDATE|REJECTED|DEFERRED|INSTALLED|ROLLED_BACK|ABORTED|FAILED_NEEDS_ATTENTION|BUSY|ERROR|POSTPONED): (.*)$'
function Invoke-Toolkit([string]$Script, [string[]]$ToolArgs) {
  $ErrorActionPreference = 'Continue'
  $out = @(& $Ps51 -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $Toolkit $Script) @ToolArgs 2>&1 | ForEach-Object { "$_" })
  $code = $LASTEXITCODE
  $out | ForEach-Object { Write-Host "    toolkit> $_" }
  [pscustomobject]@{ Code = $code; Text = ($out -join "`n") }
}
function Post([string]$Path, $Headers, $Body) { Invoke-RestMethod -Method Post "$Api$Path" -Headers $Headers -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Depth 10) }
function Login([string]$u, [string]$p) { (Invoke-RestMethod -Method Post "$Api/auth/login" -ContentType 'application/json' -Body (@{ username = $u; password = $p } | ConvertTo-Json)).token }
function Hdr([string]$token) { @{ Authorization = "Bearer $token" } }
function Get-Ean13([string]$twelve) {
  $sum = 0
  for ($i = 0; $i -lt 12; $i++) { $d = [int][string]$twelve[$i]; if ($i % 2 -eq 0) { $sum += $d } else { $sum += 3 * $d } }
  $twelve + ((10 - ($sum % 10)) % 10)
}
function Compare-Subset($a, $b, [string]$Path, [Collections.Generic.List[string]]$Diffs) {
  if ($Diffs.Count -ge 25) { return }
  if ($null -eq $a) { if ($null -ne $b) { $Diffs.Add("${Path}: was null, now '$b'") }; return }
  if ($null -eq $b) { $Diffs.Add("${Path}: missing"); return }
  if ($a -is [Collections.IDictionary]) {
    if (-not ($b -is [Collections.IDictionary])) { $Diffs.Add("${Path}: type changed"); return }
    foreach ($k in $a.Keys) { if ($b.Contains($k)) { Compare-Subset $a[$k] $b[$k] "$Path.$k" $Diffs } else { $Diffs.Add("$Path.${k}: missing") } }
    return
  }
  if (($a -is [Collections.IList]) -and -not ($a -is [string])) {
    if (-not ($b -is [Collections.IList]) -or $a.Count -ne $b.Count) { $Diffs.Add("${Path}: list length changed"); return }
    for ($i = 0; $i -lt $a.Count; $i++) { Compare-Subset $a[$i] $b[$i] "$Path[$i]" $Diffs }
    return
  }
  if ("$a" -cne "$b") { $Diffs.Add("${Path}: '$a' -> '$b'") }
}
function Get-Json([string]$Path, $Headers) { (Invoke-WebRequest -Uri "$Api$Path" -Headers $Headers -TimeoutSec 30).Content | ConvertFrom-Json -AsHashtable -NoEnumerate }
$From = (Get-Date).AddDays(-7).ToString('yyyy-MM-dd'); $To = (Get-Date).AddDays(1).ToString('yyyy-MM-dd')
function Get-Snapshot {
  $snap = [ordered]@{}
  $snap['stores'] = Get-Json '/admin/stores' (Hdr (Login 'sysadmin' $script:SysPassword))
  foreach ($st in $script:Stores) {
    $h = Hdr (Login $st.Admin $script:Pw[$st.Admin])
    $k = "store$($st.Index)"
    foreach ($e in @(@('products', '/products'), @('suppliers', '/suppliers'), @('cashiers', '/store/cashiers'), @('suspended', '/sales/suspended'),
        @('inventory', '/reports/inventory'), @('summary', "/reports/summary?from=$From&to=$To"))) {
      try { $snap["$k.$($e[0])"] = Get-Json $e[1] $h } catch { $snap["$k.$($e[0])"] = "unavailable: $($_.Exception.Message)" }
    }
    foreach ($sid in $st.Sales) { $snap["$k.sale.$sid"] = Get-Json "/sales/$sid" $h }
  }
  $snap
}
function Compare-Snapshots([string]$id, $Before, $After, [string]$When) {
  $diffs = New-Object Collections.Generic.List[string]
  foreach ($k in $Before.Keys) { Compare-Subset $Before[$k] $After[$k] $k $diffs }
  C $id ($diffs.Count -eq 0) "$When : stores, accounts, products, suppliers, invoices (items, totals, payments, returned quantities), suspended invoices, inventory and sales summary unchanged ($(@($Before.Keys).Count) API views)$(if ($diffs.Count) { ': ' + ($diffs -join ' | ') })"
}
function Test-AllLogins([string]$id, [string]$When) {
  $bad = @()
  foreach ($u in @('sysadmin') + @($script:Pw.Keys)) {
    $p = if ($u -eq 'sysadmin') { $script:SysPassword } else { $script:Pw[$u] }
    try { if (-not (Login $u $p)) { $bad += $u } } catch { $bad += $u }
  }
  C $id ($bad.Count -eq 0) "$When : all $(1 + @($script:Pw.Keys).Count) accounts sign in$(if ($bad.Count) { ' (failed: ' + ($bad -join ', ') + ')' })"
}

# read-only probe of a COPY of the store database (python sqlite3 online backup, then db_probe.py on the copy)
function Get-DbProbe([string]$Label) {
  $copy = Join-Path $WorkDir "probe-$Label.db"
  Remove-Item -LiteralPath $copy -ErrorAction SilentlyContinue
  $code = "import sqlite3,sys,pathlib; s=sqlite3.connect(pathlib.Path(sys.argv[1]).resolve().as_uri()+'?mode=ro', uri=True, timeout=30); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.close(); s.close()"
  & $Python -c $code $DbFile $copy
  if ($LASTEXITCODE -ne 0) { throw "could not copy the database for the probe ($Label)" }
  $json = & $Python $Probe $copy --out (Join-Path $Ev "db-$Label.json")
  Remove-Item -LiteralPath $copy -ErrorAction SilentlyContinue
  ($json -join "`n") | ConvertFrom-Json -AsHashtable
}
# sign-ins write user_sessions and activity_log rows by design; they are reported, never compared
$Volatile = @('user_sessions', 'activity_log', 'sync_attempt_log')
function Compare-Business([string]$id, $A, $B, [string]$When, [string[]]$Allow = @()) {
  $diffs = @(); $allowed = @()
  foreach ($t in $A['businessTables'].Keys) {
    if ($Volatile -contains $t) { continue }
    if (-not $B['businessTables'].ContainsKey($t)) { $diffs += "$t missing"; continue }
    if ($A['businessTables'][$t]['sha256'] -ne $B['businessTables'][$t]['sha256']) {
      $d = "$t ($($A['businessTables'][$t]['rows']) -> $($B['businessTables'][$t]['rows']) rows)"
      if ($Allow -contains $t) { $allowed += $d } else { $diffs += $d }
    }
  }
  foreach ($t in $B['businessTables'].Keys) { if (-not $A['businessTables'].ContainsKey($t)) { $diffs += "$t added" } }
  if ($allowed.Count) { Note "NOTE  [$id] documented change (not counted as unchanged): $($allowed -join ', ')" }
  $n = @($A['businessTables'].Keys | Where-Object { $Volatile -notcontains $_ -and $Allow -notcontains $_ }).Count
  C $id ($diffs.Count -eq 0) "$When : $n business tables byte-identical to the snapshot before the update (SHA-256 per table; sign-in tables $($Volatile -join '/') excluded$(if ($Allow.Count) { '; ' + ($Allow -join '/') + ' reported separately' }))$(if ($diffs.Count) { ': ' + ($diffs -join ', ') })"
  $td = @(); foreach ($k in $A['totals'].Keys) { if ("$($A['totals'][$k])" -ne "$($B['totals'][$k])") { $td += "$k $($A['totals'][$k]) -> $($B['totals'][$k])" } }
  C "$id-T" ($td.Count -eq 0) "$When : accounting totals, stock units, open shifts, suspended invoices and sync outbox unchanged ($(($A['totals'].Keys | ForEach-Object { "$_=$($A['totals'][$_])" }) -join ', '))$(if ($td.Count) { ': ' + ($td -join '; ') })"
}

function Start-Fault([string]$Mode) {
  $ready = Join-Path $WorkDir 'fault-ready.json'; $release = Join-Path $WorkDir 'fault-release'
  Remove-Item -LiteralPath $ready, $release -ErrorAction SilentlyContinue
  $a = @($Helper, $Mode, '--journal', $Journal, '--phases', 'BACKED_UP,SWITCHING,SWITCHED', '--db', $DbFile, '--port', '8080',
    '--ready', $ready, '--release', $release, '--max-seconds', '2400', '--arm-timeout', '3600')
  $script:HelperProc = Start-Process -FilePath $Python -ArgumentList ($a | ForEach-Object { "`"$_`"" }) -PassThru -NoNewWindow `
    -RedirectStandardOutput (Join-Path $Ev 'fault-helper.out.txt') -RedirectStandardError (Join-Path $Ev 'fault-helper.err.txt')
  Note "fault helper ($Mode) started as process $($script:HelperProc.Id), waiting for the updater journal to reach BACKED_UP"
}
function Stop-Fault {
  $release = Join-Path $WorkDir 'fault-release'
  Write-Utf8 $release 'release'
  if ($script:HelperProc) {
    if (-not $script:HelperProc.WaitForExit(30000)) { Stop-Process -Id $script:HelperProc.Id -Force -ErrorAction SilentlyContinue }
  }
}
function Get-FaultInfo { $f = Join-Path $WorkDir 'fault-ready.json'; if (Test-Path -LiteralPath $f) { Get-Content -Raw -LiteralPath $f | ConvertFrom-Json } else { $null } }

function Read-ReleaseJson([string]$Zip) {
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $z = [IO.Compression.ZipFile]::OpenRead($Zip)
  try { $e = $z.Entries | Where-Object { $_.FullName -eq 'release.json' } | Select-Object -First 1; $r = New-Object IO.StreamReader($e.Open()); try { $r.ReadToEnd() | ConvertFrom-Json } finally { $r.Dispose() } } finally { $z.Dispose() }
}
# the version folder the ClixSellUpdater service runs from (docs\AUTO_UPDATE.md: use that updater for status/resolve)
function Get-UpdaterServiceDir { $x = Get-Content -Raw -LiteralPath (Join-Path $AppDir 'service\ClixSellUpdater.xml'); if ($x -match 'versions\\([^\\]+)\\updater\\clixsell-updater\.jar') { $Matches[1] } else { throw 'updater service version not found' } }
function Get-UpdaterJava([string]$Dir) { Join-Path $AppDir "versions\$Dir\runtime\bin\java.exe" }
function Get-UpdaterJar([string]$Dir) { Join-Path $AppDir "versions\$Dir\updater\clixsell-updater.jar" }
function Invoke-Updater([string]$Dir, [string[]]$UArgs) {
  $ErrorActionPreference = 'Continue'
  $out = @(& (Get-UpdaterJava $Dir) -jar (Get-UpdaterJar $Dir) @UArgs 2>&1 | ForEach-Object { "$_" })
  $code = $LASTEXITCODE
  $out | ForEach-Object { Write-Host "    updater-cli> $_" }
  [pscustomobject]@{ Code = $code; Text = ($out -join "`n") }
}

# one complete normal business cycle on the running version: shift, sale, receipt, stock, return, close
function Test-BusinessCycle([string]$idp, [string]$When) {
  $st = $script:Stores[0]
  $AH = Hdr (Login $st.Admin $script:Pw[$st.Admin]); $CH = Hdr (Login $st.Cashier $script:Pw[$st.Cashier])
  $drawers = @((Invoke-RestMethod "$Api/drawers" -Headers $AH) | ForEach-Object { $_ })
  $pid0 = $st.Products[30]
  $q0 = [double](Invoke-RestMethod "$Api/products/$pid0" -Headers $AH).quantity
  Post '/shifts' $CH @{ drawerId = $drawers[0].drawerId; openingCash = 50 } | Out-Null
  $sale = Post '/sales' $CH @{ items = @(@{ productId = $pid0; quantity = 2 }); paymentMethod = 'CASH'; cashReceived = 100 }
  C "$idp-1" ($sale.saleId -gt 0 -and "$($sale.status)" -eq 'COMPLETED') "$When : new cash sale $($sale.invoiceNumber), total $($sale.total)"
  $link = Invoke-RestMethod "$Api/sales/$($sale.saleId)/receipt-link" -Headers $CH
  $html = ''
  try { $html = (Invoke-WebRequest -Uri "http://127.0.0.1:8080$($link.path)" -TimeoutSec 20).Content } catch { $html = "error: $($_.Exception.Message)" }
  C "$idp-2" ($html -match [regex]::Escape("$($sale.invoiceNumber)")) "$When : the receipt page opens and shows invoice $($sale.invoiceNumber)"
  $q1 = [double](Invoke-RestMethod "$Api/products/$pid0" -Headers $AH).quantity
  C "$idp-3" ($q1 -eq $q0 - 2) "$When : stock of the sold product $q0 -> $q1 (sold 2)"
  $full = Invoke-RestMethod "$Api/sales/$($sale.saleId)" -Headers $CH
  Post '/returns' $CH @{ saleId = $sale.saleId; saleItemId = $full.items[0].saleItemId; quantity = 1; reason = 'Damaged'; requestKey = [guid]::NewGuid().ToString() } | Out-Null
  $q2 = [double](Invoke-RestMethod "$Api/products/$pid0" -Headers $AH).quantity
  C "$idp-4" ($q2 -eq $q1 + 1) "$When : return of 1 accepted, stock $q1 -> $q2"
  $cur = (Invoke-RestMethod "$Api/shifts/current" -Headers $CH).shift
  Post "/shifts/$($cur.shiftId)/close" $CH @{ countedCash = $cur.expectedCash; note = 'e2e close'; version = $cur.version } | Out-Null
  C "$idp-5" ($null -eq (Invoke-RestMethod "$Api/shifts/current" -Headers $CH).shift) "$When : shift closed with the expected cash"
}

function Save-ServerLogEvidence([int]$Mark, [string]$Name) {
  $rx = 'Migrating schema|Successfully applied|SQLITE_BUSY|already in use|Application run failed|ON HOLD|V11 product requests|Database backup written|newer than the latest|Started ClixsellBackendApplication|Starting ClixsellBackendApplication|Current version of schema|failed V7 attempt|failed attempt'
  $lines = @(Get-ServerLogLines | Select-Object -Skip $Mark | Where-Object { $_ -match $rx } | ForEach-Object { if ($_.Length -gt 400) { $_.Substring(0, 400) } else { $_ } })
  Write-Utf8 (Join-Path $Ev $Name) (($lines -join "`n") + "`n")
  $lines
}

function Install-Old([string]$Installer, [string]$ExpectedSha, [string]$Label) {
  $sha = Sha $Installer
  M 'IM-003' ($sha -eq $ExpectedSha) "OLD installer is the delivered $Label TEST BUILD (SHA-256 $sha)"
  $script:SysPassword = 'E2e-Sys-Admin-' + (Get-Random -Minimum 100000 -Maximum 999999)
  $pwf = Join-Path $WorkDir 'admin-password.txt'
  Write-Utf8 $pwf $script:SysPassword
  $log = Join-Path $WorkDir 'setup-old.log'
  $p = Start-Process -FilePath $Installer -PassThru -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"", '/MODE=server', "/ADMINPASSWORDFILE=`"$pwf`"")
  if (-not $p.WaitForExit(20 * 60 * 1000)) { throw 'OLD setup did not finish in 20 minutes' }
  Remove-Item -LiteralPath $pwf -ErrorAction SilentlyContinue
  M 'IM-010' ($p.ExitCode -eq 0) "OLD setup installed the store server (exit $($p.ExitCode)), production configuration"
  M 'IM-011' (Wait-Health) 'OLD store server healthy'
}

function Add-DemoData {
  $sysH = Hdr (Login 'sysadmin' $script:SysPassword)
  $script:Pw = [ordered]@{}; $script:Stores = @(); $bc = 0
  foreach ($n in 1, 2) {
    $store = Post '/admin/stores' $sysH @{ name = "Recovery Store $n"; address = "Test street $n" }
    $admin = "rec$n.admin"; $script:Pw[$admin] = "Rec-Admin-Pass-$n"
    Post "/admin/stores/$($store.storeId)/admins" $sysH @{ username = $admin; fullName = "Rec Admin $n"; password = $script:Pw[$admin] } | Out-Null
    $AH = Hdr (Login $admin $script:Pw[$admin])
    $u = "rec$n.cashier"; $script:Pw[$u] = "Rec-Cashier-Pass-$n"
    Post '/store/cashiers' $AH @{ username = $u; fullName = "Rec Cashier $n"; password = $script:Pw[$u] } | Out-Null
    $sup = (Post '/suppliers' $AH @{ name = "Rec Supplier $n"; whatsappNumber = "+970 59 900 10$n" }).name
    $products = @()
    for ($i = 1; $i -le 35; $i++) {
      $bc++
      $products += (Post '/products' $AH @{ name = "Rec Product $n-$i"; barcode = (Get-Ean13 ('729100' + $bc.ToString('000000'))); category = 'other'
          sellingPrice = [math]::Round(2 + $i * 0.75, 2); costPrice = [math]::Round(1 + $i * 0.5, 2); quantity = 100; minStock = 2; supplierName = $sup }).productId
    }
    $CH = Hdr (Login $u $script:Pw[$u])
    $drawer = Post '/drawers' $AH @{ name = "Rec Till $n" }
    Post '/shifts' $CH @{ drawerId = $drawer.drawerId; openingCash = 100 } | Out-Null
    $sales = @()
    for ($k = 0; $k -lt 4; $k++) {
      $items = @(@{ productId = $products[$k]; quantity = 2 }, @{ productId = $products[10 + $k]; quantity = 1 })
      if ($k -lt 2) { $sales += (Post '/sales' $CH @{ items = $items; paymentMethod = 'CASH'; cashReceived = 200 }).saleId }
      else { $sales += (Post '/sales' $CH @{ items = $items; paymentMethod = 'CARD' }).saleId }
    }
    $first = Invoke-RestMethod "$Api/sales/$($sales[0])" -Headers $CH
    Post '/returns' $CH @{ saleId = $sales[0]; saleItemId = $first.items[0].saleItemId; quantity = 1; reason = 'Damaged'; requestKey = [guid]::NewGuid().ToString() } | Out-Null
    foreach ($q in 1, 2) { Post '/sales/suspended' $CH @{ items = @(@{ productId = $products[20 + $q]; quantity = $q }) } | Out-Null }
    $cur = (Invoke-RestMethod "$Api/shifts/current" -Headers $CH).shift
    Post "/shifts/$($cur.shiftId)/close" $CH @{ countedCash = $cur.expectedCash; note = 'close'; version = $cur.version } | Out-Null
    $script:Stores += [pscustomobject]@{ Index = $n; StoreId = $store.storeId; Admin = $admin; Cashier = $u; Products = $products; Sales = $sales }
  }
  C 'IM-020' $true "test store data: 2 stores, 4 accounts (+ sysadmin), 70 products, 2 suppliers, 8 sales (cash + card), 2 returns, 4 suspended invoices, shifts closed"
}

function Enable-TestUpdates([string]$ReleaseZip, [int]$Sequence, [string]$ExpectedSha) {
  $r = Invoke-Toolkit '3-New-ClixSellDemoUpdateFeed.ps1' @('-ReleaseZip', $ReleaseZip, '-DemoDir', $DemoDir, '-Sequence', "$Sequence", '-Port', "$FeedPort", '-ExpectedSha256', $ExpectedSha)
  M "IM-02$Sequence" ($r.Code -eq 0 -and $r.Text -match 'SHA-256 matches') "feed ${Sequence}: the package SHA-256 was checked BEFORE signing with the ephemeral TEST key, manifest signed and verified by the installed updater"
  if ($Sequence -eq 1) {
    $r = Invoke-Toolkit '5-Start-ClixSellDemoFeed.ps1' @('-DemoDir', $DemoDir, '-Port', "$FeedPort")
    M 'IM-024' ($r.Code -eq 0) 'loopback feed started (127.0.0.1 only)'
    $r = Invoke-Toolkit '4-Enable-ClixSellTestUpdates.ps1' @('-Method', 'Manual', '-DemoDir', $DemoDir, '-Port', "$FeedPort", '-InitialDelaySeconds', '5', '-DeferredRetryMinutes', '5', '-Confirm', 'YES')
    M 'IM-025' ($r.Code -eq 0) 'TEST updates enabled (test environment, TEST trust file, loopback feed; quiet period NOT shortened)'
  }
}

# waits for the update outcome while watching the journal: write attempts during the unsafe transition (must never
# succeed) and, for InsideMigrationKill, terminates the exact new server process once the V11 backup is complete
function Wait-UpdateOutcome([int]$Mark, [int]$TimeoutSeconds, [hashtable]$CashierHdr, [string]$ProductId) {
  $end = (Get-Date).AddSeconds($TimeoutSeconds)
  $script:WriteProbes = New-Object Collections.Generic.List[string]
  $script:KillInfo = $null
  $printed = $Mark
  $unsafe = @('STOPPING', 'BACKED_UP', 'SWITCHING')   # server stopped; in SWITCHED the new server may already serve
  while ((Get-Date) -lt $end) {
    $ph = Get-JournalPhase
    if ($unsafe -contains $ph -and $script:WriteProbes.Count -lt 8) {
      $code = 'no answer'
      try {
        $r = Invoke-WebRequest -Method Post -Uri "$Api/sales/suspended" -Headers $CashierHdr -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 3 `
          -Body (@{ items = @(@{ productId = $ProductId; quantity = 1 }) } | ConvertTo-Json -Depth 5)
        $code = "HTTP $([int]$r.StatusCode)"
      } catch { $code = 'connection refused/no answer' }
      $script:WriteProbes.Add("$(Get-Date -Format 'HH:mm:ss.fff') phase $ph -> $code")
    }
    if ($Scenario -eq 'InsideMigrationKill' -and -not $script:KillInfo -and (Get-FaultInfo)) {
      $bk = @(Get-ChildItem -LiteralPath (Join-Path $DataDir 'data') -Filter 'clixsell-backup-before-v11-*.db' -ErrorAction SilentlyContinue)
      if ($bk.Count -ge 1) {
        $s1 = $bk[0].Length; Start-Sleep -Milliseconds 300; $s2 = (Get-Item -LiteralPath $bk[0].FullName).Length
        if ($s1 -eq $s2 -and $s1 -gt 0) {
          $proc = @(Get-CimInstance Win32_Process -Filter "Name = 'java.exe'" | Where-Object { "$($_.CommandLine)" -match 'clixsell-backend\.jar' })
          if ($proc.Count -eq 1) {
            $t = Get-Date
            Stop-Process -Id $proc[0].ProcessId -Force
            $script:KillInfo = [pscustomobject]@{ Pid = $proc[0].ProcessId; At = $t.ToUniversalTime().ToString('o'); BackupFile = $bk[0].Name; BackupBytes = $s2
              BackupWritten = $bk[0].LastWriteTimeUtc.ToString('o'); CommandLineHasNewServer = ("$($proc[0].CommandLine)" -match 'current\\server\\clixsell-backend\.jar') }
            Note "terminated the new store server java.exe (PID $($proc[0].ProcessId)) at $($script:KillInfo.At); V11 backup $($bk[0].Name) complete ($s2 bytes)"
          }
        }
      }
    }
    $lines = @(Get-LogLines)
    for ($i = $printed; $i -lt $lines.Count; $i++) { Write-Host "    updater: $($lines[$i])" }
    $printed = $lines.Count
    for ($i = $Mark; $i -lt $lines.Count; $i++) {
      if ($lines[$i] -match $OutcomeRx -and $lines[$i] -notmatch 'nothing to repair') {
        $o = $Matches[1]
        if (@('INSTALLED', 'ROLLED_BACK', 'REJECTED', 'FAILED_NEEDS_ATTENTION', 'ABORTED', 'ERROR') -contains $o) {
          return [pscustomobject]@{ Outcome = $o; Line = $lines[$i]; Index = $i }
        }
      }
    }
    Start-Sleep -Milliseconds 250
  }
  throw "no update outcome within $TimeoutSeconds s"
}

try {
  # ═══ 0. disposable machine, fresh fixture, verified inputs ═══
  C 'IM-001' ($env:GITHUB_ACTIONS -eq 'true' -and "$env:RUNNER_ENVIRONMENT" -ne 'self-hosted') "disposable GitHub-hosted runner (RUNNER_ENVIRONMENT '$env:RUNNER_ENVIRONMENT', machine $env:COMPUTERNAME)"
  M 'IM-002' (-not (Test-Path -LiteralPath $DataDir) -and -not (Get-Service ClixSellServer -ErrorAction SilentlyContinue)) 'fresh fixture: no ClixSell data folder and no ClixSell service before this test'
  $newSha = Sha $NewReleaseZip
  M 'IM-004' ($newSha -eq $ExpectedNewPackageSha256) "NEW release package is the UNMODIFIED 3600731 candidate (inner ZIP SHA-256 $newSha)"
  $New = Read-ReleaseJson $NewReleaseZip
  $NewDir = "$($New.version)-$("$($New.sourceCommit)".Substring(0, 7))"
  M 'IM-005' ("$($New.sourceCommit)" -eq $ExpectedNewCommit -and [int]$New.build -eq 3 -and "$($New.schemaLatest)" -eq 'V11') "NEW release.json: $NewDir build $($New.build) schema $($New.schemaLatest)"
  $Old = Read-ReleaseJson $OldReleaseZip
  $OldDir = "$($Old.version)-$("$($Old.sourceCommit)".Substring(0, 7))"
  M 'IM-006' ("$($Old.sourceCommit)" -eq $ExpectedOldCommit -and "$($Old.schemaLatest)" -eq 'V10') "OLD release.json: $OldDir build $($Old.build) schema $($Old.schemaLatest)"
  if ($Scenario -eq 'Chain') {
    $Mid = Read-ReleaseJson $MidReleaseZip
    $MidDir = "$($Mid.version)-$("$($Mid.sourceCommit)".Substring(0, 7))"
    M 'IM-007' ("$($Mid.sourceCommit)" -eq $ExpectedMidCommit -and [int]$Mid.build -eq 2 -and [int]$Old.build -eq 1) "chain: $OldDir (build $($Old.build)) -> $MidDir (build $($Mid.build)) -> $NewDir (build $($New.build))"
  }

  # ═══ 1. OLD installed like the owner's computer ═══
  Install-Old $OldInstaller $ExpectedOldInstallerSha256 $ExpectedOldCommit.Substring(0, 7)
  M 'IM-012' ((Get-CurrentDir) -eq $OldDir) "current -> $OldDir"
  $svcXml = Get-Content -Raw -LiteralPath (Join-Path $AppDir 'service\ClixSellServer.xml')
  $dbOk = $svcXml -match [regex]::Escape("name=`"CLIXSELL_DB_PATH`" value=`"$DbFile`"")
  $bkOk = $svcXml -match [regex]::Escape("--clixsell.backup.dir=$DataDir\backups")
  M 'IM-013' ($dbOk -and $bkOk -and (Test-Path -LiteralPath $DbFile)) "effective database $DbFile and backup folder $DataDir\backups belong to this fresh runner installation (service configuration)"

  # ═══ 2. populated V10 test store ═══
  Add-DemoData
  $sysH = Hdr (Login 'sysadmin' $script:SysPassword)
  $sync = $null; try { $sync = Invoke-RestMethod "$Api/sync/status" -Headers (Hdr (Login $script:Stores[0].Admin $script:Pw[$script:Stores[0].Admin])) } catch { }
  Note "sync status of the test store: $(if ($sync) { ($sync | ConvertTo-Json -Compress -Depth 4) } else { 'not available' })"
  C 'IM-014' (-not $sync -or -not ($sync.PSObject.Properties['enabled']) -or -not $sync.enabled) 'central sync is not configured on the test store (no data leaves the runner)'
  $ready = Invoke-RestMethod "$Api/system/update-readiness"
  C 'IM-015' ([int]$ready.schemaVersion -eq 10) "OLD database schema V$($ready.schemaVersion)"
  $script:Before = Get-Snapshot
  $script:DbBefore = Get-DbProbe 'before'
  C 'IM-016' ($script:DbBefore['integrity'] -eq 'ok' -and $script:DbBefore['schema'] -eq 10 -and $script:DbBefore['v11Objects'] -eq 0) "snapshot before the update: integrity $($script:DbBefore['integrity']), Flyway V$($script:DbBefore['schema']), $(@($script:DbBefore['businessTables'].Keys).Count) business tables hashed"
  Test-AllLogins 'IM-017' 'before the update'
  $CH = Hdr (Login $script:Stores[0].Cashier $script:Pw[$script:Stores[0].Cashier])

  if ($Scenario -eq 'Chain') {
    # ═══ C. 03d38cc -> 7464511 -> 3600731 on the SAME store ═══
    $midSha = Sha $MidReleaseZip
    Note "7464511 release package SHA-256 $midSha"
    Enable-TestUpdates $MidReleaseZip 1 $midSha
    foreach ($hop in @(@{ N = 1; Dir = $MidDir; Build = 2; Schema = 10 }, @{ N = 2; Dir = $NewDir; Build = 3; Schema = 11 })) {
      if ($hop.N -eq 2) {
        Enable-TestUpdates $NewReleaseZip 2 $ExpectedNewPackageSha256
        Restart-Service ClixSellUpdater
      }
      $mark = @(Get-LogLines).Count
      $o = Wait-UpdateOutcome $mark 2700 $CH $script:Stores[0].Products[25]
      M "IM-C$($hop.N)0" ($o.Outcome -eq 'INSTALLED') "hop $($hop.N): automatic update INSTALLED -> $($hop.Dir) ($($o.Line))"
      M "IM-C$($hop.N)1" (Wait-Health 300) "hop $($hop.N): store server healthy"
      C "IM-C$($hop.N)2" ((Get-CurrentDir) -eq $hop.Dir -and [int](Invoke-RestMethod "$Api/system/compatibility").build -eq $hop.Build) "hop $($hop.N): current -> $($hop.Dir), running build $($hop.Build)"
      C "IM-C$($hop.N)3" ([int](Invoke-RestMethod "$Api/system/update-readiness").schemaVersion -eq $hop.Schema) "hop $($hop.N): schema V$($hop.Schema)"
      $bk = @(Get-ChildItem (Join-Path $DataDir 'backups') -Directory -Filter "update-*-to-$($hop.Dir)-*")
      C "IM-C$($hop.N)4" ($bk.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $bk[0].FullName 'BACKUP.json'))) "hop $($hop.N): verified pre-update backup $(if ($bk.Count) { $bk[0].Name })"
      C "IM-C$($hop.N)5" (-not ($script:WriteProbes | Where-Object { $_ -match 'HTTP 2\d\d' })) "hop $($hop.N): no write accepted during the unsafe transition ($(@($script:WriteProbes).Count) attempts: $(($script:WriteProbes | Select-Object -First 3) -join '; '))"
      Test-AllLogins "IM-C$($hop.N)6" "hop $($hop.N): identity"
      Compare-Snapshots "IM-C$($hop.N)7" $script:Before (Get-Snapshot) "hop $($hop.N)"
      $db = Get-DbProbe "chain-hop$($hop.N)"
      Compare-Business "IM-C$($hop.N)8" $script:DbBefore $db "hop $($hop.N)"
      $sv = Get-Json '/admin/stores' $sysH
      C "IM-C$($hop.N)9" (@($sv).Count -eq 2) "hop $($hop.N): store identities (2 stores) and settings readable"
      Restart-Service ClixSellServer
      C "IM-C$($hop.N)A" (Wait-Health 300) "hop $($hop.N): store server healthy again after a service restart"
    }
    Test-BusinessCycle 'IM-C30' 'after the chain on V11'
  } else {
    # ═══ 3. the real update with a fault created at a proven moment ═══
    $mode = @{ BeforeSchema = 'lock-exclusive'; InsideMigration = 'lock-reserved'; InsideMigrationKill = 'lock-reserved'; AfterCommit = 'port' }[$Scenario]
    Enable-TestUpdates $NewReleaseZip 1 $ExpectedNewPackageSha256
    $serverMark = @(Get-ServerLogLines).Count
    Start-Fault $mode
    $mark = @(Get-LogLines).Count
    Restart-Service ClixSellUpdater
    $o = Wait-UpdateOutcome $mark 2700 $CH $script:Stores[0].Products[25]
    $fi = Get-FaultInfo
    Note "fault: $(if ($fi) { $fi | ConvertTo-Json -Compress } else { 'never armed' })"
    C 'IM-030' ($null -ne $fi -and @('BACKED_UP', 'SWITCHING', 'SWITCHED') -contains "$($fi.journalPhaseWhenArmed)") "fault ($mode) created when the journal said $(if ($fi) { $fi.journalPhaseWhenArmed } else { '-' }) at $(if ($fi) { $fi.armedAt } else { '-' }): old server stopped, pre-update backup written, new server not yet started"
    C 'IM-031' ($o.Outcome -eq 'FAILED_NEEDS_ATTENTION') "updater outcome FAILED_NEEDS_ATTENTION (schema change, new version not healthy, no automatic downgrade): $($o.Line)"
    C 'IM-032' (-not ($script:WriteProbes | Where-Object { $_ -match 'HTTP 2\d\d' }) -and $script:WriteProbes.Count -ge 1) "no write accepted during the unsafe transition ($($script:WriteProbes.Count) attempts: $(($script:WriteProbes | Select-Object -First 4) -join '; '))"
    Write-Utf8 (Join-Path $Ev 'write-probes.txt') (($script:WriteProbes -join "`n") + "`n")
    if ($Scenario -eq 'InsideMigrationKill') {
      C 'IM-033' ($null -ne $script:KillInfo -and $script:KillInfo.CommandLineHasNewServer) "abrupt process exit: the exact new server java.exe was terminated after the V11 backup was complete ($(if ($script:KillInfo) { $script:KillInfo | ConvertTo-Json -Compress } else { 'not done' }))"
      if ($script:KillInfo) { Write-Utf8 (Join-Path $Ev 'kill.json') ($script:KillInfo | ConvertTo-Json) }
    }
    Stop-Fault
    $fi = Get-FaultInfo
    C 'IM-034' ($null -ne $fi -and $fi.PSObject.Properties['releasedBy'] -and "$($fi.releasedBy)" -eq 'release file') "fault removed by the test after the outcome (released $(if ($fi -and $fi.PSObject.Properties['releasedAt']) { $fi.releasedAt }))"
    C 'IM-035' ((Get-Service ClixSellServer).Status -eq 'Stopped' -and $null -ne (Get-InstallState).PSObject.Properties['serverHold']) 'store server STOPPED and HELD (install-state serverHold)'
    $slog = Save-ServerLogEvidence $serverMark 'server-log-during-update.txt'
    $mig = @($slog | Where-Object { $_ -match 'Migrating schema "main" to version "11' })
    $okV11 = @($slog | Where-Object { $_ -match 'Successfully applied 1 migration.*v11' })
    $busy = @($slog | Where-Object { $_ -match 'SQLITE_BUSY' })
    $port = @($slog | Where-Object { $_ -match 'already in use' })
    $v11b = @(Get-ChildItem -LiteralPath (Join-Path $DataDir 'data') -Filter 'clixsell-backup-before-v11-*.db' -ErrorAction SilentlyContinue)
    $db = Get-DbProbe 'after-failure'
    Note "after the failure: schema V$($db['schema']), V11 objects $($db['v11Objects']), Flyway V11 success rows $($db['flywaySuccessV11']), failed rows $($db['flywayFailedRows']), V11 migration backups $($v11b.Count), server start attempts that began V11: $($mig.Count)"
    switch ($Scenario) {
      'BeforeSchema' {
        C 'IM-040' ($mig.Count -eq 0 -and $busy.Count -ge 1 -and $v11b.Count -eq 0) "timing: the new server stopped BEFORE the V11 migration started (no 'Migrating ... 11' line, SQLITE_BUSY, no V11 backup)"
        C 'IM-041' ($db['schema'] -eq 10 -and $db['v11Objects'] -eq 0) 'database still V10, no V11 object'
      }
      { $_ -in 'InsideMigration', 'InsideMigrationKill' } {
        C 'IM-040' ($mig.Count -ge 1 -and $okV11.Count -eq 0 -and $v11b.Count -ge 1) "timing: INSIDE the V11 migration after its pre-flight and backup, before commit ('Migrating ... 11' $($mig.Count)x, never 'Successfully applied', V11 backups $($v11b.Count))"
        C 'IM-041' ($db['schema'] -eq 10 -and $db['v11Objects'] -eq 0 -and $db['integrity'] -eq 'ok') "nothing of V11 committed: database V$($db['schema']), V11 objects $($db['v11Objects']), integrity $($db['integrity'])"
        if ($Scenario -eq 'InsideMigration') { C 'IM-042' ($busy.Count -ge 1) 'the failure was an exception (SQLITE_BUSY at the first schema statement), not a process kill' }
      }
      'AfterCommit' {
        C 'IM-040' ($okV11.Count -ge 1 -and $port.Count -ge 1) "timing: AFTER the V11 commit ('Successfully applied ... v11'), then the server could not open its port and exited"
        C 'IM-041' ($db['schema'] -eq 11 -and $db['v11Objects'] -eq 16 -and $db['flywaySuccessV11'] -eq 1) "database is V11 (committed): V11 objects $($db['v11Objects']), Flyway V11 rows $($db['flywaySuccessV11'])"
      }
    }
    Compare-Business 'IM-043' $script:DbBefore $db 'after the failure (before any recovery)'

    # the held server refuses to start; the old program never meets the live database through the services
    Start-Service ClixSellServer -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 40
    $holdLog = @(Get-ChildItem (Join-Path $DataDir 'logs') -File -ErrorAction SilentlyContinue | Where-Object { (Get-Content -Raw -LiteralPath $_.FullName -ErrorAction SilentlyContinue) -match 'ON HOLD' })
    C 'IM-044' ((Get-Health) -ne 'UP' -and $holdLog.Count -ge 1) 'a person starting ClixSellServer while held: refused (server log "ON HOLD")'
    Stop-Service ClixSellServer -ErrorAction SilentlyContinue
    $oldJava = @(Get-CimInstance Win32_Process -Filter "Name = 'java.exe'" | Where-Object { "$($_.CommandLine)" -match [regex]::Escape("versions\$OldDir\") -and "$($_.CommandLine)" -match 'clixsell-backend' })
    C 'IM-045' ((Get-CurrentDir) -eq $NewDir -and $oldJava.Count -eq 0) "the OLD V10 program is not running and 'current' stays on $NewDir while the database may be V11"
    $UDir = Get-UpdaterServiceDir
    Note "the updater service runs from versions\$UDir (used for status and resolve)"
    $st = Invoke-Updater $UDir @('status', '--app-dir', $AppDir, '--data-dir', $DataDir)
    C 'IM-046' ($st.Text -match 'SERVER HOLD' -and $st.Text -match 'restore-backup') 'updater status explains the hold and the recovery choices'
    $j = Get-Journal
    $backupDir = "$($j.backup)"
    C 'IM-047' ($backupDir -and (Test-Path -LiteralPath (Join-Path $backupDir 'BACKUP.json'))) "the journal records the verified pre-update backup ($backupDir)"

    # ═══ 4. recovery: an operator step ═══
    Stop-Service ClixSellUpdater
    if ($InvalidBackupCase) {
      $bdb = Join-Path $backupDir 'clixsell.db'
      $keep = Join-Path $WorkDir 'backup-original.db'
      Copy-Item -LiteralPath $bdb -Destination $keep
      $liveBefore = Sha $DbFile
      $fs = [IO.File]::Open($bdb, 'Open', 'ReadWrite'); try { $fs.Position = 8192; $zero = New-Object byte[] 4096; $fs.Write($zero, 0, $zero.Length) } finally { $fs.Dispose() }
      $r = Invoke-Updater $UDir @('resolve', '--action', 'restore-backup', '--confirm', 'RESTORE', '--app-dir', $AppDir, '--data-dir', $DataDir)
      C 'IM-050' ($r.Code -ne 0) "INVALID backup (4 KiB overwritten): restore-backup refused (exit $($r.Code)): $((($r.Text -split "`n") | Select-Object -Last 1))"
      C 'IM-051' ((Sha $DbFile) -eq $liveBefore -and (Get-Health) -ne 'UP' -and $null -ne (Get-InstallState).PSObject.Properties['serverHold']) 'the live database was NOT overwritten (same SHA-256), the server stays held'
      Copy-Item -LiteralPath $keep -Destination $bdb -Force
      $rec = Get-Content -Raw (Join-Path $backupDir 'BACKUP.json') | ConvertFrom-Json
      C 'IM-052' ((Sha $bdb) -eq "$($rec.sha256.'clixsell.db')") 'original backup bytes put back (SHA-256 matches BACKUP.json again)'
    }
    if ($Recovery -eq 'RestoreBackup') {
      $r = Invoke-Updater $UDir @('resolve', '--action', 'restore-backup', '--app-dir', $AppDir, '--data-dir', $DataDir)
      C 'IM-060' ($r.Code -eq 3 -and (Get-Health) -ne 'UP') "restore-backup without --confirm changes nothing (exit $($r.Code))"
      $r = Invoke-Updater $UDir @('resolve', '--action', 'restore-backup', '--confirm', 'RESTORE', '--app-dir', $AppDir, '--data-dir', $DataDir)
      C 'IM-061' ($r.Code -eq 0 -and $r.Text -match 'RESOLVED') 'operator restore (resolve restore-backup --confirm RESTORE): RESOLVED - recovery required an OPERATOR step'
      M 'IM-062' (Wait-Health 300) 'the OLD server really starts again'
      C 'IM-063' ((Get-CurrentDir) -eq $OldDir -and [int](Invoke-RestMethod "$Api/system/compatibility").build -eq [int]$Old.build) "current -> $OldDir, running build $($Old.build) (old program + verified V10 snapshot together)"
      $db2 = Get-DbProbe 'after-restore'
      C 'IM-064' ($db2['schema'] -eq 10 -and $db2['v11Objects'] -eq 0 -and $db2['flywayFailedRows'] -eq 0 -and $db2['integrity'] -eq 'ok' -and $db2['foreignKeyProblems'] -eq 0) "restored database: Flyway V$($db2['schema']) (no failed rows), no V11 object, integrity $($db2['integrity']), foreign keys ok"
      Compare-Business 'IM-065' $script:DbBefore $db2 'after the restore (before any new transaction)' @('sync_installation', 'sync_state')
      Compare-Snapshots 'IM-066' $script:Before (Get-Snapshot) 'after the restore (API)'
      C 'IM-067' (@(Get-ChildItem (Join-Path $DataDir 'data') -Filter 'clixsell-before-restore-*.db').Count -ge 1) 'the database from before the restore is kept (clixsell-before-restore-*.db)'
      Test-AllLogins 'IM-068' 'after the restore'
      Test-BusinessCycle 'IM-069' 'after the restore (V10)'
      Start-Service ClixSellUpdater
      $mk = @(Get-LogLines).Count
      $o2 = $null; try { $o2 = Wait-UpdateOutcome $mk 600 $CH $script:Stores[0].Products[25] } catch { }
      C 'IM-070' ($o2 -and $o2.Outcome -eq 'REJECTED' -and (Get-CurrentDir) -eq $OldDir) "the failed V11 release is NOT installed again automatically (documented): $(if ($o2) { $o2.Line } else { 'no outcome' })"
    } elseif ($Recovery -eq 'RetryNew') {
      $r = Invoke-Updater $UDir @('resolve', '--action', 'retry-new', '--health-seconds', '600', '--app-dir', $AppDir, '--data-dir', $DataDir)
      C 'IM-060' ($r.Code -eq 0 -and $r.Text -match 'RESOLVED') "operator retry (resolve retry-new) after the cause was removed: RESOLVED (exit $($r.Code))"
      M 'IM-062' (Wait-Health 300) 'the NEW server starts'
      C 'IM-063' ((Get-CurrentDir) -eq $NewDir -and [int](Invoke-RestMethod "$Api/system/compatibility").build -eq [int]$New.build) "current -> $NewDir, running build $($New.build)"
      $db2 = Get-DbProbe 'after-retry'
      C 'IM-064' ($db2['schema'] -eq 11 -and $db2['flywaySuccessV11'] -eq 1 -and $db2['flywayFailedRows'] -eq 0 -and $db2['v11Objects'] -eq 16 -and $db2['integrity'] -eq 'ok') "retried to V11 exactly once: Flyway V11 success rows $($db2['flywaySuccessV11']), failed rows $($db2['flywayFailedRows']), V11 objects $($db2['v11Objects']), integrity $($db2['integrity'])"
      C 'IM-064D' ($db2['totals']['duplicateBarcodes'] -eq 0 -and $db2['totals']['products'] -eq $script:DbBefore['totals']['products']) "no duplicate product: $($db2['totals']['products']) products (before $($script:DbBefore['totals']['products'])), duplicate barcodes $($db2['totals']['duplicateBarcodes'])"
      Compare-Business 'IM-065' $script:DbBefore $db2 'after the retry (before any new transaction)'
      Compare-Snapshots 'IM-066' $script:Before (Get-Snapshot) 'after the retry (API)'
      $prs = Invoke-RestMethod "$Api/product-requests/status" -Headers (Hdr (Login $script:Stores[0].Admin $script:Pw[$script:Stores[0].Admin]))
      C 'IM-067' (-not $prs.enabled) 'product requests stay OFF by default after the retry'
      Test-AllLogins 'IM-068' 'after the retry'
      Test-BusinessCycle 'IM-069' 'after the retry (V11)'
      # a person runs the OLD (V10) Setup.exe over the V11 store: it must refuse before touching anything
      $schemaBefore = (Get-DbProbe 'before-old-setup')['schema']
      $log2 = Join-Path $WorkDir 'setup-old-over-v11.log'
      $p2 = Start-Process -FilePath $OldInstaller -PassThru -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log2`"", '/MODE=server')
      if (-not $p2.WaitForExit(20 * 60 * 1000)) { throw 'old setup over V11 did not finish in 20 minutes' }
      $why = @(Get-ChildItem -LiteralPath $WorkDir, (Join-Path $DataDir 'logs') -File -ErrorAction SilentlyContinue |
          Where-Object { $_.Name -like 'setup*' } | ForEach-Object { Get-Content -LiteralPath $_.FullName -ErrorAction SilentlyContinue } |
          Where-Object { $_ -match 'no downgrade|newer than' } | Select-Object -First 1)
      C 'IM-071' ($p2.ExitCode -ne 0) "the OLD V10 Setup.exe run over the V11 store is REFUSED (exit $($p2.ExitCode)): $(if ($why) { $why } else { 'reason line not found in the setup logs' })"
      $schemaAfter = (Get-DbProbe 'after-old-setup')['schema']
      C 'IM-072' ((Wait-Health 300) -and (Get-CurrentDir) -eq $NewDir -and $schemaBefore -eq 11 -and $schemaAfter -eq 11) "after the refused old setup: V11 program still current and healthy, database still V$schemaAfter (the V10 program never started on it)"
      Start-Service ClixSellUpdater
    }
    $v11b = @(Get-ChildItem -LiteralPath (Join-Path $DataDir 'data') -Filter 'clixsell-backup-before-v11-*.db' -ErrorAction SilentlyContinue)
    Note "V11 migration backups left in the data folder: $($v11b.Count) (one per start attempt that reached the V11 backup)"
  }
} catch {
  Note "ERROR $($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
  $script:Failures++
} finally {
  try { Stop-Fault } catch { }
  try { & $Ps51 -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Toolkit '6-Stop-ClixSellDemoFeed.ps1') -DemoDir $DemoDir | Out-Null } catch { }
  if (Test-Path -LiteralPath (Join-Path $DemoDir 'keys')) { Remove-Item -Recurse -Force -LiteralPath (Join-Path $DemoDir 'keys') -ErrorAction SilentlyContinue }
  foreach ($f in @($UpdLog, $Journal)) { if (Test-Path -LiteralPath $f) { Copy-Item -LiteralPath $f -Destination $Ev -ErrorAction SilentlyContinue } }
  Get-CimInstance Win32_Service -Filter "Name like 'ClixSell%'" | Format-Table Name, State, StartName -AutoSize | Out-Host
  $passes = @($script:Results | Where-Object { $_ -match ' PASS  \[' }).Count
  $fails = @($script:Results | Where-Object { $_ -match ' FAIL  \[' }).Count
  $summary = "RESULT: $(if ($script:Failures -eq 0) { 'ALL PASSED' } else { "$($script:Failures) FAILURE(S)" }) ($passes checks passed, $fails failed) scenario $Scenario recovery $Recovery"
  $script:Results.Add($summary)
  Write-Utf8 $Report (($script:Results -join "`n") + "`n")
  Write-Host $summary
}
if ($script:Failures -ne 0) { exit 1 }
exit 0
