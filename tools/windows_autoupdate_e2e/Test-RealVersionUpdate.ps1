<#
.SYNOPSIS
  ClixSell POS - REAL version-to-version automatic update on a DISPOSABLE Windows machine (GitHub Actions runner).
.DESCRIPTION
  Unlike Test-AutoUpdateE2E.ps1 (derived variants of ONE release), this test uses two REAL releases built by CI from
  their own commits:
    OLD = a previously delivered installer, installed exactly like the owner's computer: store server, PRODUCTION
          configuration (no update settings). Default: commit 03d38cc, build 1, schema V10 (no Gemini, no update
          screen). With -OldHasUpdateFeatures it can be 7464511 (1.0.1 build 2, schema V10, Gemini + update screen).
    NEW = the release package of THIS commit (1.0.2 build 3, schema V11: product requests, switched OFF by default).
  It drives the update ONLY through the owner toolkit (tools\graduation_update_demo, run with Windows PowerShell 5.1)
  and the INSTALLED ClixSellUpdater service:
    production -> DISABLED, no request; toolkit feed (TEST key, signed manifest, verify-package); enable refused while a
    shift is open; same-version setup enables TEST updates; open shift -> DEFERRED; idle (real 10-minute quiet period,
    nothing shortened) -> INSTALLED; data identical (2 stores, 6 accounts, 70 products, suppliers, cash/card sales,
    returns, suspended invoices, reports); backup + integrity; Gemini endpoints present and "not configured" does not
    break selling; schema V(old) -> V(new) with the V11 migration checks (migration backup, V10 backup still readable
    by the OLD program, product requests OFF by default); desktop app starts before and after.
  Recovery: tampered package -> REJECTED; old release re-signed -> DOWNGRADE REJECTED; postponed in the app -> no
  check; "check now" -> broken release -> automatic ROLLBACK (download progress seen in the app API); restore script ->
  production/DISABLED; feed stopped. The TEST key is created inside the work folder and never leaves the runner.
  NEVER run this on a real store computer.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$OldInstaller,
  [Parameter(Mandatory = $true)][string]$OldReleaseZip,
  [Parameter(Mandatory = $true)][string]$NewReleaseZip,
  [Parameter(Mandatory = $true)][string]$WorkDir,
  [string]$ExpectedOldInstallerSha256 = '102bd694ed653f5978e5a3fb9d84330180ca07160c1c6cf66f6084480f26fdc1',
  [string]$ExpectedOldCommit = '03d38cc843206f37d3fc9d3b14c5c97e75f479b4',
  [int]$ExpectedOldSchema = 10,
  [int]$ExpectedNewSchema = 11,
  [switch]$OldHasUpdateFeatures,          # OLD already has /api/ai/status and /api/system/update-status (7464511)
  [int]$FeedPort = 18765
)
$ErrorActionPreference = 'Stop'
$OldLabel = $ExpectedOldCommit.Substring(0, 7)
Set-StrictMode -Version 2.0
if (-not $env:GITHUB_ACTIONS -and -not $env:CLIXSELL_E2E_DISPOSABLE_MACHINE) {
  throw 'refusing to run: this test installs services and is only for disposable machines (GitHub Actions runners)'
}

$AppDir = Join-Path $env:ProgramFiles 'ClixSell'
$DataDir = Join-Path $env:ProgramData 'ClixSell'
$UpdLog = Join-Path $DataDir 'updates\updater.log'
$Api = 'http://127.0.0.1:8080/api'
$Repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$Toolkit = Join-Path $Repo 'tools\graduation_update_demo'
$Ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$DemoDir = Join-Path $WorkDir 'owner-demo'          # stands for Documents\ClixSellUpdateDemo on the owner's computer
$FeedLog = Join-Path $DemoDir 'feed.log'
$Report = Join-Path $WorkDir 'E2E-RealVersionUpdate.txt'
$script:Results = New-Object Collections.Generic.List[string]
$script:Failures = 0

function Note([string]$t) { $l = "$(Get-Date -Format 'HH:mm:ss') $t"; Write-Host $l; $script:Results.Add($l) }
function Pass([string]$t) { Note "PASS  $t" }
function Check([bool]$ok, [string]$t) { if ($ok) { Pass $t } else { Note "FAIL  $t"; $script:Failures++ } }
function Must([bool]$ok, [string]$t) { if ($ok) { Pass $t } else { Note "FAIL  $t (cannot continue)"; $script:Failures++; throw "test stopped: $t" } }
function Sha([string]$f) {
  $st = New-Object IO.FileStream($f, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try { $h = [Security.Cryptography.SHA256]::Create(); try { ([BitConverter]::ToString($h.ComputeHash($st)) -replace '-', '').ToLowerInvariant() } finally { $h.Dispose() } } finally { $st.Dispose() }
}
function Write-Utf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }

