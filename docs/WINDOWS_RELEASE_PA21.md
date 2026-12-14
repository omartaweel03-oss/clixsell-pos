# ClixSell POS — Windows release staging (P-A2.1)

Status: **P-A2.1, branch `feature/windows-release-pa21`.** Builds a versioned, self-checked release
*staging folder*. It is **not** the installer (`ClixSell_Setup.exe`, P-A2.4), not a Windows service
(P-A2.2) and not the update system (phase C). It changes no backend code, database or migration.

## Tools (`tools/windows_release/`)

| File | Purpose |
|---|---|
| `Build-ClixSellRelease.ps1` | Builds one commit into `ClixSell-Release-<version>-<commit7>\`. |
| `Verify-ClixSellRelease.ps1` | Read-only check of a staging folder (layout, forbidden files, every SHA-256, commit). |
| `Start-ClixSellStagingTrial.ps1` | Runs the staged app + server + runtime on a NEW demo database in a separate trial folder; `-Stop` stops its server. |
| `ClixSellRelease.Common.ps1` | Shared helpers, required layout, forbidden file names. |
| `runtime-modules-extra.txt` | Java modules added to the jdeps result (each justified). |
| `templates/` | Configuration templates copied to `config\` (no secrets). |

All scripts target Windows PowerShell 5.1 (Windows 10/11 default) and PowerShell 7.

## Staging layout

```
ClixSell-Release-1.0.0-<commit7>\
  VERSION                    key=value: version, build, channel, commit, schema, runtime, flutter
  release.json               the same + runtime module list, backend test summary, file hashes
  SHA256SUMS                 "<sha256>  <relative/path>" for every file except itself (sha256sum format)
  BUILD-VERIFICATION.txt     every check the build made, with its result
  THIRD-PARTY-NOTICES.txt    bundled licences (runtime\legal holds the full Java notices)
  app\                       ClixSellPOS.exe, flutter_windows.dll, plugin DLLs, data\ (Flutter release build),
                             Microsoft C++ runtime DLLs (app-local, Microsoft-signed; docs/WINDOWS_REAL_TEST_FIXES.md)
  server\clixsell-backend.jar
  runtime\                   jlink runtime (bin\java.exe, bin\javaw.exe, legal\, release)
  config\                    clixsell-client.store-server.json, clixsell-client.cashier.json, README.txt
```

Never in a staging folder (the build and the verifier reject them): `*.db`, journals, `*.server-lock`,
`*.key`, `*.pem`, `*.p12`, `*.pfx`, `*.jks`, `shared_preferences.json`, `*.log`, `.env`, `settings.xml`.

The future installer maps it to `C:\Program Files\ClixSell\versions\<version>\{app,server,runtime}`;
store data stays in `C:\ProgramData\ClixSell\` (see the P-A2 plan).

## What the build guarantees

1. **One exact commit.** `-Revision` (commit, branch or tag; default `HEAD`) is resolved to a hash and
   checked out into a fresh `git worktree`; the app and the backend are both built there. Uncommitted
   changes are never included; the worktree is verified clean.
2. **Verified source.** A release build requires the commit to be on GitHub (`origin`) or tagged.
   `-DevBuild` (development only) allows unpublished commits and `-SkipBackendTests`; the result is
   marked `channel=dev` and its folder ends in `-DEV`.
3. **Matching versions.** `pubspec.yaml` (`1.0.0+1`) and `backend/pom.xml` (`1.0.0`) must agree.
   The latest migration (`V10`) is recorded as `schemaLatest`.
4. **Fresh backend.** `backend\mvnw.cmd -B -ntp clean package` (tests included) in the worktree; only
   `target\clixsell-backend-<version>.jar` written by this build is accepted. Never an older JAR.
5. **Runtime from jdeps + jlink.** The JAR is unpacked; `jdeps --print-module-deps --recursive
   --multi-release 21` over `BOOT-INF\classes` and `BOOT-INF\lib\*` gives the modules, plus
   `runtime-modules-extra.txt`; `jlink --strip-debug --no-header-files --no-man-pages --compress=zip-6`.
6. **Runtime smoke test with the real backend.** The staged JAR is started with the new runtime on a
   NEW disposable demo database in the build's work folder (`--server.address=127.0.0.1`, free port,
   `CLIXSELL_*`, `JAVA_TOOL_OPTIONS` removed from its environment): `/api/health` = UP, demo login,
   product list, and no `ClassNotFoundException` / `NoClassDefFoundError` / `UnsatisfiedLinkError` in
   its log. If the minimal runtime fails, the build switches to the full JDK module set
   (`ALL-MODULE-PATH`), repeats the test, and records why; if that also fails, the build stops.
7. **Integrity.** `SHA256SUMS` covers every file; the build re-verifies the finished folder.
   Optional `-Zip` writes `<folder>.zip` and `<folder>.zip.sha256`.
8. **Clean up.** The worktree and the work folder (including the smoke-test database) are removed
   (`-KeepWorkDir` keeps them for troubleshooting).

Nothing is installed in Windows, no tag, release or push is made, no CI is configured.

## Java runtime

Target: **Eclipse Temurin 21 LTS** (OpenJDK; GPLv2 with Classpath Exception — redistributable with
its notices, which jlink copies to `runtime\legal\`). The build uses the JDK on `PATH` and records its
vendor and version; a non-Temurin JDK is allowed but reported. `javaw.exe` is included so the future
service/launcher runs without a console window. Quarterly Java security updates become ordinary
ClixSell updates (phase C).

The module list (jdeps result for this backend plus the justified extras) is recorded in
`release.json` (`runtime.modules`).

## Maven

`backend\mvnw.cmd` (Maven wrapper 3.3.4 → Maven 3.9.16 from `repo.maven.apache.org`, HTTPS) and
dependencies from Maven Central (HTTPS) as pinned in `pom.xml` / the Spring Boot parent. No custom
repositories, mirrors or credentials; no `settings.xml` is read from or written to the repository.

## Verifying and trying a staging folder

```
powershell -ExecutionPolicy Bypass -File tools\windows_release\Verify-ClixSellRelease.ps1 -Path <folder> -ExpectedCommit <commit7>
powershell -ExecutionPolicy Bypass -File tools\windows_release\Start-ClixSellStagingTrial.ps1 -Path <folder>
powershell -ExecutionPolicy Bypass -File tools\windows_release\Start-ClixSellStagingTrial.ps1 -Path <folder> -Stop
```

The trial uses `C:\ClixSell\trial-<commit7>\` (marked `DISPOSABLE-TRIAL.txt`; the script refuses an
existing folder without that marker), port 8380, demo profile, `127.0.0.1` only. Close any open
ClixSell window first (one ClixSell window per Windows user).

## Not part of P-A2.1

Installer, Windows service, code signing, update manifests, release tags/GitHub releases, CI.
