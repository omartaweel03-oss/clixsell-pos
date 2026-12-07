# ClixSell POS — Windows installer `ClixSell_Setup.exe` (P-A2.3, TEST BUILD)

Status: **branch `feature/windows-installer-pa23`** (on top of S2 and S1). Source, build script and tests.
The installer can only be compiled and run on Windows (Inno Setup 6.3+); it is a **test build**: not code
signed, not approved for real stores. Nothing here changes the backend, the app, the database or migrations.

## Files (`tools/windows_installer/`)

| File | Purpose |
|---|---|
| `ClixSell.iss` | Inno Setup script: pages, files, shortcuts, checks, uninstall |
| `ClixSellSetupHelper.ps1` | runs on the target PC during setup/uninstall (`InstallServer`, `InstallCashier`, `Uninstall`) |
| `Build-ClixSellInstaller.ps1` | verifies a layout-2 release folder and compiles `ClixSell_Setup.exe` |
| `test/windows_installer_pa23_test.dart` | data-protection and safety rules of the installer source |

## Build (owner's Windows PC)

```
powershell -ExecutionPolicy Bypass -File tools\windows_installer\Build-ClixSellInstaller.ps1 -ReleasePath C:\ClixSell\release\ClixSell-Release-1.0.0-6990810
```

Verifies the release (layout 2, every SHA-256, no database/key/log/settings files), takes version, build,
commit and schema from `release.json`, requires Inno Setup 6.3+, writes
`C:\ClixSell\installer\1.0.0-6990810\ClixSell_Setup.exe` + `.sha256` + `INSTALLER-BUILD.txt`.

## What setup does

Common: 64-bit Windows 10 1809+ / 11, administrator, "TEST BUILD" in the welcome page, title, version
info and the Apps list; programs in `C:\Program Files\ClixSell\versions\<version>-<commit7>\` with a
`current` junction; desktop (optional, ticked) and Start-menu shortcuts point to `current\app\ClixSellPOS.exe`.
Refuses: a `ClixSellServer` service that is not this installation's; an older build or database schema
than the installed one.

**Store server**
1. Asks whether cashier computers will connect (default **no** → the server listens on `127.0.0.1` only;
   yes → `0.0.0.0`, but setup does **not** change the firewall: it shows the exact Private/LocalSubnet rule
   for the owner to add).
2. Only when no store database exists: asks the `sysadmin` password (8–72 printable ASCII characters, not a
   published demo password — the backend's own rules).
3. Helper: refuses machine-wide `CLIXSELL_*`/`SPRING_PROFILES_ACTIVE` variables; checks the WinSW hash;
   stops an existing service gracefully; **copies an existing database to `backups\pre-install-…db` and
   checks the copy byte for byte before anything else**; points `current` at the new version; writes the
   service definition with `New-ClixSellServiceXml` (S2 validation); registers `ClixSellServer` and
   checks it runs as `NT SERVICE\ClixSellServer` (else removes it); creates a NEW database + first admin
   only when none exists (one-time run on 127.0.0.1 with the production profile; the password is passed
   through a file in setup's private temp folder that is deleted before Java starts, then only in that
   process's environment; the run ends once the admin's login works); sets ACLs (data, keys, backups, logs,
   updates: Administrators + SYSTEM full, the service account modify, nobody else; config: users read);
   writes the app settings only if none exist; starts the service and waits for `/api/health` = UP.
4. If the new version does not become healthy: with the same schema it switches `current` back to the
   previous version; otherwise it stops and reports (no automatic downgrade of a possibly migrated DB).

**Cashier computer**: app only (no server, runtime, service or database); writes
`clixsell-client.json` (`mode: cashier`, `http://<address>:<port>/api`) only if no settings exist;
refuses if this PC runs the `ClixSellServer` service. Local sales need the store server and the network.

**Uninstall**: stops and unregisters the service, removes the `current` link (link only) and the files
setup created in the program folder. **`C:\ProgramData\ClixSell` is never touched** (database, keys,
backups, settings, logs); the Apps entry is removed.

Not done by setup (by design): firewall changes, LocalSystem, demo settings, database migration outside the
backend's own backed-up migrations, deleting or overwriting store data.

## Automatic updates — architecture to build later (not implemented)

* **Publishing:** GitHub Actions builds a tagged commit (release folder + installer + update package) and
  creates a **draft**; only the owner publishes it. Pushes to branches never reach stores.
* **Trust:** a release manifest (version, build, channel, `schemaLatest`, minimum app/server/schema
  versions, each file's SHA-256, size, expiry, monotonically increasing sequence) signed with an **offline
  Ed25519 release key** (not in the repository, CI or stores); stores embed only the public key. Binaries
  also carry ClixSell's Authenticode signature (code signing certificate still to be obtained).
* **Updater service** (separate, least privilege): downloads into `ProgramData\ClixSell\updates\` when
  online; rejects unsigned, expired, replayed (lower sequence), wrong-channel, corrupted or incompatible
  packages; installs to a NEW `versions\<v>` folder (never in place).
* **When:** only in a maintenance window and only when the backend reports a safe state (no payment in
  progress, no unfinished sale being saved; open cash shifts survive restarts) — needs a small approved
  backend "maintenance state" endpoint.
* **How:** graceful service stop through the Service Control Manager → verified database backup →
  switch `current` → start → `/api/health` + version check. Failure before any migration → switch back;
  after a migration → no automatic downgrade, an explicit restore from the pre-update backup.
  The previous version folder stays until the next successful update.
* **Offline:** nothing changes; local sales continue.

## Production blockers (before any real store)

Code signing certificate (setup, app, WinSW copy); clean-VM test matrix passed; first-run `init` made a
backend command (instead of the one-time run) if approved; server-side Windows key-file ACL checks (S5);
local HTTPS decision; updater; owner approval of a production release process.