# ── installed state ─────────────────────────────────────────────────────────────────────────────
function Get-CurrentDir { (Get-Item -LiteralPath (Join-Path $AppDir 'current')).Target | ForEach-Object { Split-Path -Leaf $_ } | Select-Object -First 1 }
function Get-InstallState { Get-Content -Raw (Join-Path $DataDir 'config\install-state.json') | ConvertFrom-Json }
function Get-Reg([string]$n) { (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\ClixSell' -Name $n -ErrorAction SilentlyContinue).$n }
function Get-Health { try { (Invoke-RestMethod -Uri "$Api/health" -TimeoutSec 5).status } catch { $null } }
function Wait-Health([int]$Seconds = 300) { for ($i = 0; $i -lt $Seconds; $i += 3) { if ((Get-Health) -eq 'UP') { return $true }; Start-Sleep -Seconds 3 }; $false }
function Get-LogLines { if (Test-Path -LiteralPath $UpdLog) { @(Get-Content -LiteralPath $UpdLog -Encoding UTF8) } else { @() } }
function Get-FeedLines { if (Test-Path -LiteralPath $FeedLog) { @(Get-Content -LiteralPath $FeedLog -Encoding UTF8) } else { @() } }
function Get-UpdaterXml { Get-Content -Raw -LiteralPath (Join-Path $AppDir 'service\ClixSellUpdater.xml') }

# Waits for the next check outcome the INSTALLED updater logs after line $Mark. Optionally polls the in-app update
# status API every second (what the Settings page shows) and returns every state it saw.
$OutcomeRx = '^\S+ (NO_UPDATE|REJECTED|DEFERRED|INSTALLED|ROLLED_BACK|ABORTED|FAILED_NEEDS_ATTENTION|BUSY|ERROR|POSTPONED): (.*)$'
function Wait-Outcome([int]$Mark, [int]$TimeoutSeconds = 900, [string[]]$Until = @(), [hashtable]$StatusHeaders) {
  $end = (Get-Date).AddSeconds($TimeoutSeconds)
  $seen = New-Object Collections.Generic.List[string]
  $maxBytes = 0L; $total = 0L
  $printed = $Mark
  while ((Get-Date) -lt $end) {
    if ($StatusHeaders) {
      try {
        $st = Invoke-RestMethod "$Api/system/update-status" -Headers $StatusHeaders -TimeoutSec 3
        if ($st.updater) {
          $s = "$($st.updater.state)"
          if ($seen.Count -eq 0 -or $seen[$seen.Count - 1] -ne $s) { $seen.Add($s) }
          if ($st.updater.PSObject.Properties['downloadedBytes'] -and $null -ne $st.updater.downloadedBytes) { $maxBytes = [Math]::Max($maxBytes, [long]$st.updater.downloadedBytes) }
          if ($st.updater.PSObject.Properties['totalBytes'] -and $null -ne $st.updater.totalBytes) { $total = [long]$st.updater.totalBytes }
        }
      } catch { if ($seen.Count -eq 0 -or $seen[$seen.Count - 1] -ne '(server not answering)') { $seen.Add('(server not answering)') } }
      Start-Sleep -Seconds 1
    } else { Start-Sleep -Seconds 3 }
    $lines = @(Get-LogLines)
    for ($i = $printed; $i -lt $lines.Count; $i++) { Write-Host "    updater: $($lines[$i])" }
    $printed = $lines.Count
    for ($i = $Mark; $i -lt $lines.Count; $i++) {
      # skip the start-up repair line a (re)started updater writes before its first check ('NO_UPDATE: nothing to repair')
      if ($lines[$i] -match $OutcomeRx -and $lines[$i] -notmatch 'nothing to repair') {
        $o = $Matches[1]
        if ($Until.Count -eq 0 -or $Until -contains $o) {
          return [pscustomobject]@{ Outcome = $o; Line = $lines[$i]; Index = $i; States = @($seen); MaxBytes = $maxBytes; TotalBytes = $total }
        }
      }
    }
  }
  throw "no updater outcome ($($Until -join '/')) within $TimeoutSeconds s"
}
function Wait-UpdaterRestarted([int]$Mark, [int]$Seconds = 300) {
  for ($k = 0; $k -lt $Seconds; $k += 5) {
    Start-Sleep -Seconds 5
    if (@(Get-LogLines | Select-Object -Skip $Mark | Where-Object { $_ -match 'ClixSell updater service started' }).Count -gt 0 -and (Get-Service ClixSellUpdater).Status -eq 'Running') { return $true }
  }
  $false
}

# ── the owner toolkit, run exactly as the owner would (Windows PowerShell 5.1) ─────────────────
function Invoke-Toolkit([string]$Script, [string[]]$ToolArgs) {
  $ErrorActionPreference = 'Continue'
  $out = @(& $Ps51 -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $Toolkit $Script) @ToolArgs 2>&1 | ForEach-Object { "$_" })
  $code = $LASTEXITCODE
  $out | ForEach-Object { Write-Host "    toolkit> $_" }
  [pscustomobject]@{ Code = $code; Text = ($out -join "`n") }
}
function Get-Inspect { (Invoke-Toolkit '1-Inspect-ClixSellUpdate.ps1' @('-Json')).Text | ConvertFrom-Json }

# ── REST helpers ────────────────────────────────────────────────────────────────────────────────
function Post([string]$Path, $Headers, $Body) { Invoke-RestMethod -Method Post "$Api$Path" -Headers $Headers -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Depth 10) }
function Login([string]$u, [string]$p) { (Invoke-RestMethod -Method Post "$Api/auth/login" -ContentType 'application/json' -Body (@{ username = $u; password = $p } | ConvertTo-Json)).token }
function Hdr([string]$token) { @{ Authorization = "Bearer $token" } }
function Get-Code([string]$Method, [string]$Path, $Headers, [string]$Body) {
  $p = @{ Method = $Method; Uri = "$Api$Path"; Headers = $Headers; SkipHttpErrorCheck = $true; TimeoutSec = 20 }
  if ($Body) { $p['Body'] = $Body; $p['ContentType'] = 'application/json' }
  $r = Invoke-WebRequest @p
  [pscustomobject]@{ Code = [int]$r.StatusCode; Content = "$($r.Content)" }
}
function Get-Ean13([string]$twelve) {
  $sum = 0
  for ($i = 0; $i -lt 12; $i++) { $d = [int][string]$twelve[$i]; if ($i % 2 -eq 0) { $sum += $d } else { $sum += 3 * $d } }
  $twelve + ((10 - ($sum % 10)) % 10)
}

# ── data comparison: every value that existed BEFORE must be identical AFTER (new fields are allowed) ──
function Compare-Subset($a, $b, [string]$Path, [Collections.Generic.List[string]]$Diffs) {
  if ($Diffs.Count -ge 25) { return }
  if ($null -eq $a) { if ($null -ne $b) { $Diffs.Add("${Path}: was null, now '$b'") }; return }
  if ($null -eq $b) { $Diffs.Add("${Path}: missing after the update"); return }
  if ($a -is [Collections.IDictionary]) {
    if (-not ($b -is [Collections.IDictionary])) { $Diffs.Add("${Path}: type changed"); return }
    foreach ($k in $a.Keys) { if ($b.Contains($k)) { Compare-Subset $a[$k] $b[$k] "$Path.$k" $Diffs } else { $Diffs.Add("$Path.${k}: missing after the update") } }
    return
  }
  if (($a -is [Collections.IList]) -and -not ($a -is [string])) {
    if (-not ($b -is [Collections.IList]) -or $a.Count -ne $b.Count) { $Diffs.Add("${Path}: list length $($a.Count) -> $(if ($b -is [Collections.IList]) { $b.Count } else { 'not a list' })"); return }
    for ($i = 0; $i -lt $a.Count; $i++) { Compare-Subset $a[$i] $b[$i] "$Path[$i]" $Diffs }
    return
  }
  if ("$a" -cne "$b") { $Diffs.Add("${Path}: '$a' -> '$b'") }
}
function Get-Json([string]$Path, $Headers) {
  $r = Invoke-WebRequest -Uri "$Api$Path" -Headers $Headers -TimeoutSec 30
  $r.Content | ConvertFrom-Json -AsHashtable -NoEnumerate
}

$Today = Get-Date
$From = $Today.AddDays(-7).ToString('yyyy-MM-dd')
$To = $Today.AddDays(1).ToString('yyyy-MM-dd')
function UState($us) { if ($us -and $us.updater) { "$($us.updater.state)" } else { '' } }
function Get-Snapshot {
  $snap = [ordered]@{}
  $sysH = Hdr (Login 'sysadmin' $script:SysPassword)
  $snap['stores'] = Get-Json '/admin/stores' $sysH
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
function Compare-Snapshots($Before, $After, [string]$When) {
  $diffs = New-Object Collections.Generic.List[string]
  foreach ($k in $Before.Keys) { Compare-Subset $Before[$k] $After[$k] $k $diffs }
  Check ($diffs.Count -eq 0) "$When : every store, account, product, supplier, sale/invoice (items, totals, payment, returned quantities), suspended invoice, inventory and sales summary value is unchanged ($(@($Before.Keys).Count) API views compared)$(if ($diffs.Count) { ': ' + ($diffs -join ' | ') })"
}
function Test-AllLogins([string]$When) {
  $bad = @()
  foreach ($u in @('sysadmin') + @($script:Pw.Keys)) {
    $p = if ($u -eq 'sysadmin') { $script:SysPassword } else { $script:Pw[$u] }
    try { if (-not (Login $u $p)) { $bad += $u } } catch { $bad += $u }
  }
  Check ($bad.Count -eq 0) "$When : all $(1 + @($script:Pw.Keys).Count) accounts log in with their existing passwords$(if ($bad.Count) { ' (failed: ' + ($bad -join ', ') + ')' })"
}

# ── desktop app start + screenshot ─────────────────────────────────────────────────────────────
function Test-AppStarts([string]$Label) {
  $exe = Join-Path $AppDir 'current\app\ClixSellPOS.exe'
  if (-not (Test-Path -LiteralPath $exe)) { Check $false "desktop app present ($Label)"; return }
  $p = Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -PassThru
  Start-Sleep -Seconds 30
  $p.Refresh()
  $running = -not $p.HasExited
  $window = $running -and ($p.MainWindowHandle -ne [IntPtr]::Zero)
  try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap($screen.Width, $screen.Height)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($screen.Location, [System.Drawing.Point]::Empty, $screen.Size)
    $shot = Join-Path $WorkDir "app-$Label.png"
    $bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    Note "screenshot: $(Split-Path -Leaf $shot)"
  } catch { Note "screenshot not possible on this runner: $($_.Exception.Message)" }
  Check $running "desktop app ($Label, $(Get-CurrentDir)) starts and keeps running for 30 s$(if ($window) { ' with a window' } else { '' })"
  if ($running) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
}

