package com.clixsell.updater;

import com.clixsell.updater.UpdateJournal.Entry;
import com.clixsell.updater.UpdateJournal.Phase;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Clock;
import java.time.Duration;
import java.util.function.Consumer;
import java.util.function.Supplier;

/**
 * One update attempt, start to finish, and the repair of an attempt that a power failure interrupted.
 *
 * <pre>
 * server computer:  verify manifest -> policy -> download -> stage + verify every file -> readiness (no open shift,
 *                   no write in progress, quiet period) -> journal -> graceful stop -> verified DB backup ->
 *                   switch "current" -> start -> health
 *     healthy       -> install-state updated, DONE
 *     not healthy   -> same schema: switch back, start, health (ROLLED_BACK)
 *                      schema changed: NO downgrade of a possibly migrated database: server left stopped,
 *                      FAILED_NEEDS_ATTENTION (backup path recorded), further updates blocked until a person acts
 * cashier computer: verify -> policy (server already compatible) -> download -> stage -> switch "current"
 *                   (used from the next app start; the running app keeps its files)
 * </pre>
 * The running version's folder is never modified or deleted; the previous one stays for rollback.
 */
public final class UpdateOrchestrator {

    public enum Outcome { NO_UPDATE, REJECTED, DEFERRED, INSTALLED, ROLLED_BACK, ABORTED, FAILED_NEEDS_ATTENTION, BUSY, ERROR, REPAIRED, RESOLVED }

    /**
     * @param retrySoon the server is not healthy yet after a recoverable failure: the service retries the repair
     *                  after a few minutes instead of waiting for the next regular check (M-06)
     */
    public record Result(Outcome outcome, String detail, boolean retrySoon) {
        public Result(Outcome outcome, String detail) {
            this(outcome, detail, false);
        }
    }

    /** Restores the pre-update database (an administrator's decision, see {@link #resolve}). */
    public interface DatabaseRestorer {
        void restore(Path database, Path backupDatabase, Path releaseDir) throws IOException;
    }

    public record Layout(Path appDir, Path dataDir) {
        Path versions() { return appDir.resolve("versions"); }
        Path installState() { return dataDir.resolve("config").resolve("install-state.json"); }
        Path installStatePending() { return updates().resolve("install-state.pending.json"); }
        Path gateToken() { return dataDir.resolve("data").resolve("update-gate.token"); }
        Path updates() { return dataDir.resolve("updates"); }
        Path downloads() { return updates().resolve("downloads"); }
        Path journalFile() { return updates().resolve("journal.json"); }
        Path stateFile() { return updates().resolve("updater-state.json"); }
        Path lockFile() { return updates().resolve("updater.lock"); }
        Path database() { return dataDir.resolve("data").resolve("clixsell.db"); }
        Path backups() { return dataDir.resolve("backups"); }
        Path tmp() { return updates().resolve("tmp"); }
        Path updaterServiceXml() { return appDir.resolve("service").resolve("ClixSellUpdater.xml"); }
    }

    public record Timeouts(Duration stop, Duration start, Duration health, Duration poll) {
        public static Timeouts production() {
            return new Timeouts(Duration.ofSeconds(90), Duration.ofSeconds(60), Duration.ofSeconds(180), Duration.ofSeconds(2));
        }
    }

    /** How long the server refuses new writes while the updater stops it (it restarts long before). */
    static final Duration GATE_LEASE = Duration.ofMinutes(15);

    private final Layout layout;
    private final Feed feed;
    private final ManifestVerifier verifier;
    private final Downloader downloader;
    private final CurrentPointer pointer;
    private final ServiceControl service;
    private final ServerProbe probe;
    private final Supplier<Integer> serverBuild;
    private final InstallRegistry registry;
    private final Clock clock;
    private final Timeouts timeouts;
    private final Downloader.Sleeper sleeper;
    private final Consumer<String> log;
    private final UpdateJournal journal;
    private final BackupStep.IntegrityCheck integrity;
    private final DatabaseRestorer restorer;

