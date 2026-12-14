<#
.SYNOPSIS
  ClixSell POS - does the app START on a Windows WITHOUT the Microsoft C++ runtime? (real Windows test 2026-12-14)

.DESCRIPTION
  On a freshly installed Windows 11 the app did not start (MSVCP140.dll / VCRUNTIME140_1.dll missing), although
  every CI job had passed: the GitHub Windows runners already have the Microsoft C++ runtime (Visual Studio is
  installed), and no test started the app window. This test, for a DISPOSABLE GitHub-hosted runner only:

    1. records whether the runner has the runtime (the reason the earlier CI could not see the problem);
    2. takes the runtime away from the Windows loader: every Microsoft C++ runtime DLL in System32 is renamed
       (restored at the end), and the programs start with the default PATH of a clean Windows;
    3. NEGATIVE CONTROL: a copy of the installed app WITHOUT its own runtime DLLs must fail exactly as on the owner's
       computer (STATUS_DLL_NOT_FOUND). If it starts, the runner still provides the runtime and the test FAILS: no
       "clean runtime" result is claimed for a machine that is not clean;
    4. installs ClixSell_Setup.exe silently (store server) on that machine and checks the store server answers;
    5. starts the INSTALLED app: it must keep running, with the C++ runtime loaded from its own app folder.

  What this is NOT: a clean Windows installation (the runner is Windows Server 2022 with Visual Studio). The
  owner's clean Windows 11 virtual machine stays the final check (ClixSell_New_Installer_Quick_Verification.txt).

.PARAMETER Installer
  ClixSell_Setup.exe of the commit under test.
.PARAMETER WorkDir
  Folder for the report and logs (E2E-CleanRuntime.txt).
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Installer,
  [Parameter(Mandatory = $true)][string]$WorkDir
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
if (-not $env:GITHUB_ACTIONS -and -not $env:CLIXSELL_E2E_DISPOSABLE_MACHINE) {
  throw 'refusing to run: this test renames system files and installs services; only for disposable machines (GitHub Actions runners)'
}
. (Join-Path $PSScriptRoot '..\windows_release\NativeDependencies.ps1')

New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$Report = Join-Path $WorkDir 'E2E-CleanRuntime.txt'
$script:Results = New-Object Collections.Generic.List[string]
$script:Failures = 0
$script:Passes = 0
function Note([string]$t) { $line = "$(Get-Date -Format 'HH:mm:ss') $t"; Write-Host $line; $script:Results.Add($line) }
function Check([bool]$ok, [string]$t) { if ($ok) { $script:Passes++; Note "PASS  $t" } else { $script:Failures++; Note "FAIL  $t" } }
function Must([bool]$ok, [string]$t) { if ($ok) { $script:Passes++; Note "PASS  $t" } else { $script:Failures++; Note "FAIL  $t (cannot continue)"; throw "clean runtime test stopped: $t" } }

$Sys = Join-Path $env:SystemRoot 'System32'
$AppDir = Join-Path $env:ProgramFiles 'ClixSell'
$DataDir = Join-Path $env:ProgramData 'ClixSell'
# the PATH of a clean Windows (no developer tools, no Python/Java folders that carry their own runtime copies)
$CleanPath = "$Sys;$env:SystemRoot;$Sys\Wbem;$Sys\WindowsPowerShell\v1.0\"
$StatusDllNotFound = -1073741515   # 0xC0000135

Add-Type -Namespace CxTest -Name Native -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern uint SetErrorMode(uint mode);
'@
# no "system error" message box for a missing DLL (it would wait for a click); child processes inherit this
[void][CxTest.Native]::SetErrorMode(0x0001 -bor 0x0002 -bor 0x8000)

function Get-VcFiles([string]$Dir) {
  @(Get-ChildItem -LiteralPath $Dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name.ToLowerInvariant() -match $script:VcRuntimeDllPattern })
}

