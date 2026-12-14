# ClixSell POS - native (DLL) dependencies of a Windows release. Dot-sourced by ClixSellRelease.Common.ps1.
# Written for Windows PowerShell 5.1 and PowerShell 7 (the parser also runs on Linux, for the tests).
#
# Why (real Windows test, 2026-12-14): on a freshly installed Windows 11 the app did not start -
# MSVCP140.dll and VCRUNTIME140_1.dll were missing. The Flutter runner and its plugins are built with the
# Microsoft C++ runtime as DLLs, which is NOT part of Windows; the build machines (and the GitHub runners)
# already have it, so every earlier test passed. Fix: the release carries the official Microsoft C++
# runtime DLLs next to ClixSellPOS.exe ("app-local deployment", supported by Microsoft and recommended by
# Flutter for Windows apps), taken from the build machine's Visual Studio redistributable folder and
# checked for a valid Microsoft signature. Nothing is downloaded and nothing is installed into Windows, so
# setup stays offline and silent, needs no restart, and every automatic update carries its own copy.
#
# Get-PeImports reads the import tables of an .exe/.dll (normal and delay-loaded). Test-NativeDependencies
# checks that every DLL a shipped program needs is either shipped next to it or part of every Windows 10/11.
Set-StrictMode -Version 2.0

# DLLs of the Microsoft C++ runtime. NEVER part of a clean Windows: a release must carry the ones it uses.
$script:VcRuntimeDllPattern = '^(msvcp140(_\d+|_atomic_wait|_codecvt_ids)?|vcruntime140(_1|_threads)?|concrt140|vccorlib140|vcomp140|vcamp140|mfc140u?|mfcm140u?)\.dll$'

# DLLs present on EVERY Windows 10 1809+ / Windows 11 x64 installation (inbox system files). A program in a
# release may import these without carrying them. Anything else must be shipped in the release, or added here
# only after checking it is an inbox Windows file. (ucrtbase.dll: the Universal CRT is part of Windows 10+.)
$script:WindowsInboxDlls = @(
  'advapi32.dll', 'authz.dll', 'avrt.dll', 'bcrypt.dll', 'bcryptprimitives.dll', 'cfgmgr32.dll', 'comctl32.dll',
  'comdlg32.dll', 'combase.dll', 'credui.dll', 'crypt32.dll', 'cryptbase.dll', 'cryptnet.dll', 'cryptsp.dll',
  'd2d1.dll', 'd3d10warp.dll', 'd3d11.dll', 'd3d12.dll', 'd3d9.dll', 'd3dcompiler_47.dll', 'dbghelp.dll',
  'dcomp.dll', 'devobj.dll', 'dnsapi.dll', 'dsound.dll', 'dwmapi.dll', 'dwrite.dll', 'dxcore.dll', 'dxgi.dll', 'dxva2.dll',
  'gdi32.dll', 'gdiplus.dll', 'glu32.dll', 'hid.dll', 'iertutil.dll', 'imm32.dll', 'iphlpapi.dll', 'kernel32.dll',
  'kernelbase.dll', 'ksuser.dll', 'mf.dll', 'mfplat.dll', 'mfreadwrite.dll', 'mmdevapi.dll', 'mpr.dll',
  'mscoree.dll', 'msctf.dll', 'msimg32.dll', 'msvcrt.dll', 'mswsock.dll', 'ncrypt.dll', 'netapi32.dll',
  'normaliz.dll', 'ntdll.dll', 'ole32.dll', 'oleacc.dll', 'oleaut32.dll', 'opengl32.dll', 'pdh.dll',
  'powrprof.dll', 'propsys.dll', 'psapi.dll', 'rpcrt4.dll', 'secur32.dll', 'setupapi.dll', 'shcore.dll',
  'shell32.dll', 'shlwapi.dll', 'sspicli.dll', 'ucrtbase.dll', 'uiautomationcore.dll', 'urlmon.dll',
  'user32.dll', 'userenv.dll', 'usp10.dll', 'uxtheme.dll', 'version.dll', 'wevtapi.dll', 'windowscodecs.dll',
  'winhttp.dll', 'wininet.dll', 'winmm.dll', 'winspool.drv', 'wintrust.dll', 'wldap32.dll', 'ws2_32.dll',
  'wsock32.dll', 'wtsapi32.dll', 'xinput1_4.dll'
)

function Test-WindowsInboxDll([string]$Name) {
  $n = $Name.ToLowerInvariant()
  if ($n -match $script:VcRuntimeDllPattern) { return $false }
  # API sets: resolved by the Windows loader itself (api-ms-win-crt-* forward to the inbox Universal CRT)
  if ($n.StartsWith('api-ms-win-') -or $n.StartsWith('ext-ms-win-') -or $n.StartsWith('ext-ms-onecore-')) { return $true }
  return $script:WindowsInboxDlls -contains $n
}