    public UpdateOrchestrator(Layout layout, Feed feed, ManifestVerifier verifier, Downloader downloader, CurrentPointer pointer,
                              ServiceControl service, ServerProbe probe, Supplier<Integer> serverBuild, InstallRegistry registry, Clock clock,
                              Timeouts timeouts, Downloader.Sleeper sleeper, Consumer<String> log, BackupStep.IntegrityCheck integrity,
                              DatabaseRestorer restorer) {
        this.layout = layout;
        this.feed = feed;
        this.verifier = verifier;
        this.downloader = downloader;
        this.pointer = pointer;
        this.service = service;
        this.probe = probe;
        this.serverBuild = serverBuild;
        this.registry = registry;
        this.clock = clock;
        this.timeouts = timeouts;
        this.sleeper = sleeper;
        this.log = log;
        this.journal = new UpdateJournal(layout.journalFile());
        this.integrity = integrity;
        this.restorer = restorer;
    }

    /** Check, and install when allowed. Never throws: every path ends in a Result (and a log line). */
    public Result runOnce() {
        try (UpdaterLock ignored = UpdaterLock.acquire(layout.lockFile())) {
            Result repaired = recoverLocked();
            if (repaired != null && (repaired.outcome() == Outcome.FAILED_NEEDS_ATTENTION || repaired.retrySoon())) return repaired;
            Entry last = journal.read();
            if (last != null && last.phase() == Phase.FAILED_NEEDS_ATTENTION) {
                return done(Outcome.FAILED_NEEDS_ATTENTION, "an earlier update needs attention (" + last.message()
                        + "); automatic updates stay off until it is resolved");
            }
            return check();
        } catch (UpdaterLock.AlreadyRunning e) {
            return done(Outcome.BUSY, e.getMessage());
        } catch (UpdateRejected e) {
            return done(Outcome.REJECTED, e.getMessage());
        } catch (Exception e) {
            return done(Outcome.ERROR, e.getClass().getSimpleName() + ": " + e.getMessage());
        }
    }

    /** Only the repair of an interrupted update (run at updater start-up). */
    public Result recover() {
        try (UpdaterLock ignored = UpdaterLock.acquire(layout.lockFile())) {
            Result r = recoverLocked();
            if (r != null) return r;
            Entry last = journal.read();
            if (last != null && last.phase() == Phase.FAILED_NEEDS_ATTENTION) {
                return done(Outcome.FAILED_NEEDS_ATTENTION, "an earlier update needs attention (" + last.message() + ")");
            }
            return done(Outcome.NO_UPDATE, "nothing to repair");
        } catch (UpdaterLock.AlreadyRunning e) {
            return done(Outcome.BUSY, e.getMessage());
        } catch (Exception e) {
            return done(Outcome.ERROR, e.getClass().getSimpleName() + ": " + e.getMessage());
        }
    }