# Starts a program with the clean PATH; after $Seconds reports whether it still runs, its exit code, and where it
# loaded the Microsoft C++ runtime from. The program is stopped afterwards.
function Invoke-AppProbe([string]$Exe, [int]$Seconds = 25) {
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = $Exe
  $psi.WorkingDirectory = Split-Path $Exe
  $psi.UseShellExecute = $false
  $psi.EnvironmentVariables['PATH'] = $CleanPath
  $p = [Diagnostics.Process]::Start($psi)
  $exited = $p.WaitForExit($Seconds * 1000)
  $modules = @()
  $window = $false
  if (-not $exited) {
    try {
      $modules = @($p.Modules | Where-Object { $_.ModuleName.ToLowerInvariant() -match $script:VcRuntimeDllPattern } | ForEach-Object { $_.FileName })
    } catch { $modules = @("(modules not readable: $($_.Exception.Message))") }
    $p.Refresh()
    $window = $p.MainWindowHandle -ne [IntPtr]::Zero
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    $null = $p.WaitForExit(10000)
  }
  [pscustomobject]@{ Running = -not $exited; ExitCode = $(if ($exited) { $p.ExitCode } else { $null }); Modules = $modules; Window = $window }
}

$renamed = New-Object Collections.Generic.List[string]
try {
  # ── 1. what the runner has (why the earlier CI could not see the problem) ───────────────────────
  $before = @(Get-VcFiles $Sys)
  Note "runner: $((Get-CimInstance Win32_OperatingSystem).Caption) $((Get-CimInstance Win32_OperatingSystem).Version)"
  Note "Microsoft C++ runtime DLLs in System32 BEFORE the test: $($before.Count)"
  foreach ($f in $before) { Note "    $($f.Name) $($f.VersionInfo.FileVersion)" }
  $rt = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64' -ErrorAction SilentlyContinue
  Note "registry VC\Runtimes\x64: $(if ($rt) { "Installed=$($rt.Installed) Version=$($rt.Version)" } else { 'not present' })"
  $products = @(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
    Where-Object { $_.PSObject.Properties['DisplayName'] -and "$($_.DisplayName)" -match 'Visual C\+\+ .*(Redistributable|Runtime)' } | ForEach-Object { "$($_.DisplayName)" } | Sort-Object -Unique)
  Note "installed Visual C++ runtime products: $($products.Count)"
  foreach ($n in $products) { Note "    $n" }
  Check ($before.Count -gt 0) 'the GitHub runner HAS the Microsoft C++ runtime (this is why every earlier CI job passed without it in the release)'

  # ── 2. take the runtime away from the loader (renamed, restored at the end) ──────────────────────
  foreach ($f in $before) {
    & takeown.exe /f $f.FullName /a | Out-Null
    & icacls.exe $f.FullName /grant '*S-1-5-32-544:F' | Out-Null
    $target = "$($f.FullName).cx-removed"
    Rename-Item -LiteralPath $f.FullName -NewName (Split-Path $target -Leaf)
    $renamed.Add($target)
  }
  $left = @(Get-VcFiles $Sys)
  Must ($left.Count -eq 0) "no Microsoft C++ runtime DLL left in System32 ($($renamed.Count) renamed for the test)"
  foreach ($dir in $CleanPath.Split(';') | Where-Object { $_ }) {
    $found = @(Get-VcFiles $dir)
    Check ($found.Count -eq 0) "no C++ runtime DLL on the clean PATH: $dir"
  }

  # ── 3. install the TEST BUILD (store server) on this machine ───────────────────────────────────
  $pw = Join-Path $WorkDir 'admin-password.txt'
  [IO.File]::WriteAllText($pw, 'Clean-Rt-Admin-' + (Get-Random -Minimum 100000 -Maximum 999999), (New-Object Text.UTF8Encoding $false))
  $log = Join-Path $WorkDir 'setup-clean-runtime.log'
  $setup = Start-Process -FilePath $Installer -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"", '/MODE=server', "/ADMINPASSWORDFILE=`"$pw`"") -PassThru
  if (-not $setup.WaitForExit(20 * 60 * 1000)) { Stop-Process -Id $setup.Id -Force; throw 'setup did not finish within 20 minutes' }
  Remove-Item -LiteralPath $pw -Force -ErrorAction SilentlyContinue
  Must ($setup.ExitCode -eq 0) "ClixSell_Setup.exe installed silently without the system C++ runtime (exit $($setup.ExitCode))"
  $up = $false
  for ($i = 0; $i -lt 60 -and -not $up; $i++) {
    try { $up = (Invoke-RestMethod -Uri 'http://127.0.0.1:8080/api/health' -TimeoutSec 3).status -eq 'UP' } catch { Start-Sleep -Seconds 3 }
  }
  Must $up 'store server (bundled Java runtime) answers /api/health = UP'
  $start = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\ClixSellServer'
  $delayed = if ($start.PSObject.Properties['DelayedAutostart']) { [int]$start.DelayedAutostart } else { 0 }
  Check ([int]$start.Start -eq 2 -and $delayed -eq 0) "store server starts with Windows at once (Start $($start.Start), DelayedAutostart $delayed)"

  $app = Join-Path $AppDir 'current\app'
  $exe = Join-Path $app 'ClixSellPOS.exe'
  Must (Test-Path -LiteralPath $exe) "installed app: $exe"
  $local = @(Get-VcFiles $app)
  Check ($local.Count -ge 2) "the installed app carries its own C++ runtime: $(($local | ForEach-Object { "$($_.Name) $($_.VersionInfo.FileVersion)" }) -join ', ')"
  foreach ($f in $local) {
    $sig = Get-AuthenticodeSignature -LiteralPath $f.FullName
    $signer = if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { '' }
    Check ("$($sig.Status)" -eq 'Valid' -and $signer -match 'O=Microsoft Corporation') "$($f.Name): valid Microsoft signature ($($sig.Status), $(($signer -split ',')[0]))"
  }
  $problems = Test-NativeDependencies (Join-Path $AppDir 'current')
  Check ($problems.Count -eq 0) "every program of the installed version finds its DLLs on a clean Windows$(if ($problems.Count) { ': ' + ($problems -join ' | ') })"

  # ── 4. NEGATIVE CONTROL: the same app without its runtime must fail like on the owner's computer ──
  $bare = Join-Path $WorkDir 'app-without-runtime'
  Copy-Item -LiteralPath $app -Destination $bare -Recurse
  Get-VcFiles $bare | Remove-Item -Force
  $neg = Invoke-AppProbe (Join-Path $bare 'ClixSellPOS.exe') 20
  $negText = if ($neg.Running) { "still running; runtime loaded from: $($neg.Modules -join ', ')" } else { 'exit 0x{0:X8}' -f $neg.ExitCode }
  Must (-not $neg.Running -and $neg.ExitCode -eq $StatusDllNotFound) "negative control: the app WITHOUT its own runtime fails to start with STATUS_DLL_NOT_FOUND, as on the clean Windows 11 ($negText)"

  # ── 5. the installed app starts ───────────────────────────────────────────────────────────────
  $pos = Invoke-AppProbe $exe 25
  $posText = if ($pos.Running) { "running after 25 s, window: $($pos.Window)" } else { 'exited 0x{0:X8}' -f $pos.ExitCode }
  Must $pos.Running "the INSTALLED app starts and keeps running without the system C++ runtime ($posText)"
  $fromApp = @($pos.Modules | Where-Object { $_ -like "$AppDir*" -or $_ -like "$((Resolve-Path $app).Path)*" })
  Check ($pos.Modules.Count -ge 2 -and $fromApp.Count -eq $pos.Modules.Count) "the C++ runtime was loaded from the app folder: $($pos.Modules -join ', ')"
  Note "app main window created: $($pos.Window) (informational: the runner session may not show windows)"
} catch {
  Note "ERROR $($_.Exception.Message)"
  $script:Failures++
} finally {
  foreach ($r in $renamed) {
    try { Rename-Item -LiteralPath $r -NewName ((Split-Path $r -Leaf) -replace '\.cx-removed$', '') } catch { Note "could not restore $r`: $($_.Exception.Message)" }
  }
  if ($renamed.Count) { Note "restored $($renamed.Count) runtime DLL(s) in System32" }
  $logs = Join-Path $DataDir 'logs'
  if (Test-Path -LiteralPath $logs) { Copy-Item -Path (Join-Path $logs 'setup-*.log') -Destination $WorkDir -ErrorAction SilentlyContinue }
  Note "SUMMARY CleanRuntime: $($script:Passes) passed, $($script:Failures) failed"
  [IO.File]::WriteAllText($Report, (($script:Results -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))
}
if ($script:Failures -gt 0) { exit 1 }
exit 0
