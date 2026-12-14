# Regression tests of NativeDependencies.ps1 (real Windows test 2026-12-14: MSVCP140.dll / VCRUNTIME140_1.dll
# missing on a clean Windows 11). Builds small synthetic Windows programs (valid PE32+ import tables), so it
# runs anywhere: Windows PowerShell 5.1, PowerShell 7 on Windows, and PowerShell 7 on Linux.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\windows_release\Test-NativeDependencies.ps1
# Exit 0 = all passed.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'NativeDependencies.ps1')

$script:passed = 0; $script:failed = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { $script:passed++; Write-Host "PASS $Name" } else { $script:failed++; Write-Host "FAIL $Name $Detail" }
}

# A minimal valid PE32+ image: one section, an import table and (optionally) a delay-load table.
function New-TestPe([string]$Path, [string[]]$Imports = @(), [string[]]$Delay = @(), [switch]$OldDelayFormat, [switch]$Pe32) {
  $b = New-Object byte[] 0x1400
  $put16 = { param($o, $v) [BitConverter]::GetBytes([uint16]$v).CopyTo($b, $o) }
  $put32 = { param($o, $v) [BitConverter]::GetBytes([uint32]$v).CopyTo($b, $o) }
  $put64 = { param($o, $v) [BitConverter]::GetBytes([uint64]$v).CopyTo($b, $o) }
  $b[0] = 0x4D; $b[1] = 0x5A; & $put32 0x3C 0x40
  $b[0x40] = 0x50; $b[0x41] = 0x45
  & $put16 0x44 $(if ($Pe32) { 0x14C } else { 0x8664 })
  & $put16 0x46 1
  $optSize = if ($Pe32) { 0xE0 } else { 0xF0 }
  & $put16 0x54 $optSize
  $opt = 0x58
  if ($Pe32) {
    & $put16 $opt 0x10B; & $put32 ($opt + 28) 0x400000; & $put32 ($opt + 92) 16; $dirs = $opt + 96; $imageBase = 0x400000
  } else {
    & $put16 $opt 0x20B; & $put64 ($opt + 24) 0x140000000; & $put32 ($opt + 108) 16; $dirs = $opt + 112; $imageBase = 0x140000000
  }
  $sec = $opt + $optSize
  & $put32 ($sec + 8) 0x1000; & $put32 ($sec + 12) 0x1000; & $put32 ($sec + 16) 0x1000; & $put32 ($sec + 20) 0x400
  $rvaToFile = { param($rva) $rva - 0x1000 + 0x400 }
  $nameRva = 0x1400
  $writeName = {
    param([string]$n)
    $bytes = [Text.Encoding]::ASCII.GetBytes($n)
    $bytes.CopyTo($b, (& $rvaToFile $script:nextName))
    $r = $script:nextName; $script:nextName += $bytes.Length + 1; $r
  }
  $script:nextName = $nameRva
  if ($Imports.Count) {
    & $put32 ($dirs + 8) 0x1000; & $put32 ($dirs + 12) (20 * ($Imports.Count + 1))
    for ($i = 0; $i -lt $Imports.Count; $i++) {
      $d = & $rvaToFile (0x1000 + 20 * $i)
      & $put32 $d 0x1800                     # OriginalFirstThunk (not read by the parser)
      & $put32 ($d + 12) (& $writeName $Imports[$i])
      & $put32 ($d + 16) 0x1800
    }
  }
  if ($Delay.Count) {
    & $put32 ($dirs + 8 * 13) 0x1200; & $put32 ($dirs + 8 * 13 + 4) (32 * ($Delay.Count + 1))
    for ($i = 0; $i -lt $Delay.Count; $i++) {
      $d = & $rvaToFile (0x1200 + 32 * $i)
      $n = & $writeName $Delay[$i]
      if ($OldDelayFormat) { & $put32 $d 0; & $put32 ($d + 4) ($imageBase + $n) } else { & $put32 $d 1; & $put32 ($d + 4) $n }
    }
  }
  New-Item -ItemType Directory -Force -Path (Split-Path $Path) | Out-Null
  [IO.File]::WriteAllBytes($Path, $b)
}