    private Result check() throws Exception {
        InstalledState installed = InstalledState.read(layout.installState(), layout.installStatePending());
        String current = pointer.target();
        if (!installed.versionDir().equals(current)) {
            throw new UpdateRejected(UpdateRejected.Code.INCONSISTENT_INSTALLATION, "install-state says " + installed.versionDir()
                    + " but current points to " + current);
        }
        Feed.Announcement a = feed.latest(downloader);
        ReleaseManifest m = verifier.verify(a.manifest(), a.signature(), clock.instant());
        UpdaterState state = UpdaterState.read(layout.stateFile());
        if (UpdatePolicy.decide(m, installed, state.lastSequence(), "cashier".equals(installed.mode()) ? serverBuild.get() : null)
                == UpdatePolicy.Decision.NO_UPDATE) {
            return done(Outcome.NO_UPDATE, "up to date (" + installed.versionDir() + ")");
        }
        if (state.failedVersionDirs().contains(m.versionDir())) {
            throw new UpdateRejected(UpdateRejected.Code.PREVIOUSLY_FAILED, m.versionDir() + " already failed on this computer");
        }
        log.accept("update available: " + installed.versionDir() + " -> " + m.versionDir() + " (sequence " + m.sequence() + ")");
        target = new String[] {installed.versionDir(), m.version(), String.valueOf(m.build()), m.versionDir()};
        emit("AVAILABLE", "signed update verified: " + m.versionDir(), null, null);
        Files.createDirectories(layout.downloads());
        if (Files.getFileStore(layout.downloads()).getUsableSpace() < m.packageSize() * 4 + 200L * 1024 * 1024) {
            throw new UpdateRejected(UpdateRejected.Code.DISK_SPACE, "not enough free disk space for the update");
        }
        downloader.onProgress((d, s) -> emit("DOWNLOADING", "downloading " + m.packageFile(), d, s));
        Path zip;
        try {
            zip = downloader.download(m.packageUrl(), layout.downloads().resolve(m.packageFile()), m.packageSize(), m.packageSha256());
        } finally {
            downloader.onProgress(null);
        }
        emit("VERIFYING", "package SHA-256 matches the signed manifest; checking every file", m.packageSize(), m.packageSize());
        PackageStager.stage(zip, layout.versions(), m);
        log.accept("downloaded and verified " + m.versionDir());

        Entry e = new Entry(Phase.STAGED, installed.versionDir(), m.versionDir(), installed.build(), m.build(),
                installed.schema(), m.schema(), m.sequence(), null, null, now());
        if ("cashier".equals(installed.mode())) {
            journal.write(e);
            return switchCashier(e, zip);
        }
        // the gate checks "idle" and blocks new writes in ONE step, so no sale can start between the check and the stop
        ServerProbe.Readiness ready = probe.closeGate(GATE_LEASE);
        if (!ready.safe()) return done(Outcome.DEFERRED, ready.detail() + "; will try again later");
        try {
            journal.write(e);
            return installServer(e, zip);
        } catch (Exception x) {
            // M-05: an unexpected failure must not leave sales blocked (closed gate) or the server stopped
            log.accept("unexpected failure during the update: " + x);
            Result r = repairAfterUnexpected();
            return done(Outcome.ERROR, x.getClass().getSimpleName() + ": " + x.getMessage() + "; " + r.detail(), r.retrySoon());
        }
    }

    /** After an unexpected exception (gate already closed): finish the journal's repair, or simply reopen the gate. */
    private Result repairAfterUnexpected() {
        try {
            Entry j = journal.read();
            if (j != null && !j.phase().isFinal()) {
                Result r = recoverLocked();
                if (r != null) return r;
            }
            if (service.state() == ServiceControl.State.RUNNING) {
                probe.openGate();
                return new Result(Outcome.ABORTED, "server still running, sales allowed again");
            }
            if (startAndHealthy()) {
                probe.openGate();
                return new Result(Outcome.ABORTED, "server restarted");
            }
            return new Result(Outcome.ABORTED, "server NOT healthy yet (retry scheduled)", true);
        } catch (Exception y) {
            probe.openGate();
            return new Result(Outcome.ERROR, "repair failed too (" + y.getMessage() + "); retry scheduled", true);
        }
    }

    private Result installServer(Entry e, Path zip) throws IOException {
        e = step(e, Phase.STOPPING, "stopping the store server");
        if (!service.stop(timeouts.stop())) {
            probe.openGate();
            service.start(timeouts.start());
            step(e, Phase.ABORTED, "the store server did not stop in time; nothing was changed");
            return done(Outcome.ABORTED, "the store server did not stop; update not installed, server left running");
        }
        try {
            Path b = BackupStep.run(layout.database(), layout.backups(), e.fromDir(), e.toDir(), clock.instant(), integrity);
            e = e.withBackup(b.toString());
            e = step(e, Phase.BACKED_UP, "verified backup " + b.getFileName());
        } catch (IOException x) {
            return restartPrevious(e, "backup failed: " + x.getMessage() + "; nothing was changed");
        }
        if (e.schemaChanges()) {
            try {
                registry.recordSchema(e.toSchema());   // before the new version can migrate: older installers now refuse
            } catch (IOException x) {
                return restartPrevious(e, "registry not writable: could not record the new schema for the installer (" + x.getMessage() + ")");
            }
        }
        e = step(e, Phase.SWITCHING, "switching current -> " + e.toDir());
        try {
            pointer.switchTo(e.toDir());
        } catch (IOException x) {
            pointer.switchTo(e.fromDir());
            return restartPrevious(e, "switch failed: could not switch to the new version (" + x.getMessage() + ")");
        }
        e = step(e, Phase.SWITCHED, "current -> " + e.toDir());
        return verifyNewServer(e, zip);
    }

