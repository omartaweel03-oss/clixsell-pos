# ClixSell P-A2.2 S1 — temporary Windows service prototype (WinSW 2.12.0)

**Test-only and reversible. Nothing here runs by itself.** These scripts register a TEMPORARY Windows
service only when an administrator runs `Install-ClixSellS1TestService.ps1` and types `INSTALL`, after
the owner has approved a temporary test on that computer. It is not the production service (P-A2.2 S2+).

| | Test service | A real installation (later) |
|---|---|---|
| Service name | `ClixSellS1Test` | `ClixSellServer` |
| Start | **Manual** (never with Windows) | Automatic (delayed) |
| Port / address | 8480, `127.0.0.1` only | 8080, by install mode |
| Data | `C:\ClixSell\service-test-s1\demo-data` (demo profile, new DB) | `C:\ProgramData\ClixSell\data` |
| Account | LocalSystem (WinSW default; the account is tested in S3) | `NT SERVICE\ClixSellServer` (proposed) |
| Firewall | unchanged | Private + LocalSubnet rule (multi-cashier only) |

## Files

| File | Purpose |
|---|---|
| `ClixSellS1Test.xml.template` | WinSW service definition (filled and checked by the installer) |
| `S1.Common.ps1` | fixed names/port/folder, safety checks (reuses `tools/windows_release` helpers) |
| `Install-ClixSellS1TestService.ps1` | checks, own copies of JAR + runtime, registers the service **without starting it** |
| `Start-ClixSellS1TestService.ps1` / `Stop-ClixSellS1TestService.ps1` | start (waits for `/api/health`) / graceful stop |
| `Test-ClixSellS1TestService.ps1` | checks S1-01…S1-09 and writes `logs\S1-RESULTS.txt` |
| `Remove-ClixSellS1TestService.ps1` | stop + unregister + verify nothing is left; `-DeleteTrialFolder` deletes the demo folder |
| `clixsell-client.s1-test.json` | app settings: connect to `127.0.0.1:8480`, never start a server |
| `Test-S1ScriptHelpers.ps1` | cleanup regression checks H-01…H-12 with fake inputs: **no service, no administrator** |

## Why these WinSW settings (checked in the WinSW v2.12.0 source)

* `startmode` defaults to **Automatic** in WinSW → set to `Manual` explicitly.
* WinSW stops a program by attaching to its console and sending **Ctrl+C**
  (`ProcessHelper.SendCtrlC`); a program without a console (such as `javaw.exe`) is **killed at once**.
  So the service runs `java.exe` with `hidewindow` (hidden console) → Spring Boot's graceful shutdown
  (default in Spring Boot 4.1.2: `server.shutdown=graceful`, 30 s per phase) runs on a normal stop.
* `stoptimeout` defaults to 15 s → 45 s (longer than the 30 s graceful phase).
* If `java.exe` ends unexpectedly with a non-zero exit code, WinSW exits without reporting a clean stop,
  so Windows applies the `onfailure` recovery actions (restart after 10 s, then 30 s, then none).

## Known limitation found while preparing S1

`ServerProcessLock` does **not** stop a second server on the same database: it only logs
"Another process holds …server-lock: is a second server using this database?" (it exists so the offline
restore tool refuses while a server runs). Duplicate servers are prevented by having one service and an
app that never starts a server in commercial mode (`autoStart: false`). Making the lock refuse start-up is
a backend change for a later, approved stage.

## PowerShell collections (bug fixed after the owner's S1 test)

The scripts run under `Set-StrictMode -Version 2.0`, and PowerShell unrolls what a function returns: 0 items
arrive as `$null`, 1 item as the item itself. `$java.Count` therefore failed after uninstall ("The property
'Count' cannot be found on this object"). Rule: collect with `@(...)` wherever `.Count` is read; functions
returning lists use the unary comma (`, $list`). `test/powershell_collections_test.dart` checks every `.ps1`
under `tools/` for this on each `flutter test`; `Test-S1ScriptHelpers.ps1` runs the cleanup logic for 0/1/2
processes and every folder-deletion guard on Windows.