# ── a broken release one build above NEW (TEST only; for tamper / rollback) ────────────────
function New-BrokenVariant {
  $dir = Join-Path $WorkDir 'variant-broken'
  Expand-Archive -LiteralPath $NewReleaseZip -DestinationPath $dir
  $info = Get-Content -Raw (Join-Path $dir 'release.json') | ConvertFrom-Json
  $vp = "$($info.version)".Split('.'); $vp[2] = [string]([int]$vp[2] + 1)
  $info.version = ($vp -join '.'); $info.build = [int]$info.build + 1; $info.sourceCommit = 'e2e0000000000000000000000000000000000003'
  $script:BrokenLabel = "$($info.version) build $($info.build)"
  Write-Utf8 (Join-Path $dir 'release.json') ($info | ConvertTo-Json -Depth 10)
  Write-Utf8 (Join-Path $dir 'server\clixsell-backend.jar') 'E2E TEST: deliberately broken server (not a jar)'
  $root = (Resolve-Path -LiteralPath $dir).Path.TrimEnd('\') + '\'
  $lines = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force | Sort-Object FullName | ForEach-Object {
    $rel = $_.FullName.Substring($root.Length).Replace('\', '/')
    if ($rel -ne 'SHA256SUMS') { "$(Sha $_.FullName)  $rel" }
  })
  Write-Utf8 (Join-Path $dir 'SHA256SUMS') (($lines -join "`n") + "`n")
  $zip = Join-Path $WorkDir "ClixSell-Release-$($info.version)-e2e0000.zip"
  Compress-Archive -Path (Join-Path $dir '*') -DestinationPath $zip -CompressionLevel Fastest
  Remove-Item -Recurse -Force -LiteralPath $dir
  $zip
}

function Show-Diagnostics {
  Write-Host '----- diagnostics -----'
  Get-CimInstance Win32_Service -Filter "Name like 'ClixSell%'" | Format-Table Name, State, StartName -AutoSize | Out-Host
  foreach ($f in @($UpdLog, $FeedLog) + @(Get-ChildItem (Join-Path $DataDir 'logs') -Filter 'setup-*.log' -ErrorAction SilentlyContinue | ForEach-Object FullName)) {
    if ($f -and (Test-Path -LiteralPath $f)) { Write-Host "== $f"; Get-Content -LiteralPath $f -Tail 60 | Out-Host }
  }
}

try {
  # ═══ 0. inputs and the toolkit itself ═══
  foreach ($f in Get-ChildItem -LiteralPath $Toolkit -Filter '*.ps1') {
    $cmd = "`$e = `$null; [void][Management.Automation.Language.Parser]::ParseFile('$($f.FullName)', [ref]`$null, [ref]`$e); `$e | ForEach-Object { 'line ' + `$_.Extent.StartLineNumber + ': ' + `$_.Message }"
    $errs = @(& $Ps51 -NoProfile -NonInteractive -Command $cmd)
    Must ($errs.Count -eq 0) "toolkit $($f.Name) parses in Windows PowerShell 5.1$(if ($errs.Count) { ': ' + ($errs -join ' | ') })"
  }
  $toolkitText = (Get-ChildItem -LiteralPath $Toolkit -File | ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName }) -join "`n"
  Check ($toolkitText -notmatch '-----BEGIN|AIza[0-9A-Za-z_-]{20,}|password\s*=\s*[''"][^''"]+[''"]') 'toolkit contains no key material, API key or embedded password'

  $oldSha = Sha $OldInstaller
  Must ($oldSha -eq $ExpectedOldInstallerSha256) "OLD installer is the delivered $OldLabel TEST BUILD (SHA-256 $oldSha)"
  $tmp = Join-Path $WorkDir 'rj'
  New-Item -ItemType Directory -Path $tmp -Force | Out-Null
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  function Read-ReleaseJson([string]$Zip) {
    $z = [IO.Compression.ZipFile]::OpenRead($Zip)
    try { $e = $z.Entries | Where-Object { $_.FullName -eq 'release.json' } | Select-Object -First 1; $r = New-Object IO.StreamReader($e.Open()); try { $r.ReadToEnd() | ConvertFrom-Json } finally { $r.Dispose() } } finally { $z.Dispose() }
  }
  $Old = Read-ReleaseJson $OldReleaseZip
  $New = Read-ReleaseJson $NewReleaseZip
  $OldDir = "$($Old.version)-$("$($Old.sourceCommit)".Substring(0, 7))"
  $NewDir = "$($New.version)-$("$($New.sourceCommit)".Substring(0, 7))"
  Note "OLD release: $OldDir build $($Old.build) schema $($Old.schemaLatest) commit $($Old.sourceCommit)"
  Note "NEW release: $NewDir build $($New.build) schema $($New.schemaLatest) commit $($New.sourceCommit)"
  Must ("$($Old.sourceCommit)" -eq $ExpectedOldCommit) "OLD release package is from commit $OldLabel"
  Must ([int]$New.build -gt [int]$Old.build) "NEW build $($New.build) is higher than OLD build $($Old.build) (anti-downgrade allows it)"
  $Migrates = $ExpectedNewSchema -gt $ExpectedOldSchema
  Must ("$($Old.schemaLatest)" -eq "V$ExpectedOldSchema" -and "$($New.schemaLatest)" -eq "V$ExpectedNewSchema") "release schemas: OLD $($Old.schemaLatest), NEW $($New.schemaLatest) (expected V$ExpectedOldSchema -> V$ExpectedNewSchema$(if ($Migrates) { ': this update runs a database migration' } else { ': no migration' }))"

  # ═══ 1. OLD installed like the owner's computer: store server, production configuration ═══
  $script:SysPassword = 'E2e-Sys-Admin-' + (Get-Random -Minimum 100000 -Maximum 999999)
  $pwf = Join-Path $WorkDir 'admin-password.txt'
  Write-Utf8 $pwf $script:SysPassword
  $log = Join-Path $WorkDir 'setup-old.log'
  $p = Start-Process -FilePath $OldInstaller -PassThru -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"", '/MODE=server', "/ADMINPASSWORDFILE=`"$pwf`"")
  if (-not $p.WaitForExit(20 * 60 * 1000)) { throw 'OLD setup did not finish in 20 minutes' }
  Remove-Item -LiteralPath $pwf -ErrorAction SilentlyContinue
  Must ($p.ExitCode -eq 0) "OLD ClixSell_Setup.exe installed the store server (exit $($p.ExitCode)), no update settings (production, like a double-clicked setup)"
  Must (Wait-Health) 'OLD store server healthy'
  Must ((Get-CurrentDir) -eq $OldDir) "current -> $OldDir"
  Check ((Get-Service ClixSellServer).Status -eq 'Running' -and (Get-Service ClixSellUpdater).Status -eq 'Running') 'ClixSellServer and ClixSellUpdater services running'
  Check ([int](Get-Reg 'Build') -eq [int]$Old.build) "registry Build $(Get-Reg 'Build')"
  Test-AppStarts 'old'

  # ═══ 2. demonstration data (2 stores, 6 accounts, 70 products, suppliers, sales, returns, suspended) ═══
  $sysH = Hdr (Login 'sysadmin' $script:SysPassword)
  $script:Pw = [ordered]@{}
  $script:Stores = @()
  $bc = 0
  foreach ($n in 1, 2) {
    $store = Post '/admin/stores' $sysH @{ name = "Demo Store $n"; address = "Demo street $n" }
    $admin = "demo$n.admin"; $script:Pw[$admin] = "Demo-Admin-Pass-$n"
    Post "/admin/stores/$($store.storeId)/admins" $sysH @{ username = $admin; fullName = "Demo Admin $n"; password = $script:Pw[$admin] } | Out-Null
    $AH = Hdr (Login $admin $script:Pw[$admin])
    $cashiers = @()
    foreach ($c in 1, 2) {
      $u = "demo$n.cashier$c"; $script:Pw[$u] = "Demo-Cashier-Pass-$n$c"
      Post '/store/cashiers' $AH @{ username = $u; fullName = "Demo Cashier $n$c"; password = $script:Pw[$u] } | Out-Null
      $cashiers += $u
    }
    $suppliers = @()
    foreach ($s in 1, 2) { $suppliers += (Post '/suppliers' $AH @{ name = "Demo Supplier $n$s"; whatsappNumber = "+970 59 900 00$n$s" }).name }
    $products = @()
    for ($i = 1; $i -le 35; $i++) {
      $bc++
      $code = Get-Ean13 ('729000' + $bc.ToString('000000'))
      $products += (Post '/products' $AH @{ name = "Demo Product $n-$i"; barcode = $code; category = 'other'; sellingPrice = [math]::Round(2 + $i * 0.75, 2)
          costPrice = [math]::Round(1 + $i * 0.5, 2); quantity = 100; minStock = 2; supplierName = $suppliers[$i % 2] }).productId
    }
    $CH = Hdr (Login $cashiers[0] $script:Pw[$cashiers[0]])
    $drawer = Post '/drawers' $AH @{ name = "Demo Till $n" }
    $shift = Post '/shifts' $CH @{ drawerId = $drawer.drawerId; openingCash = 100 }
    $sales = @()
    for ($k = 0; $k -lt 5; $k++) {
      $items = @(@{ productId = $products[$k]; quantity = 2 }, @{ productId = $products[10 + $k]; quantity = 1 })
      if ($k -lt 3) { $sale = Post '/sales' $CH @{ items = $items; paymentMethod = 'CASH'; cashReceived = 200 } }
      else { $sale = Post '/sales' $CH @{ items = $items; paymentMethod = 'CARD' } }
      $sales += $sale.saleId
    }
    $first = Invoke-RestMethod "$Api/sales/$($sales[0])" -Headers $CH
    Post '/returns' $CH @{ saleId = $sales[0]; saleItemId = $first.items[0].saleItemId; quantity = 1; reason = 'Damaged'; requestKey = [guid]::NewGuid().ToString() } | Out-Null
    $card = Invoke-RestMethod "$Api/sales/$($sales[3])" -Headers $CH
    Post '/returns' $CH @{ saleId = $sales[3]; saleItemId = $card.items[1].saleItemId; quantity = 1; reason = 'Wrong item'; requestKey = [guid]::NewGuid().ToString() } | Out-Null
    foreach ($q in 1, 2) { Post '/sales/suspended' $CH @{ items = @(@{ productId = $products[20 + $q]; quantity = $q }) } | Out-Null }
    $script:Stores += [pscustomobject]@{ Index = $n; StoreId = $store.storeId; Admin = $admin; Cashier = $cashiers[0]; Products = $products; Sales = $sales; ShiftId = $shift.shiftId }
  }
  Pass "demonstration data: 2 stores, $(@($script:Pw.Keys).Count) store accounts (+ sysadmin), 70 products, 4 suppliers, 10 sales (6 cash, 4 card), 4 returns, 4 suspended invoices"
  # store 2 closes its shift; store 1 keeps its shift OPEN (a cashier still working)
  function Close-Shift($st) {
    $CH = Hdr (Login $st.Cashier $script:Pw[$st.Cashier])
    $cur = (Invoke-RestMethod "$Api/shifts/current" -Headers $CH).shift
    Post "/shifts/$($cur.shiftId)/close" $CH @{ countedCash = $cur.expectedCash; note = 'demo close'; version = $cur.version } | Out-Null
  }
  Close-Shift $script:Stores[1]
  $ready = Invoke-RestMethod "$Api/system/update-readiness"
  Check ([int]$ready.schemaVersion -eq $ExpectedOldSchema) "OLD database schema V$($ready.schemaVersion)"
  $sh1 = Hdr (Login $script:Stores[0].Admin $script:Pw[$script:Stores[0].Admin])
  $aiOld = Get-Code 'GET' '/ai/status' $sh1
  $usOld = Get-Code 'GET' '/system/update-status' $sh1
  if ($OldHasUpdateFeatures) {
    Check ($aiOld.Code -eq 200) "OLD version already has the Gemini status endpoint (HTTP $($aiOld.Code))"
    Check ($usOld.Code -eq 200) "OLD version already has the in-app update status (HTTP $($usOld.Code))"
  } else {
    Note "OLD /api/ai/status -> HTTP $($aiOld.Code) (Gemini endpoints do not exist in the old version)"
    Check ($aiOld.Code -eq 404) 'OLD version has no Gemini endpoint (HTTP 404)'
    Check ($usOld.Code -eq 404) "OLD version has no in-app update status (HTTP $($usOld.Code))"
  }
  $prOld = Get-Code 'GET' '/product-requests/status' $sh1
  Check ($prOld.Code -eq 404) "OLD version has no product requests (HTTP $($prOld.Code))"

  # ═══ 3. production installation: updates DISABLED, nothing requested ═══
  $i = Get-Inspect
  Check (-not $i.UpdatesEnabled -and $i.Environment -eq 'production' -and -not $i.UpdaterConfigFile) "toolkit inspect: production, no updater.json, updates DISABLED (environment $($i.Environment), enabled $($i.UpdatesEnabled))"
  # the updater logs this at its first scheduled check, after its start-up delay (default 300 s), so wait for it
  $disDeadline = (Get-Date).AddSeconds(420); $disabled = @()
  while ((Get-Date) -lt $disDeadline) {
    $disabled = @(Get-LogLines | Where-Object { $_ -match 'automatic updates are DISABLED' })
    if ($disabled.Count -ge 1) { break }
    Start-Sleep -Seconds 10
  }
  Check ($disabled.Count -ge 1) 'OLD updater log: "automatic updates are DISABLED ... (no request made)" at its first check after the start-up delay (why the owner receives nothing)'
  $r = Invoke-Toolkit '2-Test-ClixSellUpdateReadiness.ps1' @()
  Check ($r.Code -eq 3 -and $r.Text -match 'OPEN_SHIFTS') "toolkit readiness: not safe while a shift is open (exit $($r.Code))"

  # ═══ 4. owner toolkit: private TEST feed (key, manifest, signature, full package verification) ═══
  $r = Invoke-Toolkit '3-New-ClixSellDemoUpdateFeed.ps1' @('-ReleaseZip', $NewReleaseZip, '-DemoDir', $DemoDir, '-Sequence', '1', '-Port', "$FeedPort")
  Must ($r.Code -eq 0) "toolkit created the TEST key, signed manifest and verified the NEW package with the INSTALLED updater (exit $($r.Code))"
  $feedFiles = @(Get-ChildItem -LiteralPath (Join-Path $DemoDir 'feed') -File | ForEach-Object Name)
  Check ($feedFiles.Count -eq 3 -and -not ($feedFiles | Where-Object { $_ -like '*.key' })) "feed holds only package + manifest + signature ($($feedFiles -join ', '))"
  $man = Get-Content -Raw (Join-Path $DemoDir 'feed\clixsell-manifest.json') | ConvertFrom-Json
  Check ($man.environment -eq 'test' -and $man.channel -eq 'test' -and [int]$man.build -eq [int]$New.build -and "$($man.package.url)" -like "http://127.0.0.1:$FeedPort/*") "manifest: environment test, channel test, build $($man.build), loopback URL"
  $r = Invoke-Toolkit '3-New-ClixSellDemoUpdateFeed.ps1' @('-ReleaseZip', $OldReleaseZip, '-DemoDir', (Join-Path $WorkDir 'refused-feed'), '-Sequence', '1')
  Check ($r.Code -eq 3 -and $r.Text -match 'anti-downgrade') "toolkit refuses to publish a release that is not newer than the installed one (exit $($r.Code))"
  $shaDir = Join-Path $WorkDir 'sha-feed'
  $r = Invoke-Toolkit '3-New-ClixSellDemoUpdateFeed.ps1' @('-ReleaseZip', $NewReleaseZip, '-DemoDir', $shaDir, '-Sequence', '1', '-ExpectedSha256', ('0' * 64))
  Check ($r.Code -eq 2 -and -not (Test-Path -LiteralPath (Join-Path $shaDir 'feed\clixsell-manifest.json.sig'))) "toolkit refuses a package whose SHA-256 is not the published one, before signing anything (exit $($r.Code))"
  $r = Invoke-Toolkit '3-New-ClixSellDemoUpdateFeed.ps1' @('-ReleaseZip', $NewReleaseZip, '-DemoDir', $DemoDir, '-Sequence', '1', '-Port', "$FeedPort", '-ExpectedSha256', (Sha $NewReleaseZip))
  Must ($r.Code -eq 0 -and $r.Text -match 'SHA-256 matches') 'feed prepared again for the real update with the published SHA-256 checked (same key kept)'
  $keyFile = Join-Path $DemoDir 'keys\test-release.key'
  $aclIds = @((Get-Acl -LiteralPath $keyFile).Access | ForEach-Object { "$($_.IdentityReference)" })
  Check (-not ($aclIds | Where-Object { $_ -match 'Users$|Everyone|Authenticated Users' })) "TEST private key readable only by its owner/SYSTEM/Administrators ($($aclIds -join ', '))"

  # ═══ 5. one-time enable: refused while a shift is open, then done by same-version setup ═══
  $r = Invoke-Toolkit '4-Enable-ClixSellTestUpdates.ps1' @('-Method', 'Setup', '-Installer', $OldInstaller, '-InstallerSha256', $ExpectedOldInstallerSha256, '-DemoDir', $DemoDir, '-Port', "$FeedPort", '-Confirm', 'YES')
  Check ($r.Code -eq 3) "enable via setup REFUSED while store 1 has an open cash shift (exit $($r.Code)); nothing changed"
  Check (-not (Test-Path -LiteralPath (Join-Path $DataDir 'config\updater.json'))) 'still production after the refusal (no updater.json)'
  Must (Wait-Health) 'store server healthy after the refused setup'
  $r = Invoke-Toolkit '4-Enable-ClixSellTestUpdates.ps1' @('-Method', 'Setup', '-Installer', (Join-Path $WorkDir 'missing.exe'), '-InstallerSha256', $ExpectedOldInstallerSha256, '-DemoDir', $DemoDir, '-Confirm', 'YES')
  Check ($r.Code -eq 2) 'enable refuses without the right installer file'
  Close-Shift $script:Stores[0]
  Note 'store 1 closed its shift; waiting 70 s (setup refuses within 1 minute of a sale or shift change)'
  Start-Sleep -Seconds 70
  $mark = @(Get-LogLines).Count
  $r = Invoke-Toolkit '4-Enable-ClixSellTestUpdates.ps1' @('-Method', 'Setup', '-Installer', $OldInstaller, '-InstallerSha256', $ExpectedOldInstallerSha256, '-DemoDir', $DemoDir, '-Port', "$FeedPort", '-Confirm', 'YES')
  Must ($r.Code -eq 0) "TEST updates enabled by re-running the SAME $OldLabel setup (repair) with /UPDATECONFIG /UPDATETRUST (exit $($r.Code))"
  Must (Wait-Health) 'store server healthy after the same-version setup'
  Check ((Get-CurrentDir) -eq $OldDir) "still $OldDir (same-version setup installs nothing new)"
  $i = Get-Inspect
  Check ($i.UpdatesEnabled -and $i.Environment -eq 'test' -and $i.TestKeyCount -eq 1 -and "$($i.FeedUrl)" -eq "http://127.0.0.1:$FeedPort/") "inspect: TEST updates enabled, 1 TEST key, loopback feed"
  $o = Wait-Outcome $mark 600
  Check ($o.Outcome -ne 'INSTALLED' -and (Get-CurrentDir) -eq $OldDir) "feed not running yet: the updater finds nothing ($($o.Outcome)) and installs nothing"

  # ═══ 6. snapshot of the demonstration data (after the last change) ═══
  $Before = Get-Snapshot
  Test-AllLogins 'before the update'

  # ═══ 7. the update gate: an open shift defers the update ═══
  $st1 = $script:Stores[0]
  $CH1 = Hdr (Login $st1.Cashier $script:Pw[$st1.Cashier])
  $drawerList = Invoke-RestMethod "$Api/drawers" -Headers (Hdr (Login $st1.Admin $script:Pw[$st1.Admin]))
  $drawers = @($drawerList | ForEach-Object { $_ })
  $open = Post '/shifts' $CH1 @{ drawerId = $drawers[0].drawerId; openingCash = 50 }
  $r = Invoke-Toolkit '5-Start-ClixSellDemoFeed.ps1' @('-DemoDir', $DemoDir, '-Port', "$FeedPort")
  Must ($r.Code -eq 0) 'toolkit started the loopback feed (127.0.0.1 only, no administrator, no firewall rule)'
  $mark = @(Get-LogLines).Count
  Restart-Service -Name ClixSellUpdater
  $o = Wait-Outcome $mark 300
  Check ($o.Outcome -eq 'DEFERRED' -and $o.Line -match 'OPEN_SHIFTS') "update DEFERRED while a cash shift is open ($($o.Line))"
  Check ((Get-CurrentDir) -eq $OldDir) 'nothing installed while the shift was open'
  Check (@(Get-LogLines | Select-Object -Skip $mark | Where-Object { $_ -match "update available: $([regex]::Escape($OldDir)) -> $([regex]::Escape($NewDir))" }).Count -ge 1) "update detected: $OldDir -> $NewDir"
  $cur = (Invoke-RestMethod "$Api/shifts/current" -Headers $CH1).shift
  Post "/shifts/$($cur.shiftId)/close" $CH1 @{ countedCash = $cur.expectedCash; note = 'demo close'; version = $cur.version } | Out-Null
  Note 'shift closed; the updater retries by itself every 5 minutes and installs once the store has been idle for the REAL 10-minute quiet period'

  # ═══ 8. the real automatic update ═══
  $mark2 = @(Get-LogLines).Count
  $feedMark = @(Get-FeedLines).Count
  $o = Wait-Outcome $mark2 1800 @('INSTALLED', 'ROLLED_BACK', 'REJECTED', 'FAILED_NEEDS_ATTENTION', 'ABORTED', 'ERROR')
  $deferrals = @(Get-LogLines | Select-Object -Skip $mark2 | Where-Object { $_ -match '^\S+ DEFERRED: ' })
  Note "deferrals while waiting for the quiet period: $($deferrals.Count) ($(($deferrals | ForEach-Object { ($_ -split ': ', 2)[1] }) -join ' / '))"
  Must ($o.Outcome -eq 'INSTALLED') "AUTOMATIC UPDATE INSTALLED by the old updater service: $($o.Line)"
  $restartMark = $o.Index
  Check (Wait-UpdaterRestarted $restartMark) 'updater service restarted itself on the NEW updater (exit 75 -> Windows service recovery)'
  Must (Wait-Health) 'NEW store server healthy'
  $upd = @(Get-LogLines | Select-Object -Skip $mark2)
  Check (@($upd | Where-Object { $_ -match "downloaded and verified $([regex]::Escape($NewDir))" }).Count -ge 1) 'manifest signature (Ed25519), package SHA-256 and every file in SHA256SUMS verified ("downloaded and verified")'
  $fl = @(Get-FeedLines | Select-Object -Skip $feedMark)
  $pkgLeaf = Split-Path -Leaf $NewReleaseZip
  $full = (Get-Item -LiteralPath $NewReleaseZip).Length
  $pkgRx = "GET /$([regex]::Escape($pkgLeaf)) -> 200 \($full of $full bytes"
  $pkgGets = @(Get-FeedLines | Where-Object { $_ -match $pkgRx })
  Check ($pkgGets.Count -ge 1) "package downloaded completely from the loopback feed ($full bytes; $(@($fl).Count) feed requests during the update)"
  Check ((Get-CurrentDir) -eq $NewDir) "current -> $NewDir"
  Check ([int](Get-Reg 'Build') -eq [int]$New.build -and "$(Get-Reg 'Version')" -eq "$($New.version)") "registry: version $(Get-Reg 'Version') build $(Get-Reg 'Build')"
  $compat = Invoke-RestMethod "$Api/system/compatibility"
  Check ([int]$compat.build -eq [int]$New.build) "running server reports build $($compat.build)"
  $state = Get-InstallState
  Check ("$($state.updatedBy)" -eq 'clixsell-updater' -and "$($state.previousVersionDir)" -eq $OldDir -and [int]$state.build -eq [int]$New.build) "install-state: updated by the automatic updater from $($state.previousVersionDir)"
  $x = Get-UpdaterXml
  Check ($x -match [regex]::Escape("\versions\$NewDir\updater\clixsell-updater.jar")) "updater service now runs the NEW updater (versions\$NewDir)"
  $ready = Invoke-RestMethod "$Api/system/update-readiness"
  Check ([int]$ready.schemaVersion -eq $ExpectedNewSchema) "database schema V$($ready.schemaVersion) after the update (expected V$ExpectedNewSchema)"
  $bk = @(Get-ChildItem (Join-Path $DataDir 'backups') -Directory -Filter "update-$OldDir-to-$NewDir-*")
  Check ($bk.Count -eq 1) "pre-update backup folder $(if ($bk.Count) { $bk[0].Name })"
  if ($bk.Count) {
    $rec = Get-Content -Raw (Join-Path $bk[0].FullName 'BACKUP.json') | ConvertFrom-Json
    $ok = $true
    foreach ($pp in $rec.sha256.PSObject.Properties) { if ((Sha (Join-Path $bk[0].FullName $pp.Name)) -ne $pp.Value) { $ok = $false } }
    Check ($ok -and "$($rec.integrityCheck)" -match "integrity ok, schema V$ExpectedOldSchema\b") "backup copy matches its SHA-256 and passed the integrity check ($($rec.integrityCheck))"
    if ($Migrates) {
      # recovery path: the pre-update V10 backup must still be readable by the OLD program, which stays installed in
      # versions\$OldDir. Checked on a temporary COPY with the OLD runtime and OLD server's read-only db-check.
      $dbName = @($rec.sha256.PSObject.Properties | ForEach-Object Name | Where-Object { $_ -like '*.db' }) | Select-Object -First 1
      $oldJava = Join-Path $AppDir "versions\$OldDir\runtime\bin\java.exe"
      $oldJar = Join-Path $AppDir "versions\$OldDir\server\clixsell-backend.jar"
      if ($dbName -and (Test-Path -LiteralPath $oldJava) -and (Test-Path -LiteralPath $oldJar)) {
        $tmpDb = Join-Path $WorkDir 'old-binary-check'
        New-Item -ItemType Directory -Path $tmpDb -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $bk[0].FullName $dbName) -Destination (Join-Path $tmpDb $dbName)
        $ErrorActionPreference = 'Continue'
        $out = @(& $oldJava "-Dorg.sqlite.tmpdir=$tmpDb" -jar $oldJar db-check --database (Join-Path $tmpDb $dbName) 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        $last = ($out | Where-Object { $_ -match 'schema V' } | Select-Object -Last 1)
        Check ($code -eq 0 -and "$last" -match "schema V$ExpectedOldSchema\b") "the OLD program ($OldDir) reads the pre-update V$ExpectedOldSchema backup: db-check exit $code ($last)"
        Remove-Item -Recurse -Force -LiteralPath $tmpDb -ErrorAction SilentlyContinue
      } else { Check $false "OLD program kept for recovery (versions\$OldDir runtime + server) and backup database present ($dbName)" }
    }
  }
  if ($Migrates) {
    $mb = @(Get-ChildItem -LiteralPath $DataDir -Recurse -File -Filter "clixsell-backup-before-v$ExpectedNewSchema-*" -ErrorAction SilentlyContinue)
    Check ($mb.Count -ge 1) "the V$ExpectedNewSchema migration wrote and checked its own backup before changing anything ($(if ($mb.Count) { $mb[0].Name } else { 'none found' }))"
  }
  $r = Invoke-Toolkit 'Test-ClixSellAfterUpdate.ps1' @('-ExpectedBuild', "$($New.build)", '-ExpectedCommit', "$($New.sourceCommit)")
  Check ($r.Code -eq 0) "toolkit after-update check passed (version, registry, health, backup SHA-256, db-check on a temporary copy) (exit $($r.Code))"

  # ═══ 9. data preserved ═══
  Test-AllLogins 'after the update'
  $After = Get-Snapshot
  Compare-Snapshots $Before $After 'after the update'
  $sh1 = Hdr (Login $script:Stores[0].Admin $script:Pw[$script:Stores[0].Admin])
  $ai = Get-Code 'GET' '/ai/status' $sh1
  Check ($ai.Code -eq 200 -and $ai.Content -match '"state"\s*:\s*"NOT_CONFIGURED"') "NEW Gemini endpoint present: /api/ai/status -> $($ai.Code) $($ai.Content)"
  if ($ExpectedNewSchema -ge 11) {
    $pr = Get-Code 'GET' '/product-requests/status' $sh1
    Check ($pr.Code -eq 200 -and $pr.Content -match '"enabled"\s*:\s*false') "product requests exist but are OFF by default after the update: /api/product-requests/status -> $($pr.Code) $($pr.Content)"
    # the refused submit is a POST and every POST restarts the updater's quiet period, so it is checked in section 12
  }
  $us = Invoke-RestMethod "$Api/system/update-status" -Headers $sh1
  Check ([int]$us.running.build -eq [int]$New.build -and "$($us.installation.updatedBy)" -eq 'clixsell-updater') "in-app update status: running build $($us.running.build), installed by the updater from $($us.installation.previousVersionDir)"
  $cashierCode = (Get-Code 'GET' '/system/update-status' (Hdr (Login $script:Stores[0].Cashier $script:Pw[$script:Stores[0].Cashier]))).Code
  Check ($cashierCode -eq 403) "a cashier cannot see or control updates (HTTP $cashierCode)"
  $deadline = (Get-Date).AddSeconds(180)
  do { Start-Sleep -Seconds 5; $us = Invoke-RestMethod "$Api/system/update-status" -Headers $sh1 } while ((UState $us) -ne 'UP_TO_DATE' -and (Get-Date) -lt $deadline)
  Check ($us.updater -and (UState $us) -eq 'UP_TO_DATE' -and $us.updater.live) "the NEW updater reports to the app: $(if ($us.updater) { "$($us.updater.state), live $($us.updater.live)" } else { 'no report' })"
  $r = Invoke-Toolkit '2-Test-ClixSellUpdateReadiness.ps1' @()
  Check ($r.Code -eq 0) "toolkit readiness after the update: idle, safe (exit $($r.Code))"
  $r = Invoke-Toolkit 'Watch-ClixSellUpdate.ps1' @('-DemoDir', $DemoDir, '-Minutes', '1', '-EverySeconds', '10')
  Check ($r.Code -eq 0 -and $r.Text -match [regex]::Escape($NewDir)) 'toolkit watch shows the installed version and the log'

  # ═══ 10. recovery: tampered package, downgrade, postpone, check now -> broken release -> rollback ═══
  $broken = New-BrokenVariant
  $r = Invoke-Toolkit '3-New-ClixSellDemoUpdateFeed.ps1' @('-ReleaseZip', $broken, '-DemoDir', $DemoDir, '-Sequence', '2', '-Port', "$FeedPort")
  Must ($r.Code -eq 0) "feed: broken $script:BrokenLabel TEST release signed (sequence 2)"
  $feedZip = Join-Path $DemoDir "feed\$(Split-Path -Leaf $broken)"
  $fs = [IO.File]::Open($feedZip, 'Open', 'ReadWrite')
  try { [void]$fs.Seek([long]($fs.Length / 2), 'Begin'); $bt = $fs.ReadByte(); [void]$fs.Seek(-1, 'Current'); $fs.WriteByte(($bt -bxor 0xFF)) } finally { $fs.Dispose() }
  $mark = @(Get-LogLines).Count
  Restart-Service -Name ClixSellUpdater
  $o = Wait-Outcome $mark 900
  Check ($o.Outcome -eq 'REJECTED' -and (Get-CurrentDir) -eq $NewDir) "TAMPERED package (one byte changed after signing) REJECTED, nothing installed: $($o.Line)"

  $rj = Join-Path $WorkDir 'old-release.json'
  $tz = Join-Path $WorkDir 'oldrj'; Expand-Archive -LiteralPath $OldReleaseZip -DestinationPath $tz -Force
  Copy-Item (Join-Path $tz 'release.json') $rj; Remove-Item -Recurse -Force $tz
  Get-ChildItem -LiteralPath (Join-Path $DemoDir 'feed') -File | Remove-Item -Force
  Copy-Item -LiteralPath $OldReleaseZip -Destination (Join-Path $DemoDir 'feed')
  $jv = Join-Path $AppDir "versions\$NewDir\runtime\bin\java.exe"; $jr = Join-Path $AppDir "versions\$NewDir\updater\clixsell-updater.jar"
  $mf = Join-Path $DemoDir 'feed\clixsell-manifest.json'
  & $jv -jar $jr manifest --release-json $rj --package $OldReleaseZip --url "http://127.0.0.1:$FeedPort/$(Split-Path -Leaf $OldReleaseZip)" --environment test --channel test --sequence 3 --valid-days 2 --out $mf | Out-Host
  & $jv -jar $jr sign --key (Join-Path $DemoDir 'keys\test-release.key') --trust (Join-Path $DemoDir 'keys\test-trust.json') --manifest $mf | Out-Host
  Must ($LASTEXITCODE -eq 0) 'OLD release re-signed with the trusted TEST key (sequence 3) - an attacker-style downgrade attempt'
  $mark = @(Get-LogLines).Count
  Restart-Service -Name ClixSellUpdater
  $o = Wait-Outcome $mark 600
  Check ($o.Outcome -eq 'REJECTED' -and $o.Line -match 'not newer' -and (Get-CurrentDir) -eq $NewDir) "DOWNGRADE to the old build REJECTED even with a valid signature: $($o.Line)"

  $r = Invoke-Toolkit '3-New-ClixSellDemoUpdateFeed.ps1' @('-ReleaseZip', $broken, '-DemoDir', $DemoDir, '-Sequence', '4', '-Port', "$FeedPort")
  Must ($r.Code -eq 0) "feed: broken $script:BrokenLabel TEST release signed again, untampered (sequence 4)"
  $pp = Get-Code 'POST' '/system/update-status/postpone' $sh1 '{"hours":1}'
  Check ($pp.Code -eq 200) "store administrator postponed automatic updates for 1 hour in the app (HTTP $($pp.Code))"
  $feedMark = @(Get-FeedLines).Count
  $mark = @(Get-LogLines).Count
  Restart-Service -Name ClixSellUpdater
  $o = Wait-Outcome $mark 300
  Check ($o.Outcome -eq 'POSTPONED') "updater respects the postponement: $($o.Line)"
  Check (@(Get-FeedLines | Select-Object -Skip $feedMark | Where-Object { $_ -match 'GET /clixsell-manifest.json' }).Count -eq 0) 'no feed request while postponed'
  $deadline = (Get-Date).AddSeconds(20)   # the updater reports its state to the server just after logging it
  do { $us = Invoke-RestMethod "$Api/system/update-status" -Headers $sh1; if ((UState $us) -eq 'POSTPONED') { break }; Start-Sleep -Seconds 2 } while ((Get-Date) -lt $deadline)
  Check ((UState $us) -eq 'POSTPONED') "app shows POSTPONED (state $(UState $us))"

  $mark = @(Get-LogLines).Count
  $cn = Get-Code 'POST' '/system/update-status/check' $sh1 '{}'
  Check ($cn.Code -eq 202) "store administrator pressed ""Check for updates"" (HTTP $($cn.Code); clears the postponement)"
  $o = Wait-Outcome $mark 2400 @('INSTALLED', 'ROLLED_BACK', 'REJECTED', 'FAILED_NEEDS_ATTENTION', 'ABORTED', 'DEFERRED', 'ERROR') $sh1
  Note "states seen in the app during the check: $($o.States -join ' -> '); max downloaded $($o.MaxBytes) of $($o.TotalBytes) bytes"
  Check (@(Get-LogLines | Select-Object -Skip $mark | Where-Object { $_ -match 'check requested by a store administrator in the app' }).Count -ge 1) 'the updater picked up "Check for updates" from the app'
  Check (@($o.States | Where-Object { $_ -in @('DOWNLOADING', 'VERIFYING', 'INSTALLING') }).Count -ge 1) "app showed the real update steps while it ran ($($o.States -join ' -> '))"
  if ($o.States -contains 'DOWNLOADING') { Pass "app showed the download with real byte counts (DOWNLOADING, up to $($o.MaxBytes) of $($o.TotalBytes) bytes)" }
  else { Note 'NOTE  the loopback download finished between two 1-second polls, so DOWNLOADING was not sampled (byte progress is covered by StatusReportingTest)' }
  Check ($o.Outcome -eq 'ROLLED_BACK') "broken release ROLLED BACK automatically: $($o.Line)"
  Check (Wait-Health) 'store server healthy again after the rollback'
  Check ((Get-CurrentDir) -eq $NewDir) "current -> $NewDir again"
  $deadline = (Get-Date).AddSeconds(120)
  do { Start-Sleep -Seconds 5; try { $us = Invoke-RestMethod "$Api/system/update-status" -Headers $sh1 } catch { $us = $null } } while ((-not $us -or (UState $us) -ne 'ROLLED_BACK') -and (Get-Date) -lt $deadline)
  Check ($us -and (UState $us) -eq 'ROLLED_BACK') "app shows ROLLED_BACK (state $(UState $us))"
  $After2 = Get-Snapshot
  Compare-Snapshots $Before $After2 'after the rollback'

  # ═══ 11. end of the demonstration: back to production, feed stopped ═══
  $r = Invoke-Toolkit 'Restore-ClixSellProductionUpdates.ps1' @('-DemoDir', $DemoDir, '-Confirm', 'YES')
  Check ($r.Code -eq 0) "toolkit restore: production again (exit $($r.Code))"
  $i = Get-Inspect
  Check (-not $i.UpdatesEnabled -and $i.Environment -eq 'production' -and $i.CurrentDir -eq $NewDir) "inspect: updates DISABLED, the NEW version stays installed ($($i.CurrentDir))"
  # without updater.json the start-up delay is back to the default 300 s; DISABLED is reported at that first check
  $deadline = (Get-Date).AddSeconds(420)
  do { Start-Sleep -Seconds 5; $us = Invoke-RestMethod "$Api/system/update-status" -Headers $sh1 } while ((UState $us) -ne 'DISABLED' -and (Get-Date) -lt $deadline)
  Check ((UState $us) -eq 'DISABLED') "app shows DISABLED after the restore, at the first check after the 300 s start-up delay (state $(UState $us))"
  $r = Invoke-Toolkit '6-Stop-ClixSellDemoFeed.ps1' @('-DemoDir', $DemoDir)
  Check ($r.Code -eq 0 -and -not (Get-NetTCPConnection -LocalPort $FeedPort -State Listen -ErrorAction SilentlyContinue)) 'toolkit stopped the feed (port closed)'
  $After3 = Get-Snapshot
  Compare-Snapshots $Before $After3 'at the end'

  # ═══ 12. the POS keeps working on the new version without any Gemini configuration ═══
  $idf = Invoke-WebRequest -Method Post "$Api/ai/identify" -Headers $sh1 -Form @{ clientRequestId = 'e2e-1' } -SkipHttpErrorCheck
  Check ([int]$idf.StatusCode -eq 503 -and "$($idf.Content)" -match 'AI_NOT_CONFIGURED') "photo identification without a key answers 503 AI_NOT_CONFIGURED (HTTP $($idf.StatusCode))"
  if ($ExpectedNewSchema -ge 11) {
    # after the readiness and rollback checks: a POST (even a refused one) restarts the updater's quiet period
    $prSubmit = Invoke-WebRequest -Method Post "$Api/product-requests" -Headers (Hdr (Login $st1.Cashier $script:Pw[$st1.Cashier])) -Form @{ clientRequestId = 'e2e-upgrade-0001'; name = 'X'; source = 'MANUAL' } -SkipHttpErrorCheck
    Check ([int]$prSubmit.StatusCode -ne 201 -and [int]$prSubmit.StatusCode -ne 200) "a product request cannot be sent while the feature is OFF (HTTP $($prSubmit.StatusCode))"
  }
  $CH1 = Hdr (Login $st1.Cashier $script:Pw[$st1.Cashier])
  $sh = Post '/shifts' $CH1 @{ drawerId = $drawers[0].drawerId; openingCash = 50 }
  $sale = Post '/sales' $CH1 @{ items = @(@{ productId = $st1.Products[30]; quantity = 1 }); paymentMethod = 'CASH'; cashReceived = 50 }
  Check ($sale.saleId -gt 0 -and "$($sale.status)" -eq 'COMPLETED') "new cash sale on the updated version: invoice $($sale.invoiceNumber), total $($sale.total)"
  $cur = (Invoke-RestMethod "$Api/shifts/current" -Headers $CH1).shift
  Post "/shifts/$($cur.shiftId)/close" $CH1 @{ countedCash = $cur.expectedCash; note = 'demo close'; version = $cur.version } | Out-Null
  Pass 'shift closed after the new sale'
  Test-AppStarts 'new'
} catch {
  Note "ERROR $($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
  $script:Failures++
  Show-Diagnostics
} finally {
  try { & $Ps51 -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Toolkit '6-Stop-ClixSellDemoFeed.ps1') -DemoDir $DemoDir | Out-Null } catch { }
  if (Test-Path -LiteralPath (Join-Path $DemoDir 'keys')) { Remove-Item -Recurse -Force -LiteralPath (Join-Path $DemoDir 'keys') -ErrorAction SilentlyContinue }
  New-Item -ItemType Directory -Path (Join-Path $WorkDir 'logs') -Force | Out-Null
  foreach ($f in @($UpdLog, $FeedLog)) { if (Test-Path -LiteralPath $f) { Copy-Item -LiteralPath $f -Destination (Join-Path $WorkDir 'logs') -ErrorAction SilentlyContinue } }
  Get-ChildItem (Join-Path $DataDir 'logs') -Filter 'setup-*.log' -ErrorAction SilentlyContinue | Copy-Item -Destination (Join-Path $WorkDir 'logs') -ErrorAction SilentlyContinue
  $summary = "RESULT: $(if ($script:Failures -eq 0) { 'ALL PASSED' } else { "$($script:Failures) FAILURE(S)" }) ($(@($script:Results | Where-Object { $_ -match ' PASS ' }).Count) checks passed)"
  $script:Results.Add($summary)
  Write-Utf8 $Report (($script:Results -join "`r`n") + "`r`n")
  Write-Host $summary
}
if ($script:Failures -gt 0) { exit 1 }
exit 0