    private Result verifyNewServer(Entry e, Path zip) throws IOException {
        if (startAndHealthy()) return finish(e, zip);
        log.accept("the new version did not become healthy");
        if (e.schemaChanges()) {
            service.stop(timeouts.stop());
            UpdaterState.read(layout.stateFile()).failed(e.toDir()).write(layout.stateFile());
            String msg = "the new version " + e.toDir() + " (schema V" + e.toSchema() + ") did not start; the database may already be "
                    + "migrated, so it was NOT downgraded. Server left stopped and HELD (it refuses to start until an administrator "
                    + "resolves it: clixsell-updater status / resolve). Pre-update backup: " + e.backup();
            setHold(e, msg);
            step(e, Phase.FAILED_NEEDS_ATTENTION, msg);
            return done(Outcome.FAILED_NEEDS_ATTENTION, msg);
        }
        return rollback(e);
    }

    private Result rollback(Entry e) throws IOException {
        e = step(e, Phase.ROLLING_BACK, "same schema: switching back to " + e.fromDir());
        service.stop(timeouts.stop());
        pointer.switchTo(e.fromDir());
        UpdaterState.read(layout.stateFile()).failed(e.toDir()).write(layout.stateFile());
        if (startAndHealthy()) {
            step(e, Phase.ROLLED_BACK, e.toDir() + " failed its health check; back on " + e.fromDir());
            return done(Outcome.ROLLED_BACK, "rolled back to " + e.fromDir() + " (" + e.toDir() + " will not be retried)");
        }
        // same schema: the previous version is safe to start again; it is retried every few minutes (M-06)
        String msg = "rolled back to " + e.fromDir() + " but it did not become healthy yet; retrying in a few minutes";
        step(e, Phase.RESTARTING, msg);
        return done(Outcome.ROLLED_BACK, msg, true);
    }

    /**
     * The update is abandoned before the database could change (or with the same schema): the previous version is
     * started again. Not healthy yet -> journal RESTARTING and a short retry (M-06), never a 6-hour wait.
     */
    private Result restartPrevious(Entry e, String what) throws IOException {
        if (startAndHealthy()) {
            probe.openGate();     // the server may never have stopped: let sales through again at once
            step(e, Phase.ABORTED, what + "; previous version running");
            return done(Outcome.ABORTED, what + "; previous version running");
        }
        step(e, Phase.RESTARTING, what + "; the previous version " + e.fromDir() + " is NOT healthy yet: retrying in a few minutes");
        return done(Outcome.ABORTED, what + "; previous version NOT healthy yet (retry scheduled)", true);
    }

    private void setHold(Entry e, String reason) {
        try {
            InstalledState.read(layout.installState(), layout.installStatePending())
                    .withServerHold(reason, e.toDir(), e.backup(), now()).write(layout.installState(), layout.installStatePending());
        } catch (IOException x) {
            log.accept("WARNING: could not record the server hold in install-state.json (" + x.getMessage() + ")");
        }
    }

    private Result switchCashier(Entry e, Path zip) throws IOException {
        e = step(e, Phase.SWITCHING, "switching current -> " + e.toDir());
        pointer.switchTo(e.toDir());
        e = step(e, Phase.SWITCHED, "current -> " + e.toDir());
        return finish(e, zip);
    }

