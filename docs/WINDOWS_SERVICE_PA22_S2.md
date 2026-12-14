# ClixSell POS — production Windows service definition and packaging (P-A2.2 S2)

Status: **S2 on branch `feature/windows-service-pa22-s2`** (built on the S1 branch). It adds the
production service *definition* and puts it into the release package. **Nothing is installed**: no
service registration, no firewall rule, no ACL change, no installer, no updater. No backend, app,
database or migration change.

## What S2 adds

| Part | Where |
|---|---|
| Production service template (WinSW 2.12.0) | `tools/windows_service/ClixSellServer.xml.template` |
| Fill-in + validation functions (used by the future installer) | `tools/windows_service/ClixSellService.Common.ps1` (`New-ClixSellServiceXml`, `Test-ClixSellServiceXml`, `Test-ClixSellServiceInputs`) |
| Preview tool (writes one file, installs nothing) | `tools/windows_service/New-ClixSellServiceConfig.ps1` |
| WinSW pin + licence | `tools/windows_service/winsw.lock.json`, `tools/windows_service/licenses/WinSW-LICENSE.txt` (MIT) |
| Release packaging (layout 2) | `tools/windows_release/Build-ClixSellRelease.ps1` → `service\` folder; verifier `ClixSellRelease.Common.ps1` |
| Tests | `test/windows_service_s2_test.dart` |

## The production service

| Setting | Value | Why |
|---|---|---|
| Name | `ClixSellServer` ("ClixSell Store Server") | fixed name for installer and updater |
| Start | Automatic (not delayed; changed after the real Windows 11 test, see docs/WINDOWS_REAL_TEST_FIXES.md) | starts with Windows at once; no user logon needed; the app waits for it on its start screen |
| Account | `NT SERVICE\ClixSellServer` (virtual account) | least privilege, no password; **never LocalSystem** (a definition without it is refused, because WinSW would fall back to LocalSystem) |
| Program | `<AppDir>\current\runtime\bin\java.exe -jar <AppDir>\current\server\clixsell-backend.jar` | bundled Java; `current` = the active version (updates switch it) |
| Console | `java.exe` + `hidewindow` | WinSW stops with Ctrl+C through the console → Spring Boot graceful shutdown; `javaw.exe` would be killed |
| Stop | `stoptimeout 45 sec` | Spring Boot 4.1.2 default `server.shutdown=graceful`, 30 s per phase |
| Crashes | restart after 10 s, 30 s, 2 min, then **none** (reset after 1 hour) | bounded: a server that keeps crashing stops and is reported instead of looping |
| Network | `--server.address=127.0.0.1` (one computer) or `0.0.0.0` (store network; the installer adds a Private/LocalSubnet firewall rule) | nothing else is accepted |
| Production only | `--spring.profiles.active=production --clixsell.demo-data=false --clixsell.db.create-if-missing=false --clixsell.system-admin.allow-demo-password=false` | command-line arguments override any machine-wide `SPRING_PROFILES_ACTIVE` / `CLIXSELL_DB_CREATE` (verified with the real backend) |
| Store data | `CLIXSELL_DB_PATH=<DataDir>\data\clixsell.db`, receipt key `<DataDir>\keys\receipt-link.key`, backups `<DataDir>\backups`, logs `<DataDir>\logs` | data never inside the program folder |
| Logs | server: 10 MB files, 30 days, 500 MB total; WinSW: roll by size, 8 files | Spring Boot's default total cap is unlimited |

No password, admin credential, secret or demo setting is in the template; the validator refuses them.
A missing database is **not** created by the service (`create-if-missing=false`): creating the store
database and the first System Admin is the separate first-run step (P-A2.3).

### Verified behaviour (real backend, Linux)

* Empty data folder + `SPRING_PROFILES_ACTIVE=demo`, `CLIXSELL_DB_CREATE=true`, `CLIXSELL_ADMIN_PASSWORD`
  in the environment, production arguments → profile `production`, **no database created**, start refused
  by `DatabaseLocationGuard`.
* Existing database + `SPRING_PROFILES_ACTIVE=demo` in the environment → profile `production`, health UP,
  no demo data added, graceful shutdown on Ctrl+C (SIGINT).

## Directory layout (for the installer, P-A2.4)

```
C:\Program Files\ClixSell\                 (administrators write; others read/execute)
  versions\1.0.0\{app,server,runtime}\    one folder per installed version (from a release folder)
  current  -> versions\1.0.0              the active version (junction, switched by the updater)
  service\ClixSellServer.exe + .xml       WinSW and the filled-in definition (outside versions\)