$work = Join-Path ([IO.Path]::GetTempPath()) ("cx-native-" + [guid]::NewGuid().ToString('N'))
try {
  # 1. the parser reads normal and delay-load imports (PE32+ and PE32, both delay formats)
  $exe = Join-Path $work 'p/a.exe'
  New-TestPe $exe -Imports 'KERNEL32.dll', 'MSVCP140.dll', 'VCRUNTIME140_1.dll' -Delay 'dwmapi.dll', 'VCRUNTIME140.dll'
  $pe = Get-PeImports $exe
  Check 'parser: imports (PE32+)' ((@($pe.Imports) -join ',') -eq 'KERNEL32.dll,MSVCP140.dll,VCRUNTIME140_1.dll') (@($pe.Imports) -join ',')
  Check 'parser: delay-load imports' ((@($pe.DelayImports) -join ',') -eq 'dwmapi.dll,VCRUNTIME140.dll') (@($pe.DelayImports) -join ',')
  Check 'parser: machine x64, not .NET' ($pe.Machine -eq 0x8664 -and -not $pe.Managed)
  New-TestPe (Join-Path $work 'p/old.dll') -Imports 'USER32.dll' -Delay 'winmm.dll' -OldDelayFormat -Pe32   # the old format exists only in 32-bit programs
  Check 'parser: old delay-load format (virtual addresses)' ((@((Get-PeImports (Join-Path $work 'p/old.dll')).DelayImports) -join ',') -eq 'winmm.dll')
  New-TestPe (Join-Path $work 'p/x86.dll') -Imports 'KERNEL32.dll', 'msvcrt.dll' -Pe32
  $x86 = Get-PeImports (Join-Path $work 'p/x86.dll')
  Check 'parser: PE32 (x86)' ($x86.Machine -eq 0x14C -and (@($x86.Imports) -join ',') -eq 'KERNEL32.dll,msvcrt.dll')
  [IO.File]::WriteAllText((Join-Path $work 'p/text.dll'), 'not a program')
  $threw = $false; try { $null = Get-PeImports (Join-Path $work 'p/text.dll') } catch { $threw = $true }
  Check 'parser: a non-PE file is refused' $threw

  # 2. the clean-Windows rule: the Microsoft C++ runtime is never assumed to be on the computer
  Check 'inbox: kernel32/user32/api-ms-win-crt-*/ucrtbase are Windows' ((Test-WindowsInboxDll 'KERNEL32.dll') -and (Test-WindowsInboxDll 'USER32.DLL') -and (Test-WindowsInboxDll 'api-ms-win-crt-runtime-l1-1-0.dll') -and (Test-WindowsInboxDll 'ucrtbase.dll'))
  # the Java runtime's sound library (runtime/bin/jsound.dll) imports DirectSound, part of every Windows 10/11 (CI run 49387356610)
  Check 'inbox: DirectSound (dsound.dll) used by the Java runtime is Windows' (Test-WindowsInboxDll 'DSOUND.dll')
  $vc = @('MSVCP140.dll', 'VCRUNTIME140.dll', 'VCRUNTIME140_1.dll', 'msvcp140_1.dll', 'msvcp140_2.dll', 'msvcp140_atomic_wait.dll', 'concrt140.dll', 'vccorlib140.dll', 'vcomp140.dll', 'mfc140u.dll')
  Check 'inbox: no C++ runtime DLL counts as part of Windows' (@($vc | Where-Object { Test-WindowsInboxDll $_ }).Count -eq 0)

  # 3. reproduces the real failure: app without its runtime -> problems that name both DLLs the owner saw
  $rel = Join-Path $work 'release'
  New-TestPe (Join-Path $rel 'app/ClixSellPOS.exe') -Imports 'KERNEL32.dll', 'USER32.dll', 'flutter_windows.dll', 'MSVCP140.dll', 'VCRUNTIME140.dll', 'VCRUNTIME140_1.dll', 'api-ms-win-crt-runtime-l1-1-0.dll'
  New-TestPe (Join-Path $rel 'app/flutter_windows.dll') -Imports 'KERNEL32.dll', 'dwmapi.dll', 'd3d11.dll', 'dxgi.dll' -Delay 'dcomp.dll'
  New-TestPe (Join-Path $rel 'app/url_launcher_windows_plugin.dll') -Imports 'flutter_windows.dll', 'MSVCP140.dll', 'VCRUNTIME140.dll', 'VCRUNTIME140_1.dll', 'SHELL32.dll'
  New-TestPe (Join-Path $rel 'runtime/bin/java.exe') -Imports 'KERNEL32.dll', 'VCRUNTIME140.dll', 'jli.dll'
  New-TestPe (Join-Path $rel 'runtime/bin/jli.dll') -Imports 'KERNEL32.dll', 'VCRUNTIME140.dll'
  New-TestPe (Join-Path $rel 'runtime/bin/java.dll') -Imports 'KERNEL32.dll', 'jvm.dll', 'VCRUNTIME140.dll'
  New-TestPe (Join-Path $rel 'runtime/bin/server/jvm.dll') -Imports 'KERNEL32.dll', 'VCRUNTIME140.dll', 'WSOCK32.dll'
  New-TestPe (Join-Path $rel 'runtime/bin/vcruntime140.dll') -Imports 'KERNEL32.dll', 'api-ms-win-crt-runtime-l1-1-0.dll'
  New-TestPe (Join-Path $rel 'service/ClixSellServer.exe') -Imports 'mscoree.dll'
  $p = Test-NativeDependencies $rel
  $text = @($p) -join "`n"
  Check 'release without the app runtime: MSVCP140.dll reported' ($text -match 'app/ClixSellPOS.exe needs MSVCP140.dll.*Microsoft C\+\+ runtime') $text
  Check 'release without the app runtime: VCRUNTIME140_1.dll reported' ($text -match 'app/ClixSellPOS.exe needs VCRUNTIME140_1.dll') $text
  Check 'release without the app runtime: the plugin is reported too' ($text -match 'app/url_launcher_windows_plugin.dll needs MSVCP140.dll') $text
  Check 'Java runtime: own vcruntime140.dll and bin\server\jvm.dll resolve' ($text -notmatch 'runtime/') $text
  Check 'WinSW (.NET, mscoree.dll) resolves' ($text -notmatch 'service/') $text

  # 4. the CRT copy: the closure of what the app needs, from an official-style CRT folder
  $crt = Join-Path $work 'crt'
  New-TestPe (Join-Path $crt 'msvcp140.dll') -Imports 'KERNEL32.dll', 'VCRUNTIME140.dll', 'api-ms-win-crt-runtime-l1-1-0.dll'
  New-TestPe (Join-Path $crt 'vcruntime140.dll') -Imports 'KERNEL32.dll', 'api-ms-win-crt-runtime-l1-1-0.dll'
  New-TestPe (Join-Path $crt 'vcruntime140_1.dll') -Imports 'KERNEL32.dll', 'VCRUNTIME140.dll'
  New-TestPe (Join-Path $crt 'msvcp140_1.dll') -Imports 'KERNEL32.dll', 'MSVCP140.dll'
  $need = Get-NeededVcRuntimeDlls (Join-Path $rel 'app') $crt
  Check 'needed runtime DLLs = exactly what the app imports (msvcp140_1 not needed)' (($need -join ',') -eq 'msvcp140.dll,vcruntime140.dll,vcruntime140_1.dll') ($need -join ',')
  New-TestPe (Join-Path $work 'app2/x.exe') -Imports 'KERNEL32.dll', 'MSVCP140.dll'
  $need2 = Get-NeededVcRuntimeDlls (Join-Path $work 'app2') $crt
  Check 'needed runtime DLLs follow msvcp140.dll -> vcruntime140.dll' (($need2 -join ',') -eq 'msvcp140.dll,vcruntime140.dll') ($need2 -join ',')
  foreach ($n in $need) { Copy-Item (Join-Path $crt $n) (Join-Path $rel "app/$n") }
  $p2 = Test-NativeDependencies $rel
  Check 'release WITH the app-local runtime: no problem' ($p2.Count -eq 0) (@($p2) -join "`n")
  $report = New-Object Collections.Generic.List[string]
  $null = Test-NativeDependencies $rel $report
  Check 'dependency report lists every program' ($report.Count -eq 12 -and (@($report) -join "`n") -match 'app/ClixSellPOS.exe \[native, machine 0x8664\]') "$($report.Count)"

  # 5. anything that is neither shipped nor an inbox Windows DLL is refused (it must be reviewed)
  New-TestPe (Join-Path $rel 'app/extra_plugin.dll') -Imports 'KERNEL32.dll' -Delay 'someoem.dll'
  $p3 = Test-NativeDependencies $rel
  Check 'unknown DLL (delay-loaded) is reported' ($p3.Count -eq 1 -and $p3[0] -match 'extra_plugin.dll needs someoem.dll \(delay-loaded\).*not an inbox Windows DLL') (@($p3) -join "`n")
  Remove-Item (Join-Path $rel 'app/extra_plugin.dll')
  # a runtime DLL shipped in ANOTHER component does not count (Windows would not find runtime\bin\ from app\)
  Remove-Item (Join-Path $rel 'app/vcruntime140_1.dll')
  New-TestPe (Join-Path $rel 'runtime/bin/vcruntime140_1.dll') -Imports 'KERNEL32.dll'
  $p4 = Test-NativeDependencies $rel
  Check 'a runtime DLL only in runtime\bin does not satisfy app\' (@($p4 | Where-Object { $_ -match '^app/.*VCRUNTIME140_1.dll' }).Count -ge 1) (@($p4) -join "`n")
  [IO.File]::WriteAllText((Join-Path $rel 'app/broken.dll'), 'MZ but nothing else')
  $p5 = Test-NativeDependencies $rel
  Check 'a damaged DLL is reported, not skipped' (@($p5 | Where-Object { $_ -match 'app/broken.dll: .*not a valid Windows program' }).Count -eq 1) (@($p5) -join "`n")
} finally {
  Remove-Item -Recurse -Force -LiteralPath $work -ErrorAction SilentlyContinue
}
Write-Host "native dependency tests: $script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
