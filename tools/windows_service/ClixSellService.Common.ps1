# ClixSell POS - production Windows service definition helpers (P-A2.2 S2). Dot-sourced.
# Used by the release builder now and by the future installer (P-A2.4). Installs NOTHING.
# Windows PowerShell 5.1 / PowerShell 7, Set-StrictMode 2.0 safe (lists returned with the unary comma).

$script:ServiceId        = 'ClixSellServer'
$script:ServiceAccount   = 'NT SERVICE\ClixSellServer'      # virtual account: least privilege, no password
$script:ServiceTemplate  = Join-Path $PSScriptRoot 'ClixSellServer.xml.template'
$script:WinSWLockFile    = Join-Path $PSScriptRoot 'winsw.lock.json'
$script:AllowedBindings  = @('127.0.0.1', '0.0.0.0')         # this computer only / store network (+ firewall rule)
$script:UpdaterId        = 'ClixSellUpdater'
$script:UpdaterAccount   = 'NT SERVICE\ClixSellUpdater'     # virtual account: least privilege, no password
$script:UpdaterTemplate  = Join-Path $PSScriptRoot 'ClixSellUpdater.xml.template'

function Get-WinSWLock { Get-Content -LiteralPath $script:WinSWLockFile -Raw | ConvertFrom-Json }