C:\ProgramData\ClixSell\                   never touched by uninstall or updates
  data\  keys\  backups\  logs\  config\  updates\
```

## Release package, layout 2

`Build-ClixSellRelease.ps1` now also writes `service\`: `ClixSellServer.exe` (WinSW 2.12.0),
`ClixSellServer.xml.template`, `ClixSellService.Common.ps1`, `New-ClixSellServiceConfig.ps1`,
`winsw.lock.json`, `WinSW-LICENSE.txt`, and records `layoutVersion: 2` and a `service` section in
`release.json`. All service files come from the **same commit** as the app and backend (the build
worktree). WinSW is downloaded from the pinned official URL (or `-WinSWPath` for offline builds) and must
match the pinned size and SHA-256; the staged template is filled for both network modes and must pass
validation, and an unsafe input (data inside the program folder) must be refused — else the build stops.

The verifier requires the service files for layout 2 and checks the WinSW hash against `release.json`,
`service\winsw.lock.json` and the repository's pin. Layout-1 releases (P-A2.1, e.g.
`ClixSell-Release-1.0.0-cdf749e`) remain valid. A filled-in `ClixSellServer.xml`,
`clixsell-client.json` or `installation.json` is forbidden in any release.

**Code signing:** WinSW 2.12.0 is published **unsigned** (no Authenticode certificate). The SHA-256 pin
proves the exact bytes, not the publisher. ClixSell's own Authenticode signing (later phase) must sign
the shipped copy, and the updater must verify ClixSell's own signatures, not WinSW's.

## Compatibility with the future installer and automatic updates (design, not implemented)

* **Installer (P-A2.4, Inno Setup):** copies a layout-2 release to `versions\<version>`, creates
  `current`, fills the definition with `New-ClixSellServiceXml` (validated), creates ProgramData folders
  with ACLs for `NT SERVICE\ClixSellServer`, registers the service with WinSW, adds the firewall rule only
  in multi-cashier mode, creates the desktop shortcut; cashier mode installs `app` only. Uninstall removes
  programs and the service, never ProgramData.
* **Distribution:** releases are built by GitHub Actions from a tag and published as GitHub Releases
  **only after owner approval**; a push to a branch never reaches stores. Each release has a manifest
  (version, build, `schemaLatest`, minimum versions, file SHA-256s, channel, expiry, monotonic sequence)
  signed with an **offline Ed25519 release key** that never lives in the repository, the CI or the
  stores; stores trust only the embedded public key. Authenticode signatures on the binaries are checked
  in addition.
* **Updater service (separate, later):** downloads when the internet is available; rejects unsigned,
  expired, older-sequence, wrong-channel, corrupted (hash) or incompatible releases; installs only in a
  maintenance window when no sale/payment is in progress (backend "maintenance state" endpoint, a later
  approved backend change); stops `ClixSellServer` gracefully through the Service Control Manager,
  makes a verified backup, installs the new `versions\<v>`, switches `current`, starts the service and
  checks `/api/health` and the version; on failure before any migration it switches `current` back;
  after a migration it never downgrades automatically (the database schema is newer than the old
  programs) — recovery is an explicit restore. The previous version folder stays until the next update.
  Without internet nothing changes: local sales continue.
* Why S2 already fits this: fixed service name; executable and JAR resolved through `current` (switching
  versions needs no service re-registration); data, keys and logs outside the program folder;
  graceful stop proven; production flags on the command line; release layout and hashes machine-checked.

## Windows checks still needed (owner)

See the S2 results report: preview the definition with `New-ClixSellServiceConfig.ps1`, build a layout-2
release with `Build-ClixSellRelease.ps1`, verify it, and verify the old P-A2.1 release still validates.
Registering `ClixSellServer` with the virtual account and the ProgramData ACLs is S3 (needs approval).