    private Result finish(Entry e, Path zip) throws IOException {
        InstalledState installed = InstalledState.read(layout.installState(), layout.installStatePending());
        // release.json of the staged folder was verified against the signed manifest before it was renamed into place
        java.util.Map<String, Object> info = Json.parseObject(Files.readString(layout.versions().resolve(e.toDir()).resolve("release.json")));
        if (!installed.versionDir().equals(e.toDir())) {
            installed.updatedTo(String.valueOf(info.get("version")), e.toBuild(), e.toSchema(), e.toDir(),
                    String.valueOf(info.get("sourceCommit")), now()).write(layout.installState(), layout.installStatePending());
        }
        registry.recordInstalled(String.valueOf(info.get("version")), e.toDir(), e.toBuild(), e.toSchema());
        UpdaterState.read(layout.stateFile()).installed(e.sequence()).write(layout.stateFile());
        step(e, Phase.DONE, "updated " + e.fromDir() + " -> " + e.toDir());
        repointUpdaterService(e.toDir());
        if (zip != null) Files.deleteIfExists(zip);
        return done(Outcome.INSTALLED, "updated " + e.fromDir() + " -> " + e.toDir() + (e.backup() != null ? " (backup " + e.backup() + ")" : ""));
    }

    /**
     * Repairs an update interrupted by a crash or power failure, a pending restart of the previous version (M-06),
     * and a missing "current" link (H-01). null = nothing was pending.
     */
    private Result recoverLocked() throws Exception {
        Entry e = journal.read();
        if (e == null || e.phase().isFinal()) return repairMissingCurrent(e);
        log.accept("repairing an interrupted update (phase " + e.phase() + ", " + e.fromDir() + " -> " + e.toDir() + ")");
        boolean cashier = "cashier".equals(InstalledState.read(layout.installState(), layout.installStatePending()).mode());
        String t = pointer.target();
        switch (e.phase()) {
            case STAGED:
                step(e, Phase.ABORTED, "interrupted before anything was changed");
                return done(Outcome.ABORTED, "interrupted update cancelled (nothing had changed)");
            case STOPPING:
            case BACKED_UP:
                if (!e.fromDir().equals(t)) pointer.switchTo(e.fromDir());
                return restartPrevious(e, "interrupted before switching");
            case SWITCHING:
                if (!e.toDir().equals(t)) {
                    if (!e.fromDir().equals(t)) pointer.switchTo(e.fromDir());
                    if (cashier) {
                        step(e, Phase.ABORTED, "interrupted while switching; back on " + e.fromDir());
                        return done(Outcome.ABORTED, "interrupted while switching; back on " + e.fromDir());
                    }
                    return restartPrevious(e, "interrupted while switching; back on " + e.fromDir());
                }
                e = step(e, Phase.SWITCHED, "the switch had completed");
                return cashier ? finish(e, null) : verifyNewServer(e, null);
            case SWITCHED:
                if (t == null) pointer.switchTo(e.toDir());   // the link itself was lost: put it back where the journal says
                return cashier ? finish(e, null) : verifyNewServer(e, null);
            case ROLLING_BACK:
                return rollback(e);
            case RESTARTING:
                if (!e.fromDir().equals(t)) pointer.switchTo(e.fromDir());
                if (startAndHealthy()) {
                    probe.openGate();
                    boolean rolledBack = UpdaterState.read(layout.stateFile()).failedVersionDirs().contains(e.toDir());
                    step(e, rolledBack ? Phase.ROLLED_BACK : Phase.ABORTED, "the previous version " + e.fromDir() + " is running again");
                    return done(rolledBack ? Outcome.ROLLED_BACK : Outcome.ABORTED, "the previous version " + e.fromDir() + " is running again");
                }
                log.accept("the previous version " + e.fromDir() + " is still not healthy; next attempt in a few minutes");
                return done(Outcome.ABORTED, "previous version " + e.fromDir() + " still NOT healthy (retry scheduled)", true);
            default:
                return null;
        }
    }