# Imports of one PE file: @{ Machine; Imports; DelayImports; Managed }. Throws for a file that is not a PE image.
function Get-PeImports([string]$Path) {
  $b = [IO.File]::ReadAllBytes($Path)
  $fail = { param($why) throw "$Path is not a valid Windows program or library ($why)" }
  if ($b.Length -lt 64 -or $b[0] -ne 0x4D -or $b[1] -ne 0x5A) { & $fail 'no MZ header' }
  $pe = [BitConverter]::ToInt32($b, 0x3C)
  if ($pe -lt 0 -or $pe + 24 -gt $b.Length -or $b[$pe] -ne 0x50 -or $b[$pe + 1] -ne 0x45 -or $b[$pe + 2] -ne 0 -or $b[$pe + 3] -ne 0) { & $fail 'no PE signature' }
  $machine = [BitConverter]::ToUInt16($b, $pe + 4)
  $sectionCount = [BitConverter]::ToUInt16($b, $pe + 6)
  $optSize = [BitConverter]::ToUInt16($b, $pe + 20)
  $opt = $pe + 24
  $magic = [BitConverter]::ToUInt16($b, $opt)
  if ($magic -eq 0x20B) { $dirStart = $opt + 112; $dirCount = [BitConverter]::ToUInt32($b, $opt + 108); $imageBase = [BitConverter]::ToUInt64($b, $opt + 24) }
  elseif ($magic -eq 0x10B) { $dirStart = $opt + 96; $dirCount = [BitConverter]::ToUInt32($b, $opt + 92); $imageBase = [uint64][BitConverter]::ToUInt32($b, $opt + 28) }
  else { & $fail ('unknown optional header 0x{0:X}' -f $magic) }
  $sections = @()
  $sec = $opt + $optSize
  for ($i = 0; $i -lt $sectionCount; $i++) {
    $o = $sec + 40 * $i
    if ($o + 40 -gt $b.Length) { & $fail 'section table outside the file' }
    $virtualSize = [BitConverter]::ToUInt32($b, $o + 8)
    $rawSize = [BitConverter]::ToUInt32($b, $o + 16)
    $sections += [pscustomobject]@{ Va = [uint64][BitConverter]::ToUInt32($b, $o + 12); Size = [uint64][Math]::Max($virtualSize, $rawSize); Raw = [uint64][BitConverter]::ToUInt32($b, $o + 20) }
  }
  $toOffset = {
    param([uint64]$Rva)
    foreach ($s in $sections) { if ($Rva -ge $s.Va -and $Rva -lt $s.Va + $s.Size) { return [int64]($Rva - $s.Va + $s.Raw) } }
    return [int64]-1
  }
  $readName = {
    param([uint64]$Rva)
    $o = & $toOffset $Rva
    if ($o -lt 0 -or $o -ge $b.Length) { & $fail 'import name outside the file' }
    $end = $o
    while ($end -lt $b.Length -and $b[$end] -ne 0) { $end++ }
    [Text.Encoding]::ASCII.GetString($b, [int]$o, [int]($end - $o))
  }
  $dir = {
    param([int]$Index)
    if ($Index -ge $dirCount) { return $null }
    $o = $dirStart + 8 * $Index
    $rva = [BitConverter]::ToUInt32($b, $o); $size = [BitConverter]::ToUInt32($b, $o + 4)
    if ($rva -eq 0 -or $size -eq 0) { return $null }
    [uint64]$rva
  }
  $imports = New-Object Collections.Generic.List[string]
  $importRva = & $dir 1
  if ($null -ne $importRva) {
    $o = & $toOffset $importRva
    if ($o -lt 0) { & $fail 'import table outside the sections' }
    for (; $o + 20 -le $b.Length; $o += 20) {          # IMAGE_IMPORT_DESCRIPTOR, 20 bytes, ends with zeros
      $nameRva = [BitConverter]::ToUInt32($b, [int]$o + 12)
      if ($nameRva -eq 0 -and [BitConverter]::ToUInt32($b, [int]$o) -eq 0 -and [BitConverter]::ToUInt32($b, [int]$o + 16) -eq 0) { break }
      $imports.Add((& $readName ([uint64]$nameRva)))
    }
  }
  $delay = New-Object Collections.Generic.List[string]
  $delayRva = & $dir 13
  if ($null -ne $delayRva) {
    $o = & $toOffset $delayRva
    if ($o -lt 0) { & $fail 'delay import table outside the sections' }
    for (; $o + 32 -le $b.Length; $o += 32) {          # IMAGE_DELAYLOAD_DESCRIPTOR, 32 bytes, ends with zeros
      $attributes = [BitConverter]::ToUInt32($b, [int]$o)
      $name = [uint64][BitConverter]::ToUInt32($b, [int]$o + 4)
      if ($name -eq 0) { break }
      if (($attributes -band 1) -eq 0) { $name = $name - $imageBase }   # old format: a virtual address, not an RVA
      $delay.Add((& $readName $name))
    }
  }
  [pscustomobject]@{ Machine = $machine; Imports = @($imports); DelayImports = @($delay); Managed = ($null -ne (& $dir 14)) }
}

