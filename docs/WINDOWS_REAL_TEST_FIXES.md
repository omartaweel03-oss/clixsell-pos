# Fixes from the real Windows 11 test (TEST BUILD 66c2910)

The owner installed the TEST BUILD on a fresh Windows 11 virtual machine. Two defects were found.

## FIX-1: MSVCP140.dll / VCRUNTIME140_1.dll missing on a clean Windows

**Cause.** The Flutter Windows app (`clixsell_pos.exe`, `flutter_windows.dll` and the plugin DLLs) is built
with MSVC and links the Microsoft Visual C++ runtime dynamically. A clean Windows 10/11 does not include that
runtime. The release did not ship it.

**Why CI did not see it.** The GitHub `windows-2022` runners have Visual Studio installed, so the runtime is
in `C:\Windows\System32`. The CI also never started the app window (BUILD-VERIFICATION said so).

**Fix: app-local deployment of the official runtime.** This is the deployment Microsoft documents for
"Distributable Code" and the one Flutter recommends for Windows apps.

- `Build-ClixSellRelease.ps1` finds the Visual Studio redistributable folder with `vswhere`:
  `VC\Redist\MSVC\<version>\x64\Microsoft.VC14x.CRT`, with the version taken from
  `Microsoft.VCRedistVersion.default.txt`.
- It copies only the runtime DLLs the programs actually import (the transitive closure) next to
  `clixsell_pos.exe`.
- Every copied file must carry a valid Authenticode signature by Microsoft Corporation, or the build stops.
  Nothing is downloaded, and no DLL is taken from any other source.
- `release.json` records the runtime version and the SHA-256 of each file. `THIRD-PARTY-NOTICES.txt` names the
  runtime.

How this fits the installer and updates:

- The runtime lives inside the version folder, so it is part of `SHA256SUMS` and the signed update package.
  An update carries its own runtime.
- It needs no restart and does not depend on, or change, a runtime already installed on the computer.
  Windows loads the copy in the application folder first.
- It is the same in both modes (Store Server and Cashier) and in silent installations.

**Regression checks.**

- `NativeDependencies.ps1` reads the imports (normal and delay-loaded) of every EXE/DLL in the release. It
  fails the build when a program needs a DLL that is neither shipped in the same component nor part of
  Windows. The Microsoft C++ runtime is never counted as part of Windows.
  - Tests: `Test-NativeDependencies.ps1` (20 checks, run on Windows PowerShell 5.1 in CI).
  - `Test-ReleaseFolder` checks the same thing, plus the Microsoft signatures, during verification.
- CI job `clean-runtime` (`tools/windows_clean_runtime/Test-CleanRuntimeLaunch.ps1`) runs on a disposable
  runner:
  1. It removes the Microsoft C++ runtime from `System32`.
  2. It installs the TEST BUILD silently.
  3. It starts the app: it must stay running, with the runtime loaded from the application folder.
  4. Negative control: the same app without its runtime must fail with `0xC0000135` (DLL not found).
  This is a simulation on a runner. It does not replace a test on a really clean Windows.

## FIX-2: "The ClixSell server is not running on this computer" after a restart

**Causes.**

1. The store server service was registered as *Automatic (Delayed Start)* (`<delayedAutoStart>` in the WinSW
   template; WinSW 2.12 treats the mere presence of the element as "delayed"). Windows therefore starts it
   about two minutes after boot.
2. The installed app (Store Server mode, `autoStart: false`) checked the server health **once** and
   immediately reported "not running".
3. `/api/health` answered `UP` before the backend's start-up tasks had finished, and the first sign-in could
   exceed the 15-second request timeout on a slow virtual machine.

**Fixes.**

- The service starts with Windows at once.
  - The template has no `delayedAutoStart`, and the validator rejects it.
  - Setup runs `sc.exe config ClixSellServer start= auto` and sets `DelayedAutostart=0`, which also corrects
    an existing installation on repair or update.
  - The Windows E2E checks `Start=2 DelayedAutostart=0` and the correction of a delayed installation.
- The start screen shows the logo, a progress indicator and "Starting ClixSell…" / "جارٍ تشغيل ClixSell…".
  - Waiting: it checks the server every second, for up to 3 minutes on the store computer and 45 seconds on a
    cashier computer. It continues to the login screen by itself as soon as the server answers.
  - After 20 seconds it explains that Windows is still starting the server.
  - Genuine failure: it shows the existing clear message with "Try again". It also re-checks quietly
    (30 × 10 seconds) and continues by itself when the server comes up.
  - It never starts a server on a cashier computer or when the configuration says the Windows service owns
    the server.
- `/api/health` answers `503 {"status":"STARTING"}` until Spring's `ApplicationReadyEvent`. The app therefore
  continues only when the backend can really sign users in.
- Sign-in:
  - Sign-in requests wait up to 60 seconds; other requests are unchanged.
  - A connection error shows a clear message.
  - The sign-in is never re-sent automatically.
  - Authentication rules, update holds, offline mode and unsaved carts are unchanged.

Tests:

- `test/windows_real_fixes_test.dart`
- `test/server_launcher_test.dart`
- `backend/.../common/HealthControllerTest.java`
- the Windows E2E (`Test-AutoUpdateE2E.ps1`).