    /**
     * H-01: no update pending, but the "current" link is missing (power failure in the instant between removing
     * the old link and renaming the new one, or a manual mistake). The store server's service starts through
     * "current", so without this repair it could never start again. The updater itself runs from its own version
     * folder and can therefore always do it.
     */
    private Result repairMissingCurrent(Entry last) throws Exception {
        if (pointer.target() != null) return null;
        InstalledState installed = InstalledState.read(layout.installState(), layout.installStatePending());
        boolean failed = last != null && last.phase() == Phase.FAILED_NEEDS_ATTENTION;
        String dir = failed ? last.toDir() : installed.versionDir();
        if (!Files.isDirectory(layout.versions().resolve(dir))) {
            return done(Outcome.ERROR, "the current link is missing and the version folder " + dir + " is gone: run setup again (store data is kept)");
        }
        pointer.switchTo(dir);
        log.accept("the current link was missing: restored -> " + dir);
        if ("cashier".equals(installed.mode())) return done(Outcome.REPAIRED, "current link restored -> " + dir);
        if (failed || installed.serverHold() != null) {
            return done(Outcome.REPAIRED, "current link restored -> " + dir + "; the store server stays stopped (held: an earlier update needs attention)");
        }
        if (startAndHealthy()) return done(Outcome.REPAIRED, "current link restored -> " + dir + "; store server running");
        return done(Outcome.REPAIRED, "current link restored -> " + dir + "; store server NOT healthy yet (retry scheduled)", true);
    }

    /**
     * After a FAILED_NEEDS_ATTENTION update (schema changed, new version did not start), an ADMINISTRATOR decides:
     * <ul>
     *   <li>{@code retry-new}: start the new version again with a longer wait (e.g. the computer was only slow).
     *       Healthy -> the update is completed. Not healthy -> stopped and held again.</li>
     *   <li>{@code restore-backup}: put the verified pre-update backup back with the PREVIOUS version's own offline
     *       restore tool (it keeps the migrated database as clixsell-before-restore-*.db), switch back to the
     *       previous version and start it. Never automatic: it needs {@code confirmed}.</li>
     * </ul>
     */
    public Result resolve(String action, boolean confirmed, Duration healthWait) {
        try (UpdaterLock ignored = UpdaterLock.acquire(layout.lockFile())) {
            Entry e = journal.read();
            if (e == null || e.phase() != Phase.FAILED_NEEDS_ATTENTION) {
                return done(Outcome.NO_UPDATE, "nothing to resolve (last update: " + (e == null ? "none" : e.phase()) + ")");
            }
            InstalledState installed = InstalledState.read(layout.installState(), layout.installStatePending());
            if (!"server".equals(installed.mode())) return done(Outcome.REJECTED, "resolve is for the store server computer");
            switch (action) {
                case "retry-new": {
                    installed.withoutServerHold().write(layout.installState(), layout.installStatePending());
                    if (!e.toDir().equals(pointer.target())) pointer.switchTo(e.toDir());
                    log.accept("administrator: retrying the new version " + e.toDir() + " (waiting up to " + healthWait.toSeconds() + " s)");
                    if (startAndHealthy(healthWait)) {
                        Result r = finish(e.with(Phase.SWITCHED, "retried by an administrator", now()), null);
                        return done(Outcome.RESOLVED, "the new version " + e.toDir() + " is running: " + r.detail());
                    }
                    service.stop(timeouts.stop());
                    String msg = "retry: " + e.toDir() + " still did not start; stopped and HELD again. Pre-update backup: " + e.backup();
                    setHold(e, msg);
                    step(e, Phase.FAILED_NEEDS_ATTENTION, msg);
                    return done(Outcome.FAILED_NEEDS_ATTENTION, msg);
                }
                case "restore-backup": {
                    if (!confirmed) {
                        return done(Outcome.REJECTED, "restore-backup replaces the store database with the pre-update backup " + e.backup()
                                + " (the current database is kept as a copy). Run again with --confirm RESTORE to do it");
                    }
                    Path backupDb = verifiedBackup(e);
                    if (!service.stop(timeouts.stop())) return done(Outcome.ERROR, "the store server did not stop: nothing was changed");
                    restorer.restore(layout.database(), backupDb, layout.versions().resolve(e.fromDir()));
                    log.accept("administrator: database restored from " + backupDb);
                    pointer.switchTo(e.fromDir());
                    java.util.Map<String, Object> info = Json.parseObject(Files.readString(layout.versions().resolve(e.fromDir()).resolve("release.json")));
                    registry.recordInstalled(String.valueOf(info.get("version")), e.fromDir(), e.fromBuild(), e.fromSchema());
                    installed.withoutServerHold().write(layout.installState(), layout.installStatePending());
                    boolean up = startAndHealthy(healthWait);
                    String msg = "restored the pre-update backup and returned to " + e.fromDir() + "; server " + (up ? "running" : "NOT healthy")
                            + "; " + e.toDir() + " will not be installed again automatically";
                    step(e, Phase.RESOLVED, msg);
                    return done(up ? Outcome.RESOLVED : Outcome.ERROR, msg);
                }
                default:
                    return done(Outcome.REJECTED, "unknown action " + action + " (retry-new | restore-backup)");
            }
        } catch (UpdaterLock.AlreadyRunning x) {
            return done(Outcome.BUSY, x.getMessage() + ": stop the ClixSellUpdater service first");
        } catch (Exception x) {
            return done(Outcome.ERROR, x.getClass().getSimpleName() + ": " + x.getMessage());
        }
    }