# Every .exe/.dll of a release folder and what each one needs. Returns a list of problems (empty = valid):
# a needed DLL must be shipped in the same component (app, runtime, ...) or be an inbox Windows DLL. The Microsoft C++ runtime is never assumed to be on the computer.
function Test-NativeDependencies([string]$Root, [System.Collections.Generic.List[string]]$Report = $null) {
  $problems = New-Object Collections.Generic.List[string]
  $rootFull = (Resolve-Path -LiteralPath $Root).Path.TrimEnd('\', '/')
  $files = @(Get-ChildItem -LiteralPath $rootFull -Recurse -File -Force | Where-Object { $_.Extension -match '^\.(exe|dll)$' } | Sort-Object FullName)
  # DLL names shipped in each top-level component (app, runtime, service, ...). A program may use any of them:
  # next to it (Windows loads it from the program folder), or loaded by full path before (java.exe loads
  # bin\server\jvm.dll itself, then java.dll's import of jvm.dll is that module).
  $byTop = @{}
  foreach ($f in $files) {
    $key = $f.FullName.Substring($rootFull.Length + 1).Replace('\', '/').Split('/')[0].ToLowerInvariant()
    if (-not $byTop.ContainsKey($key)) { $byTop[$key] = @{} }
    $byTop[$key][$f.Name.ToLowerInvariant()] = $true
  }
  foreach ($f in $files) {
    $rel = $f.FullName.Substring($rootFull.Length + 1).Replace('\', '/')
    try { $pe = Get-PeImports $f.FullName } catch { $problems.Add("$rel`: $($_.Exception.Message)"); continue }
    $shipped = $byTop[$rel.Split('/')[0].ToLowerInvariant()]
    $needed = @($pe.Imports) + @($pe.DelayImports)
    foreach ($dll in $needed) {
      $n = $dll.ToLowerInvariant()
      if ($shipped.ContainsKey($n)) { continue }
      if (Test-WindowsInboxDll $n) { continue }
      $kind = if ($n -match $script:VcRuntimeDllPattern) { 'part of the Microsoft C++ runtime, which a clean Windows does not have' } else { 'not an inbox Windows DLL' }
      $delayNote = if (@($pe.DelayImports) -contains $dll) { ' (delay-loaded)' } else { '' }
      $problems.Add("$rel needs $dll$delayNote, which is not in the release ($kind)")
    }
    if ($null -ne $Report) {
      $what = if ($pe.Managed) { '.NET' } else { 'native' }
      $Report.Add(('{0} [{1}, machine 0x{2:X}]: {3}{4}' -f $rel, $what, $pe.Machine, ((@($pe.Imports) | Sort-Object) -join ', '),
        $(if (@($pe.DelayImports).Count) { '; delay-loaded: ' + ((@($pe.DelayImports) | Sort-Object) -join ', ') } else { '' })))
    }
  }
  , $problems
}

# The Microsoft C++ runtime DLLs the programs in $Dir import (directly or through each other), by file name.
function Get-NeededVcRuntimeDlls([string]$Dir, [string]$CrtDir) {
  $needed = New-Object Collections.Generic.List[string]
  $queue = New-Object Collections.Generic.Queue[string]
  Get-ChildItem -LiteralPath $Dir -Recurse -File | Where-Object { $_.Extension -match '^\.(exe|dll)$' } | ForEach-Object { $queue.Enqueue($_.FullName) }
  while ($queue.Count -gt 0) {
    $pe = Get-PeImports $queue.Dequeue()
    foreach ($dll in @($pe.Imports) + @($pe.DelayImports)) {
      $n = $dll.ToLowerInvariant()
      if ($n -notmatch $script:VcRuntimeDllPattern -or $needed.Contains($n)) { continue }
      $needed.Add($n)
      $src = Join-Path $CrtDir $n
      if (Test-Path -LiteralPath $src) { $queue.Enqueue($src) }   # msvcp140.dll itself needs vcruntime140.dll
    }
  }
  $sorted = $needed.ToArray()
  [Array]::Sort($sorted, [StringComparer]::Ordinal)
  , $sorted
}

# The x64 C++ runtime folder of the newest Visual Studio with the C++ tools (official redistributable files,
# "Microsoft.VC14x.CRT"). Returns @{ Dir; Version; VisualStudio } or throws.
function Find-VcRuntimeRedist {
  $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
  if (-not (Test-Path -LiteralPath $vswhere)) { throw 'vswhere.exe not found: Visual Studio with "Desktop development with C++" is required.' }
  $vsPath = (& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1)
  $vsName = (& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property displayName | Select-Object -First 1)
  if (-not $vsPath) { throw 'Visual Studio with the C++ x64 tools was not found.' }
  $versionFile = Join-Path $vsPath 'VC\Auxiliary\Build\Microsoft.VCRedistVersion.default.txt'
  if (-not (Test-Path -LiteralPath $versionFile)) { throw "The Visual C++ redistributable version file is missing: $versionFile" }
  $version = (Get-Content -LiteralPath $versionFile -Raw).Trim()
  $base = Join-Path $vsPath "VC\Redist\MSVC\$version\x64"
  $crt = @(Get-ChildItem -LiteralPath $base -Directory -Filter 'Microsoft.VC14*.CRT' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
  if ($crt.Count -lt 1) { throw "No Microsoft.VC14x.CRT folder in $base (install the C++ redistributable files with Visual Studio)." }
  [pscustomobject]@{ Dir = $crt[0].FullName; Version = $version; VisualStudio = "$vsName" }
}

# Copies the C++ runtime DLLs the app needs from the official redistributable folder into the app folder and
# proves each one is the genuine Microsoft file (valid Authenticode signature by Microsoft Corporation).
# Returns one record per file (name, version, sha256, signer) for release.json.
function Copy-VcRuntimeToApp([string]$AppDir) {
  $redist = Find-VcRuntimeRedist
  $names = Get-NeededVcRuntimeDlls $AppDir $redist.Dir
  if ($names.Count -lt 1) { throw "No program in $AppDir imports the Microsoft C++ runtime: unexpected for a Flutter build; check the build." }
  $files = @()
  foreach ($n in $names) {
    $src = Join-Path $redist.Dir $n
    if (-not (Test-Path -LiteralPath $src)) { throw "The app needs $n, which is not in the official redistributable folder $($redist.Dir)." }
    $sig = Get-AuthenticodeSignature -LiteralPath $src
    $subject = if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { '' }
    if ("$($sig.Status)" -ne 'Valid' -or $subject -notmatch 'O=Microsoft Corporation') {
      throw "$src is not a validly signed Microsoft file (Authenticode: $($sig.Status), signer: '$subject'). Nothing was copied from it."
    }
    $dst = Join-Path $AppDir $n
    if (Test-Path -LiteralPath $dst) { throw "$n is already in the app folder: the build must not mix runtime copies." }
    Copy-Item -LiteralPath $src -Destination $dst
    $files += [ordered]@{ file = "app/$n"; version = (Get-Item -LiteralPath $src).VersionInfo.FileVersion
      sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $dst).Hash.ToLowerInvariant(); signer = ($subject -split ',')[0].Trim() }
  }
  [pscustomobject]@{ Redist = $redist; Files = $files }
}

# On Windows: every C++ runtime DLL in the app folder of a release must carry a valid Microsoft signature (a release folder
# copied around must not have its runtime swapped). Returns problems (empty = valid); nothing on Linux.
function Test-VcRuntimeSignatures([string]$Root) {
  $problems = New-Object Collections.Generic.List[string]
  if (-not (Get-Command Get-AuthenticodeSignature -ErrorAction SilentlyContinue)) { return , $problems }
  $app = Join-Path $Root 'app'
  if (-not (Test-Path -LiteralPath $app)) { return , $problems }
  # the app's copy (added by this build). The Java runtime's own copy comes unchanged from the Temurin JDK.
  foreach ($f in @(Get-ChildItem -LiteralPath $app -File | Where-Object { $_.Name.ToLowerInvariant() -match $script:VcRuntimeDllPattern })) {
    $sig = Get-AuthenticodeSignature -LiteralPath $f.FullName
    $subject = if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { '' }
    if ("$($sig.Status)" -ne 'Valid' -or $subject -notmatch 'O=Microsoft Corporation') {
      $problems.Add("$($f.FullName): C++ runtime DLL without a valid Microsoft signature ($($sig.Status))")
    }
  }
  , $problems
}
