# ClixSell POS — Automatic updates (design, status, owner decisions)

Status: **development / test only.** No production signing key exists, the built-in production trust list is
empty, and the updater is NOT installed by `ClixSell_Setup.exe` yet. No installation can be updated by anything in
this branch.

## 1. Pieces

| Piece | Where | What it does |
|---|---|---|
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
in-flight requests) -> BACKED_UP: copy clixsell.db(+wal/shm) while stopped, SHA-256 verified, SQLite header,
".incomplete" until verified -> SWITCHING: "current" junction -> new version -> SWITCHED -> start -> health
   healthy                 -> install-state.json updated, sequence recorded, DONE
   unhealthy, same schema  -> ROLLING_BACK -> old version, start, health -> ROLLED_BACK (never retried)
   unhealthy, schema grew  -> NO automatic downgrade (the database may be migrated): service left STOPPED,
                              FAILED_NEEDS_ATTENTION with the backup path; further updates blocked until a person acts
```
* Stop fails → service started again, nothing changed (ABORTED). Backup fails → restarted, nothing changed.
  Switch fails → switched back, restarted.
* The previous version folder is never modified or deleted.
* **Power failure**: the journal is written atomically before each step; `recover` (run at updater start) finishes
  or undoes the step it finds (STAGED/STOPPING/BACKED_UP → previous version restarted; SWITCHING → inspects the
  junction; SWITCHED → health check then finish / rollback / needs attention; ROLLING_BACK → completes it).
* **One updater at a time**: OS file lock `updates\updater.lock` (released by the OS even after a crash).
* **Cashier computers**: app only, no service, no database; waits until the server reports a compatible build;
  the switched version is used from the next app start (running app keeps its files).

## 4. Known limits / blocked (documented, not worked around)

1. **No production signing key** — owner creates it offline (`keygen --environment production`), keeps the private
   key off GitHub/CI, and its PUBLIC key is added to `trusted-keys.json` in an approved change. Until then
   production updates are impossible by design.
2. **Updater not wired into the installer** — needs an owner decision: a `ClixSellUpdater` service (LocalSystem,
   because it must stop/start services and write Program Files) or a scheduled task; check interval; the
   installer change. Nothing installs it today.
3. **Cashier computers cannot learn the server build**: `/api/health` deliberately reveals no version and the
   readiness endpoint is loopback-only, so cashier updates always wait (WAIT_FOR_SERVER, fail closed) until an
   owner-approved way to publish the server build on the store network exists.
4. **Whether a migration actually ran** is not observed by the updater (no SQLite driver); any schema increase is
   treated as "possibly migrated" (no auto rollback). Restoring the backup is a manual, support-led step.
5. **Readiness race**: a sale started between the readiness check and the stop is finished by Spring's graceful
   shutdown (30 s); a request arriving after that fails and the app shows an error (the cart is kept client-side).
6. **Installer record**: `ClixSell_Setup.exe` refuses older builds/schemas using HKLM\Software\ClixSell `Build`/`Schema`.
   The updater writes `Schema` BEFORE a schema-raising version can start (aborts if it cannot) and
   Version/VersionDir/Build/Schema after a verified update (reg.exe, 64-bit view) — tested with a fake; real
   registry writes need Windows with administrator rights (the future updater service).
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