# True when $Child is $Parent itself or inside it (case-insensitive, Windows paths).
function Test-PathInside([string]$Child, [string]$Parent) {
  $c = $Child.TrimEnd('\').ToLowerInvariant() + '\'
  $p = $Parent.TrimEnd('\').ToLowerInvariant() + '\'
  $c.StartsWith($p)
}

# Checks the installer inputs; returns a list of problems (empty = fine).
function Test-ClixSellServiceInputs([string]$AppDir, [string]$DataDir, [string]$BindAddress, [int]$Port) {
  $problems = New-Object Collections.Generic.List[string]
  foreach ($pair in @(@('AppDir', $AppDir), @('DataDir', $DataDir))) {
    $v = [string]$pair[1]
    if ($v -notmatch '^[A-Za-z]:\\') { $problems.Add("$($pair[0]) must be an absolute Windows path (C:\...), not '$v'") }
    if ($v.IndexOfAny([char[]]'"<>|*?') -ge 0) { $problems.Add("$($pair[0]) contains a character that is not allowed: '$v'") }
  }
  if ($problems.Count -eq 0) {
    if (Test-PathInside $DataDir $AppDir) { $problems.Add("DataDir '$DataDir' must not be inside the program folder '$AppDir' (updates replace program files)") }
    if (Test-PathInside $AppDir $DataDir) { $problems.Add("AppDir '$AppDir' must not be inside the data folder '$DataDir'") }
  }
  if ($script:AllowedBindings -notcontains $BindAddress) { $problems.Add("BindAddress must be one of $($script:AllowedBindings -join ', '), not '$BindAddress'") }
  if ($Port -lt 1024 -or $Port -gt 65535) { $problems.Add("Port $Port is outside 1024-65535") }
  , $problems
}

# Fills the template (values XML-escaped) and validates the result. Throws when anything is wrong.
function New-ClixSellServiceXml([string]$AppDir, [string]$DataDir, [string]$BindAddress = '127.0.0.1', [int]$Port = 8080) {
  $AppDir = $AppDir.TrimEnd('\'); $DataDir = $DataDir.TrimEnd('\')
  $inputProblems = Test-ClixSellServiceInputs $AppDir $DataDir $BindAddress $Port
  if ($inputProblems.Count -gt 0) { throw "Service settings refused:`n  $($inputProblems -join "`n  ")" }
  $values = [ordered]@{ '{{APP_DIR}}' = $AppDir; '{{DATA_DIR}}' = $DataDir; '{{BIND_ADDRESS}}' = $BindAddress; '{{PORT}}' = "$Port" }
  $xml = Get-Content -LiteralPath $script:ServiceTemplate -Raw
  foreach ($k in $values.Keys) { $xml = $xml.Replace($k, [Security.SecurityElement]::Escape($values[$k])) }
  $problems = Test-ClixSellServiceXml $xml $AppDir $DataDir
  if ($problems.Count -gt 0) { throw "The service definition failed its checks:`n  $($problems -join "`n  ")" }
  $xml
}

# Every safety rule of the production service. Returns a list of problems (empty = valid).
function Test-ClixSellServiceXml([string]$Xml, [string]$AppDir, [string]$DataDir) {
  $p = New-Object Collections.Generic.List[string]
  if ($Xml -match '\{\{') { $p.Add('a placeholder was not filled in') }
  # word checks run on the definition WITHOUT comments: the template's comments explain the settings and
  # name the very values that are forbidden in the definition itself
  $def = [regex]::Replace($Xml, '<!--[\s\S]*?-->', '')
  try { [xml]$doc = $Xml } catch { $p.Add("not well-formed XML: $($_.Exception.Message)"); return , $p }
  $s = $doc.service
  $text = { param($name) $n = $s.SelectSingleNode($name); if ($n) { $n.InnerText.Trim() } else { $null } }
  if ((& $text 'id') -ne $script:ServiceId) { $p.Add("id must be $($script:ServiceId)") }
  if ((& $text 'startmode') -ne 'Automatic') { $p.Add('startmode must be Automatic (store server starts with Windows)') }
  # WinSW 2.12 treats the element's presence as "delayed": the store server must start with Windows at once
  if ($s.SelectSingleNode('delayedAutoStart')) { $p.Add('delayedAutoStart is not allowed: the store server must start with Windows at once (the app waits for it after logon)') }
  $acct = $s.SelectSingleNode('serviceaccount')
  if (-not $acct) { $p.Add('serviceaccount missing: WinSW would install it as LocalSystem') }
  else {
    $d = $acct.SelectSingleNode('domain'); $u = $acct.SelectSingleNode('user')
    $who = if ($d -and $u) { "$($d.InnerText.Trim())\$($u.InnerText.Trim())" } else { '' }
    if ($who -ne $script:ServiceAccount) { $p.Add("serviceaccount must be $($script:ServiceAccount), not '$who'") }
  }
  if ($def -match '(?i)<password') { $p.Add('a password element is not allowed') }
  $exe = & $text 'executable'
  if ($exe -ne "$AppDir\current\runtime\bin\java.exe") { $p.Add("executable must be $AppDir\current\runtime\bin\java.exe (java.exe: graceful stop), not '$exe'") }
  if ((& $text 'hidewindow') -ne 'true') { $p.Add('hidewindow must be true') }
  $stop = & $text 'stoptimeout'
  if ($stop -notmatch '^(\d+) sec$' -or [int]$Matches[1] -lt 35) { $p.Add("stoptimeout must be at least '35 sec' (Spring Boot graceful phase is 30 s), not '$stop'") }
  $actions = @($s.SelectNodes('onfailure') | ForEach-Object { $_.GetAttribute('action') })
  if ($actions.Count -lt 1 -or $actions.Count -gt 4 -or $actions[-1] -ne 'none') { $p.Add('onfailure must be 1-4 entries ending with action="none" (bounded restarts)') }
  $args0 = & $text 'arguments'
  foreach ($need in @('--spring.profiles.active=production', '--clixsell.demo-data=false', '--clixsell.db.create-if-missing=false',
      '--clixsell.system-admin.allow-demo-password=false', "-jar `"$AppDir\current\server\clixsell-backend.jar`"",
      "`"--clixsell.update.gate-token-file=$DataDir\data\update-gate.token`"",
      "`"--clixsell.update.install-state-file=$DataDir\config\install-state.json`"")) {
    if (-not $args0.Contains($need)) { $p.Add("arguments must contain $need") }
  }
  if ($args0 -notmatch '--server\.address=(127\.0\.0\.1|0\.0\.0\.0)(\s|$)') { $p.Add('arguments must bind to 127.0.0.1 or 0.0.0.0') }
  if ($def -match '(?i)demo(?!-data=false|-password=false)') { $p.Add('the word "demo" may appear only in the two "=false" flags') }
  foreach ($bad in 'CLIXSELL_ADMIN_PASSWORD', 'CLIXSELL_DB_CREATE', 'SPRING_PROFILES_ACTIVE') { if ($def -match $bad) { $p.Add("$bad is not allowed in the service definition") } }
  $envs = @{}; foreach ($e in @($s.SelectNodes('env'))) { $envs[$e.GetAttribute('name')] = $e.GetAttribute('value') }
  if ($envs['CLIXSELL_DB_PATH'] -ne "$DataDir\data\clixsell.db") { $p.Add("CLIXSELL_DB_PATH must be $DataDir\data\clixsell.db") }
  if ($envs['CLIXSELL_RECEIPT_KEY_FILE'] -ne "$DataDir\keys\receipt-link.key") { $p.Add("CLIXSELL_RECEIPT_KEY_FILE must be $DataDir\keys\receipt-link.key") }
  if ((& $text 'logpath') -ne "$DataDir\logs") { $p.Add("logpath must be $DataDir\logs") }
  , $p
}

# The automatic updater's service definition (filled + validated). Throws when anything is wrong.
# $VersionDir: the version folder the updater runs from (versions\<VersionDir>), never the "current" link (H-01).
function New-ClixSellUpdaterXml([string]$AppDir, [string]$DataDir, [string]$VersionDir) {
  $AppDir = $AppDir.TrimEnd('\'); $DataDir = $DataDir.TrimEnd('\')
  $inputProblems = Test-ClixSellServiceInputs $AppDir $DataDir '127.0.0.1' 8080
  if ($VersionDir -notmatch '^[0-9A-Za-z][0-9A-Za-z.+-]{0,79}$') { $inputProblems.Add("VersionDir '$VersionDir' is not a version folder name") }
  if ($inputProblems.Count -gt 0) { throw "Updater service settings refused:`n  $($inputProblems -join "`n  ")" }
  $xml = Get-Content -LiteralPath $script:UpdaterTemplate -Raw
  $xml = $xml.Replace('{{APP_DIR}}', [Security.SecurityElement]::Escape($AppDir)).Replace('{{DATA_DIR}}', [Security.SecurityElement]::Escape($DataDir)).Replace('{{VERSION_DIR}}', $VersionDir)
  $problems = Test-ClixSellUpdaterXml $xml $AppDir $DataDir $VersionDir
  if ($problems.Count -gt 0) { throw "The updater service definition failed its checks:`n  $($problems -join "`n  ")" }
  $xml
}

# Safety rules of the updater service. Returns a list of problems (empty = valid).
function Test-ClixSellUpdaterXml([string]$Xml, [string]$AppDir, [string]$DataDir, [string]$VersionDir) {
  $p = New-Object Collections.Generic.List[string]
  if ($Xml -match '\{\{') { $p.Add('a placeholder was not filled in') }
  $def = [regex]::Replace($Xml, '<!--[\s\S]*?-->', '')
  try { [xml]$doc = $Xml } catch { $p.Add("not well-formed XML: $($_.Exception.Message)"); return , $p }
  $s = $doc.service
  $text = { param($name) $n = $s.SelectSingleNode($name); if ($n) { $n.InnerText.Trim() } else { $null } }
  if ((& $text 'id') -ne $script:UpdaterId) { $p.Add("id must be $($script:UpdaterId)") }
  $acct = $s.SelectSingleNode('serviceaccount')
  $who = ''
  if ($acct) {
    $d = $acct.SelectSingleNode('domain'); $u = $acct.SelectSingleNode('user')
    if ($d -and $u) { $who = "$($d.InnerText.Trim())\$($u.InnerText.Trim())" }
  }
  if ($who -ne $script:UpdaterAccount) { $p.Add("serviceaccount must be $($script:UpdaterAccount) (never LocalSystem), not '$who'") }
  if ($def -match '(?i)<password') { $p.Add('a password element is not allowed') }
  $vd = "$AppDir\versions\$VersionDir"
  if ((& $text 'executable') -ne "$vd\runtime\bin\java.exe") { $p.Add("executable must be $vd\runtime\bin\java.exe (a fixed version folder, not current)") }
  $a = & $text 'arguments'
  if ($a -ne "-Xmx128m -jar `"$vd\updater\clixsell-updater.jar`" service --app-dir `"$AppDir`" --data-dir `"$DataDir`"") { $p.Add("unexpected arguments: $a") }
  if ((& $text 'workingdirectory') -ne "$DataDir\updates") { $p.Add("workingdirectory must be $DataDir\updates") }
  if ((& $text 'logpath') -ne "$DataDir\updates\logs") { $p.Add("logpath must be $DataDir\updates\logs") }
  $actions = @($s.SelectNodes('onfailure') | ForEach-Object { $_.GetAttribute('action') })
  if ($actions.Count -lt 2 -or $actions[0] -ne 'restart' -or $actions[-1] -ne 'none') { $p.Add('onfailure must restart first (new updater) and end with action="none"') }
  if (@($s.SelectNodes('env')).Count -gt 0) { $p.Add('no environment variables are allowed in the updater definition') }
  , $p
}