    /** The backup folder must be complete and its database unchanged since the backup (SHA-256 in BACKUP.json). */
    private Path verifiedBackup(Entry e) throws IOException {
        if (e.backup() == null) throw new IOException("the journal names no backup");
        Path dir = Path.of(e.backup());
        Path db = dir.resolve(layout.database().getFileName().toString());
        if (!Files.isRegularFile(dir.resolve("BACKUP.json")) || !Files.isRegularFile(db)) throw new IOException("backup incomplete: " + dir);
        Object sums = Json.parseObject(Files.readString(dir.resolve("BACKUP.json"))).get("sha256");
        Object want = sums instanceof java.util.Map<?, ?> m ? m.get(db.getFileName().toString()) : null;
        if (!(want instanceof String w) || !w.equals(Files2.sha256(db))) throw new IOException("the backup database does not match BACKUP.json: not used");
        return db;
    }

    /**
     * The updater's own service runs from a fixed version folder (so it can repair a missing "current" link). After
     * a verified update it points its service definition to the new version, so the new updater is used after the
     * restart (exit 75). Only the version folder name is changed; anything unexpected leaves the file as it was.
     */
    void repointUpdaterService(String toDir) {
        Path xml = layout.updaterServiceXml();
        try {
            if (!Files.isRegularFile(xml)) return;
            if (!toDir.matches("^[0-9A-Za-z][0-9A-Za-z.+-]{0,79}$")) throw new IOException("unexpected version folder name " + toDir);
            Path release = layout.versions().resolve(toDir);
            if (!Files.isRegularFile(release.resolve("updater").resolve("clixsell-updater.jar"))
                    || !Files.isRegularFile(release.resolve("runtime").resolve("bin").resolve("java.exe"))
                    && !Files.isRegularFile(release.resolve("runtime").resolve("bin").resolve("java"))) {
                throw new IOException("the new version has no updater or runtime");
            }
            byte[] old = Files.readAllBytes(xml);
            String text = new String(old, java.nio.charset.StandardCharsets.UTF_8);
            String updated = repointedXml(text, toDir);
            if (updated == null || updated.equals(text)) return;   // older definition through "current", or already there
            byte[] b = updated.getBytes(java.nio.charset.StandardCharsets.UTF_8);
            Files2.writeAtomically(layout.updates().resolve("ClixSellUpdater.xml.pending"), b);
            try {
                writeInPlace(xml, b);   // the updater may change this ONE file, not create files in the service folder
            } catch (IOException x) {
                writeInPlace(xml, old);
                throw x;
            }
            log.accept("updater service now runs from " + toDir + " (used after its restart)");
        } catch (IOException | RuntimeException x) {
            log.accept("WARNING: the updater service definition was not changed (" + x.getMessage() + "); the previous updater keeps running");
        }
    }

