# ClixSell POS — Automatic updates (design, status, owner decisions)

Status: **development / test only.** No production signing key exists and the built-in production trust list is
empty. `ClixSell_Setup.exe` (TEST BUILD) now installs the updater service on store server and cashier computers, but
without an approved production key it makes **no network request at all** (it logs "automatic updates are DISABLED").
Only a TEST installation (set up with `/UPDATECONFIG` + `/UPDATETRUST`) accepts TEST-signed updates.

## 1. Pieces

| Piece | Where | What it does |
|---|---|---|
| Update gate | `UpdateGateController.java`, `WriteActivityTracker.java` | `POST /api/system/update-gate` (loopback only, header `X-ClixSell-Update-Token` = the random token the server writes at every start to `ProgramData\ClixSell\data\update-gate.token`). `close` checks "no write in progress, quiet period over, no open cash shift" and starts refusing new writes (503 `UPDATE_IN_PROGRESS`, nothing saved) **in one locked step**; lease 60–1800 s (updater: 15 min); `open` releases it. Fixes the readiness → stop race. |
| Compatibility | `CompatibilityController.java` | `GET /api/system/compatibility` (public, no secrets): `{product, build, apiLevel}` from `release.json`; cashier updaters wait until the server build ≥ `minServerBuildForClients`. |
| Updater service | `ServiceLoop.java`, `tools/windows_service/ClixSellUpdater.xml.template` | Windows service `ClixSellUpdater` (WinSW, `NT SERVICE\ClixSellUpdater`): start-up repair, first check after 5 min, then every **6 h** (−10 % jitter; settings 1–24 h), retry 30 min after a deferral; exits 75 after installing so Windows restarts it on the NEW updater. |
| Update readiness | `backend/.../system/UpdateReadinessController.java`, `WriteActivityTracker.java` | `GET /api/system/update-readiness`, answers **only 127.0.0.1/::1** (others: 404). `safeToUpdate` is false while a cash shift is OPEN, while any POST/PUT/PATCH/DELETE under `/api/` is in progress, or within the quiet period (default 600 s) after the last one. Reports `serverVersion`, `schemaVersion`. |
| Updater | `updater/` (plain Java 17, no dependencies) | Signed-manifest check, policy, download, staging, install orchestration, recovery. Runs on the release's own Java runtime. |
| Release tools | `clixsell-updater.jar keygen / manifest / sign / verify / verify-package` | Used by the owner offline (production) and by CI with throw-away TEST keys. |
| CI | `.github/workflows/windows-installer.yml` | Updater tests on Linux and Windows (real junctions), test-key signing check, real package check, UNSIGNED release-candidate artifact. |

## 2. Trust model

* **Manifest** `clixsell-manifest.json` (strict JSON: unknown/missing/duplicate field = rejected): product,
  `environment` (test|production), channel, `sequence`, version, build, schema, source commit, `releasedAt`,
  `expiresAt`, `minUpdaterVersion`, `minInstalledBuild`, `minServerBuildForClients`, `versionDir`, and the package
  (file, **https** URL, exact size, SHA-256, SHA-256 of its `release.json`).
* **Signature** `clixsell-manifest.json.sig`: Ed25519 over the exact manifest bytes, with the key id
  (first 16 hex chars of SHA-256 of the public key).
* **Trust store**: production public keys are compiled into the updater (`trusted-keys.json`) — currently **empty**,
  so production installations accept nothing (fail closed). Test keys can only be added by a TEST installation
  (`updater.json` with `"environment":"test"` and `testTrustFile`; the config folder is administrator-writable only).
  A manifest is accepted only when key environment = manifest environment = installation environment, so a
  **test-signed update can never install on a production computer** (tested, and re-checked in every CI run).
* **Checks in order**: signature → environment → product → channel → validity window (10 min clock skew) → policy:
  not the installed build (no update), build must increase (anti-downgrade), sequence must exceed the last
  installed sequence (anti-replay), schema must not decrease, `minInstalledBuild`, `minUpdaterVersion`, cashier:
  server must already run `minServerBuildForClients` → not previously failed here.
