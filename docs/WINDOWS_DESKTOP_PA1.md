# ClixSell POS as a native Windows desktop app — P-A1 (proof of concept)

Status: **P-A1 proof of concept on branch `feature/windows-native-pa1`.** This is not the commercial
installer (`ClixSell_Setup.exe`), not a Windows service, and not the update system: those are later,
separately approved phases. Nothing here changes the backend, the database or its migrations.

## What P-A1 adds

| Part | Where | What it does |
|---|---|---|
| Windows platform | `windows/` | Flutter Windows runner: `ClixSellPOS.exe`, window title "ClixSell POS", ClixSell icon, minimum window 1024×640, centred first size 1366×800 (smaller on small screens), one window per Windows user (a second click brings the open window to the front), version info "ClixSell POS". |
| Runtime server address | `lib/desktop/desktop_config.dart` | `clixsell-client.json` instead of an address fixed at build time. |
| Server connection / start | `lib/desktop/server_launcher.dart`, `desktop_startup_io.dart` | Uses a running server; on the store's main computer (only if configured) starts the bundled server without a console window, once; never on a cashier computer. |
| Start screen | `lib/screens/startup/server_gate.dart`, `lib/l10n/startup_strings.dart` | "Connecting…", "Starting the store server…", and plain Arabic/English errors with "Try again". Then the unchanged app. |
| Test package tools | `tools/windows_pa1/` | Build script for a Windows test package, a stop script, example settings files. |

On the **web** nothing changes: `loadDesktopStartup` is a stub there (conditional import), the app keeps
`API_BASE_URL`, and the web build contains none of the desktop code. Phones (the Android branch) are
excluded too (`loadDesktopStartup` returns null on Android/iOS).

## The two modes (`clixsell-client.json`)

Mode A — store's main computer (server + database here):

```json
{
  "mode": "store-server",
  "serverUrl": "http://localhost:8080/api",
  "server": {
    "autoStart": true,
    "java": "runtime/bin/javaw.exe",
    "jar": "server/clixsell-backend.jar",
    "database": "C:/ProgramData/ClixSell/data/clixsell.db",
    "logFile": "C:/ProgramData/ClixSell/logs/server.log",
    "arguments": ["--clixsell.backup.dir=C:/ProgramData/ClixSell/backups"]
  }
}
```

Mode B — cashier computer (connects to the main computer, never starts a server):

```json
{ "mode": "cashier", "serverUrl": "http://192.168.1.20:8080/api" }
```

Where the app looks (first match wins): `--config=<file>` on the command line → the
`CLIXSELL_CLIENT_CONFIG` environment variable → `clixsell-client.json` next to `ClixSellPOS.exe` →
`%ProgramData%\ClixSell\config\clixsell-client.json`. Without a file: `http://localhost:8080/api`,
never started by the app. Relative paths are relative to the file's folder.

Rules enforced when the file is read (a broken file is shown on the start screen; it is never replaced
by defaults): `serverUrl` must be `http(s)://host[:port][/path]` (no credentials or query; `/api` is
added when there is no path); `autoStart` only for `localhost`/`127.0.0.1`; `database` is required for
`autoStart`; `environment` may not set `CLIXSELL_ADMIN_PASSWORD`, `CLIXSELL_DB_CREATE` or
`CLIXSELL_DB_PATH`. A UTF-8 byte order mark is accepted.

## Server lifecycle in P-A1

1. `GET <serverUrl>/health` (3 s). `{"status":"UP"}` → use it. **Nothing is started** when a server
   answers (no duplicates); the server's own `ServerProcessLock` also refuses a second server on the
   same database.
2. Cashier computer, or `autoStart` false → "cannot reach the main computer" / "server not running"
   and "Try again".