    private static final java.util.regex.Pattern VERSIONED =
            java.util.regex.Pattern.compile("\\\\versions\\\\([0-9A-Za-z][0-9A-Za-z.+-]{0,79})\\\\(runtime\\\\bin\\\\java\\.exe|updater\\\\clixsell-updater\\.jar)");

    /** null when the definition does not have exactly the two expected version-folder paths (executable + jar). */
    static String repointedXml(String xml, String toDir) {
        java.util.regex.Matcher m = VERSIONED.matcher(xml);
        java.util.Set<String> dirs = new java.util.HashSet<>();
        int n = 0;
        while (m.find()) {
            dirs.add(m.group(1));
            n++;
        }
        if (n != 2 || dirs.size() != 1) return null;
        return m.replaceAll(java.util.regex.Matcher.quoteReplacement("\\versions\\" + toDir + "\\") + "$2");
    }

    private static void writeInPlace(Path file, byte[] data) throws IOException {
        try (java.nio.channels.FileChannel ch = java.nio.channels.FileChannel.open(file, java.nio.file.StandardOpenOption.WRITE,
                java.nio.file.StandardOpenOption.TRUNCATE_EXISTING)) {
            java.nio.ByteBuffer b = java.nio.ByteBuffer.wrap(data);
            while (b.hasRemaining()) ch.write(b);
            ch.force(true);
        }
        if (!java.util.Arrays.equals(Files.readAllBytes(file), data)) throw new IOException("verification after writing failed");
    }

    private boolean startAndHealthy() {
        return startAndHealthy(timeouts.health());
    }

    private boolean startAndHealthy(Duration health) {
        if (!service.start(timeouts.start())) return false;
        long end = System.nanoTime() + health.toNanos();
        while (true) {
            if (probe.healthy()) return true;
            if (System.nanoTime() >= end) return false;
            try {
                sleeper.sleep(timeouts.poll());
            } catch (InterruptedException x) {
                Thread.currentThread().interrupt();
                return false;
            }
        }
    }

    private Entry step(Entry e, Phase p, String message) throws IOException {
        Entry n = e.with(p, message, now());
        journal.write(n);
        log.accept(p + ": " + message);
        if (!p.isFinal()) emit("INSTALLING", p.name(), null, null);   // the server may be stopped: best effort only
        return n;
    }

    // ── live status for the desktop app (display only; never changes what the update does) ──
    private volatile java.util.function.Consumer<java.util.Map<String, Object>> status = s -> { };
    /** fromVersionDir, toVersion, toBuild, toVersionDir of the update in progress (null = none yet). */
    private volatile String[] target;

    /** Sets where live status goes (the updater service: the store server's update-status report). */
    public UpdateOrchestrator onStatus(java.util.function.Consumer<java.util.Map<String, Object>> sink) {
        this.status = sink == null ? s -> { } : sink;
        return this;
    }

    /** The update this attempt was about (for the final report), or null. */
    String[] target() {
        return target;
    }

    private void emit(String state, String detail, Long done, Long total) {
        try {
            java.util.Map<String, Object> m = new java.util.LinkedHashMap<>();
            m.put("state", state);
            m.put("detail", detail);
            String[] t = target;
            if (t != null) {
                m.put("fromVersionDir", t[0]);
                m.put("toVersion", t[1]);
                m.put("toBuild", Long.parseLong(t[2]));
                m.put("toVersionDir", t[3]);
            }
            if (done != null) m.put("downloadedBytes", done);
            if (total != null) m.put("totalBytes", total);
            status.accept(m);
        } catch (RuntimeException ignored) {
            // display only
        }
    }

    private Result done(Outcome o, String detail) {
        return done(o, detail, false);
    }

    private Result done(Outcome o, String detail, boolean retrySoon) {
        log.accept(o + ": " + detail);
        return new Result(o, detail, retrySoon);
    }

    private String now() {
        return clock.instant().toString();
    }
}