* **Package**: downloaded only after the manifest is verified, into `ProgramData\ClixSell\updates\downloads`
  (never into `data\`), HTTP Range resume of a `.partial` file, retries with back-off, never more bytes than
  signed, size + SHA-256 must match or the file is deleted. Extracted into `versions\<dir>.staging` with zip-slip,
  absolute-path, duplicate, size and count limits; `release.json` must be the signed one and describe the signed
  release; **every file** must match `SHA256SUMS` (no missing, no extra); no database, key, log or local settings
  file may be inside. Only then is it renamed to `versions\<dir>`.
* **Feed**: GitHub "latest release" API (drafts and pre-releases are never returned) or a configured https URL.
  The feed is not trusted; everything it returns passes the checks above.

## 3. Install orchestration (store server computer)

```
readiness (fail closed) -> journal STAGED -> STOPPING: graceful service stop (WinSW Ctrl+C, Spring finishes
in-flight requests) -> BACKED_UP: clixsell.db copied while stopped (refused if a non-empty -journal/-wal shows it
was not closed cleanly), SHA-256 verified, SQLite header, PRAGMA integrity_check of the COPY ("db-check" of the
installed release, or of the new release when the installed one is older), ".incomplete" until verified
-> SWITCHING: "current" junction -> new version (current.new made first, then renamed) -> SWITCHED -> start -> health
   healthy                 -> install-state.json updated, sequence recorded, DONE
   unhealthy, same schema  -> ROLLING_BACK -> old version, start, health -> ROLLED_BACK (never retried)
   unhealthy, schema grew  -> NO automatic downgrade (the database may be migrated): service left STOPPED and
                              HELD, FAILED_NEEDS_ATTENTION with the backup path; further updates blocked until a
                              person acts (see "Failed update that changed the database")
```
* Stop fails → service started again, nothing changed (ABORTED). Backup fails → restarted, nothing changed.
  Switch fails → switched back, restarted. In every such case the update gate is opened again at once.
* **Previous version slow to come back** (same schema or database untouched): journal `RESTARTING`, the service
  retries the restart every **5 minutes** (not at the next 6-hour check) until it is healthy.
* **Unexpected exception** after the gate closed: the journal's repair runs at once (restart, gate opened); sales are
  never left blocked for the 15-minute lease.
* **Missing `current` link** (power cut in the instant between removing and renaming it): the updater service runs
  from its own version folder (`versions\<dir>\...`, repointed by the updater itself after a verified update), so it
  still starts, puts the link back (install-state / journal) and starts the server (`start-up repair: REPAIRED`).
* The previous version folder is never modified or deleted.
* **Power failure**: the journal is written atomically before each step; `recover` (run at updater start) finishes
  or undoes the step it finds (STAGED/STOPPING/BACKED_UP → previous version restarted; SWITCHING → inspects the
  junction; SWITCHED → health check then finish / rollback / needs attention; ROLLING_BACK → completes it).
* **One updater at a time**: OS file lock `updates\updater.lock` (released by the OS even after a crash).
* **Cashier computers**: app only, no service, no database; waits until the server reports a compatible build;
  the switched version is used from the next app start (running app keeps its files).

### Failed update that changed the database (FAILED_NEEDS_ATTENTION + server hold)

The new version raised the schema and never became healthy. The database may be partly or fully migrated, so it is
never put back automatically. The updater stops the server and writes `serverHold` into
`ProgramData\ClixSell\config\install-state.json`; the store server (its service passes
`--clixsell.update.install-state-file`) then **refuses to start** (exit 78, message "ON HOLD" in the server log):
not with Windows, not by service recovery, not by a person clicking Start. Nothing is deleted.

Administrator (elevated PowerShell; `<V>` = the version folder the updater runs from, see `service\ClixSellUpdater.xml`):
```
$u = "C:\Program Files\ClixSell\versions\<V>"
& "$u\runtime\bin\java.exe" -jar "$u\updater\clixsell-updater.jar" status --app-dir "C:\Program Files\ClixSell" --data-dir C:\ProgramData\ClixSell
Stop-Service ClixSellUpdater
# a) only slow / cause fixed: start the NEW version again (waits up to --health-seconds, default 600)
& "$u\runtime\bin\java.exe" -jar "$u\updater\clixsell-updater.jar" resolve --action retry-new --app-dir "C:\Program Files\ClixSell" --data-dir C:\ProgramData\ClixSell
# b) back to the previous version WITH the verified pre-update backup (the previous version's own offline restore
#    tool; the migrated database is kept as data\clixsell-before-restore-<time>.db; sync gets a new epoch, off)
& "$u\runtime\bin\java.exe" -jar "$u\updater\clixsell-updater.jar" resolve --action restore-backup --confirm RESTORE --app-dir "C:\Program Files\ClixSell" --data-dir C:\ProgramData\ClixSell
Start-Service ClixSellUpdater
```
c) Or run setup of a newer, fixed release (same or newer schema): setup clears the hold and marks the journal
`RESOLVED` when it succeeds. Setup of an older release stays refused (registry Schema).

## 3a. Installer integration and privileges

Setup (administrator, once per install/upgrade; this is the ONLY elevated step) does, in this order:
1. `PrepareToInstall` (before ANY file is copied): stops `ClixSellUpdater`; then the helper of the new release
   (`-Action Prepare`) refuses while another update/recovery holds `updates\updater.lock`, repairs an interrupted
   automatic update with the installed updater (`recover`), and on a store server stops a running server ONLY through
   the update gate (`quietSeconds` 60: no open cash shift, no write in progress, no sale in the last minute). Refused →
   setup ends with the reason and nothing changed; the updater is started again.
2. Copies the release (store server: `server\`; every mode: `app\`, `runtime\`, `service\`, `updater\`). A version
   folder is immutable: files already there are never replaced (`onlyifdoesntexist`); the helper verifies the whole
   folder against its SHA256SUMS and the pre-install database copy with SQLite (`db-check`).
   If setup ends before configuring (cancelled, copy error), `DeinitializeSetup` starts the server and updater again.
   If the helper fails after it stopped the server: before the new version started → previous version current
   again and started; after a schema-changing version started and failed → stopped and HELD (never a downgrade).
3. Helper `Install-Updater`: copies the pinned WinSW as `service\ClixSellUpdater.exe`, writes the validated
   definition, registers the service and verifies it runs as `NT SERVICE\ClixSellUpdater`, then grants:

| Object | Right | Why |
|---|---|---|
| `Program Files\ClixSell\versions` | Modify | unpack new version folders (old ones are never changed) |
| `Program Files\ClixSell` (this folder only) | Add subfolder | create the `current` link |
| `current` link (not its target) | Delete | switch the link (the updater's own link: CREATOR OWNER) |
| `ProgramData\ClixSell\updates` | Modify; Administrators/SYSTEM full; **server account none** | downloads, journal, lock, log |
| `ProgramData\ClixSell\config` | Read | settings, server address |
| `config\install-state.json` (file only) | Modify | record the installed version (rewritten in place) |
| `service\ClixSellUpdater.xml` (file only; no right to create files in `service\`) | Modify | run the newly installed updater (only the version folder name is changed) |
| `HKLM\Software\ClixSell` | Query + set values | setup's downgrade guard (Build/Schema/Version) |
| server only: `data` | Read | copy the database for the backup, read the gate token |
| server only: `backups` | Modify | pre-update backup |
| server only: service `ClixSellServer` | start, stop, query (`RPWPLCLORC`) | stop before / start after switching |

   Never: the `keys` folder, logs, other services, LocalSystem, firewall, passwords.
4. After setup has written its own registry record, `-Action StartUpdater` starts the service (so setup can never
   overwrite a newer record written by the updater).
5. Uninstall removes the updater service first, then the server service, then all version folders (program files
   only). `C:\ProgramData\ClixSell` is never touched.

Unattended TEST installs: `/VERYSILENT /SUPPRESSMSGBOXES /MODE=server|cashier [/ADMINPASSWORDFILE=] [/SERVERHOST= /SERVERPORT=]
[/UPDATECONFIG=updater.json /UPDATETRUST=test-trust.json]`. The helper refuses a configuration whose environment is not
`test` and a trust file with a non-test key.

## 3b. Windows end-to-end test (GitHub Actions, disposable runner)

`tools/windows_autoupdate_e2e/Test-AutoUpdateE2E.ps1`, job `autoupdate-e2e` (Server and Cashier). Release A is the
real build of the commit; B/C/E are derived from it (release.json + SHA256SUMS) and signed with a throw-away TEST key
created and deleted in the job; the feed is `python -m http.server` on 127.0.0.1. Scenarios: open shift → DEFERRED;
recent writes → DEFERRED; gate token/403/503/reopen; A→B INSTALLED (data, keys, settings, verified byte-identical
backup, registry, least-privilege ACLs re-checked); broken C → ROLLED_BACK and never retried; simulated power failure
(journal STOPPING) → repaired at start-up; broken schema-raising E → FAILED_NEEDS_ATTENTION, server left stopped, setup
of an older release refused; cashier: production config → DISABLED (no request), waits for the server build, then
INSTALLED; uninstall keeps store data byte-identical. The test machine shortens the server's quiet period to 15 s
through the service environment (test only). No release E performs a real migration (its server is deliberately broken).
Graduation stabilization adds: manual setup refused while a cash shift is open (M-01); a setup that fails after it
stopped the server restores the running installation (H-05); same-version setup with an interrupted update repaired
first, no file replaced, folder and backup verified (M-02/M-03/M-04); the updater service repointed to B after the
update; a removed `current` link repaired at updater start (H-01, both modes); the held server refuses to start even
with the older working program pointed at the database, and `resolve --action restore-backup` returns to B (H-02).

## 4. Known limits / blocked (documented, not worked around)

1. **No production signing key** — owner creates it offline (`keygen --environment production`), keeps the private
   key off GitHub/CI, and its PUBLIC key is added to `trusted-keys.json` in an approved change. Until then
   production updates are impossible by design.
2. **Updater wired into the installer** (section 3a) with a virtual account, not LocalSystem. Verified only on
   GitHub's disposable Windows runners; not yet on a real store computer or with antivirus other than Defender.
3. **Cashier compatibility**: solved with `GET /api/system/compatibility` (reveals only the product and build).
4. **Whether a migration actually ran** is not observed by the updater (no SQLite driver); any schema increase is
   treated as "possibly migrated" (no auto rollback). Restoring the backup is a manual, support-led step.
5. **Readiness race**: fixed by the update gate (check + write refusal in one locked step). A write refused with
   503 `UPDATE_IN_PROGRESS` saved nothing; the app shows the server's message and the cart stays in the app.
   Requests already running when the gate closes are finished by Spring's graceful shutdown (WinSW stop timeout 45 s).
6. **Installer record**: `ClixSell_Setup.exe` refuses older builds/schemas using HKLM\Software\ClixSell `Build`/`Schema`.
   The updater writes `Schema` BEFORE a schema-raising version can start (aborts if it cannot) and
   Version/VersionDir/Build/Schema after a verified update (.NET registry API with only SetValue/QueryValues, 64-bit view) — tested with a fake; real
   registry writes are granted to the updater service by setup (QueryValues + SetValue on that key only).
7. **App/server API compatibility** across one release (old app → new server) must be maintained by releases.

## 5. Release pipeline

```
push to feature branch -> CI: Flutter analyze/tests, updater tests (Linux + Windows), backend tests, Windows
release + installer build, Defender scan, test-key signing check, real-package check
-> artifact: UNSIGNED release candidate zip + sha256  (no installation accepts it)
-> owner review/testing on a test VM
-> owner, OFFLINE: manifest --environment production --channel stable --sequence N --url <release asset URL>;
   sign --key <offline key>; verify-package
-> owner creates the GitHub release (draft), uploads zip + manifest + .sig, then publishes it as "latest"
-> only then do production installations see it
```
A normal push can never reach customers: CI has no production key and no write permission, and the
updater rejects anything not signed by a production key.

## 6. Download trust (code signing) review

* **Authenticode** signing of `ClixSell_Setup.exe`, `ClixSellPOS.exe`, plugin DLLs, WinSW copy and scripts is
  what Chrome Safe Browsing / SmartScreen reputation is tied to. It is independent of the update signature
  (Ed25519) above; both are needed.
* **Microsoft Artifact Signing** (formerly *Trusted Signing*): Azure subscription, Basic/Premium tiers
  (5,000 / 100,000 signatures a month), billed from account creation; identity validation required — eligibility
  (organisation vs individual, country) must be checked on Microsoft Learn at decision time.
* **OV / EV certificates** from a CA: yearly cost, private key on a hardware token/HSM. Reputation still builds
  over time.
* **SignPath Foundation**: free signing for qualifying open-source projects, subject to their review.
* **MSIX / Microsoft Store**: services are supported only from Windows 10 2004, only under LocalSystem /
  LocalService / NetworkService (our least-privilege `NT SERVICE\ClixSellServer` virtual account is not), need
  restricted capabilities, and no external dependencies — a redesign; not recommended now.
* **GitHub Releases** as the distribution point: stable https URLs on github.com (better reputation than
  artifact blob links), and the updater's "latest" feed excludes drafts/pre-releases.
No purchase, registration or signing was done.