3. Store computer with `autoStart`: checks that Java, the jar and the database folder exist (else a
   clear message, nothing started), then starts
   `javaw.exe -jar clixsell-backend.jar --server.port=<port> --logging.file.name=<log> <arguments>`
   **detached** (no console; it keeps running when the app closes, because other cashiers use it),
   with `CLIXSELL_DB_PATH=<database>`. `CLIXSELL_ADMIN_PASSWORD`, `CLIXSELL_DB_CREATE` and another
   `CLIXSELL_DB_PATH` are **removed** from the inherited environment (not set to empty, which would
   override the server's defaults). It waits up to 120 s for `/health`.
4. "Try again" within 10 minutes after the app started the server waits for that server again instead
   of starting another one.

The server is never stopped by the app. In P-A1 the test server is stopped with
`tools/windows_pa1/Stop-PA1-Server.ps1` (forced stop; demo database only).

### Windows service (investigated, not installed)

For the commercial product the server on the main computer should be a **Windows service**
(automatic start with Windows — not delayed, see docs/WINDOWS_REAL_TEST_FIXES.md —, restart on failure, runs before anyone logs in, dedicated low-privilege
account such as `NT SERVICE\ClixSellServer`, stopped gracefully by Windows). Options:

* **WinSW** (MIT, one small exe + XML): simplest. Whether its stop reaches Spring's graceful shutdown
  (rather than ending the process) must be verified on Windows in the installer phase. Recommended
  candidate.
* **Apache Commons Daemon procrun** (Apache 2.0): mature, JVM-in-process mode; more configuration.
* `sc.exe create` with plain `java.exe`: not suitable (java is not a service executable).

The app's launcher stays useful with a service: it finds the running service (step 1) and starts
nothing. With a service, `autoStart` should be `false` (the app must not compete with Windows).
Recommended additions for the installer phase (backend, separate approval): `server.shutdown=graceful`
and a version endpoint for the update system.

### Bundled Java runtime (jlink)

`jlink --add-modules ALL-MODULE-PATH --strip-debug --no-header-files --no-man-pages` makes a private
runtime from JDK 21; measured on Linux: 94 MB with `--compress=zip-6`, starts a jar with an empty
environment. `javaw.exe` from that runtime has no console window. A smaller module list (jdeps) and the
runtime's own security updates belong to the installer/update phases. Customers do not install Java.

## Windows platform behaviour (from the code; to be confirmed on Windows)

| Function | Windows desktop |
|---|---|
| Plugins | `file_picker` → `windows_file_picker` (Win32 dialogs; `saveFile` writes the bytes itself); `shared_preferences` → `shared_preferences_windows`; `url_launcher` → `url_launcher_windows`; `path_provider_windows`; `http`, `qr_flutter`: pure Dart. No `dart:html` / `package:web` in `lib/`. |
| Receipt printing | Unchanged: opens the server's receipt page (`/r/…`) in the default browser, which prints it. Works, but shows a browser. Direct printing from the app (e.g. the `printing` package, a new dependency) is a later decision. |
| Barcode scanner | Keyboard-wedge scanners type into the focused search field + Enter, as on the web. Nothing platform-specific. |
| CSV import/export, backup download | Native open/save dialogs (`kIsWeb` branches already handle desktop). |
| Local settings (language, open cart) | `shared_preferences` JSON file under `%APPDATA%\ClixSell\ClixSell POS\` (from the version info). Per Windows user. No login token is stored (as before). |
| Keyboard shortcuts | The app defines none; text fields, Tab, Enter and Esc in dialogs behave as in Flutter on any platform. |
| Resizing | Free resizing and maximise; minimum 1024×640 logical pixels (DPI-scaled). At 1024 px wide the POS page scrolls horizontally — the same pre-existing behaviour as in the browser. |
| CORS | Not used by native apps: no `CLIXSELL_CORS_ORIGINS` needed for cashier computers. |

## Database location and safety

* P-A1 test package: its own demo database in `demo-data\` of the package (demo profile). No real data.
  Its server listens on `127.0.0.1` only (`--server.address=127.0.0.1`) because the demo profile has
  publicly known passwords; `-AllowLan` (cashier test on a second computer) opens it to the store network.
* Network exposure (commercial): Spring Boot listens on all interfaces unless `server.address` is set.
  The main computer must be reachable on the store network only: firewall rule for the Private profile
  and the ClixSell port, never Public; cashier-only installations need no inbound rule.
* Commercial (installer phase, proposal): `C:\ProgramData\ClixSell\data\clixsell.db`, outside
  `Program Files`, so uninstalling or updating the app never touches it. NTFS: full control for the
  service account and Administrators only; cashiers' Windows accounts have no access (they use the API).
  Backups in `C:\ProgramData\ClixSell\backups` (existing VACUUM INTO backups before migrations, the
  System Admin backup) plus an external copy; restore with the existing `restore` tool.
* `DatabaseLocationGuard` still refuses to create a database unless explicitly allowed; the client file
  cannot allow it.

## Building on Windows

Requirements: Windows 10 22H2 or 11 (64-bit); Flutter 3.47.9 (`flutter config --enable-windows-desktop`);
Visual Studio 2022 with "Desktop development with C++" (MSVC v143, Windows 10/11 SDK, CMake tools);
JDK 21 (only to make the runtime with jlink); Git. `flutter doctor` must show "Visual Studio" ✓.

```
git checkout feature/windows-native-pa1
flutter pub get --enforce-lockfile
flutter build windows --release
```

Output: `build\windows\x64\runner\Release\ClixSellPOS.exe` (with `flutter_windows.dll`, plugin DLLs and
`data\`; the whole folder is needed). For a complete test package with the bundled runtime and the
server: `tools\windows_pa1\Build-PA1-TestPackage.ps1 -CreateShortcut` (see the script header).

## Not done in P-A1 (by design)

Installer, Windows service installation, firewall rules, code signing, automatic updates, HTTPS on the
store network, graceful-shutdown/backend changes, direct receipt printing, any migration.

## Points that keep future updates easy

* App, server and runtime are separate folders → each can be replaced in a versioned folder later.
* The store database and settings are outside the app folder (commercial layout) → updates never touch
  them.
* One configuration file per computer, no secrets in it.
* The app never stops the server → an updater can stop the service in a maintenance window without
  the app fighting it; the start screen already handles "server not running yet".
* `version: 1.0.0+1` in `pubspec.yaml` is written into the exe's version info (FILEVERSION).
