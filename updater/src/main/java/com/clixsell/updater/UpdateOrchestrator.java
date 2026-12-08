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

    public enum Outcome { NO_UPDATE, REJECTED, DEFERRED, INSTALLED, ROLLED_BACK, ABORTED, FAILED_NEEDS_ATTENTION, BUSY, ERROR }

    public record Result(Outcome outcome, String detail) {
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

    public UpdateOrchestrator(Layout layout, Feed feed, ManifestVerifier verifier, Downloader downloader, CurrentPointer pointer,
                              ServiceControl service, ServerProbe probe, Supplier<Integer> serverBuild, InstallRegistry registry, Clock clock,
                              Timeouts timeouts, Downloader.Sleeper sleeper, Consumer<String> log) {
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
    }

    /** Check, and install when allowed. Never throws: every path ends in a Result (and a log line). */
    public Result runOnce() {
        try (UpdaterLock ignored = UpdaterLock.acquire(layout.lockFile())) {
            Result repaired = recoverLocked();
            if (repaired != null && repaired.outcome() == Outcome.FAILED_NEEDS_ATTENTION) return repaired;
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
            return r != null ? r : done(Outcome.NO_UPDATE, "nothing to repair");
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
        Files.createDirectories(layout.downloads());
        if (Files.getFileStore(layout.downloads()).getUsableSpace() < m.packageSize() * 4 + 200L * 1024 * 1024) {
            throw new UpdateRejected(UpdateRejected.Code.DISK_SPACE, "not enough free disk space for the update");
        }
        Path zip = downloader.download(m.packageUrl(), layout.downloads().resolve(m.packageFile()), m.packageSize(), m.packageSha256());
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
        journal.write(e);
        return installServer(e, zip);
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
            Path b = BackupStep.run(layout.database(), layout.backups(), e.fromDir(), e.toDir(), clock.instant());
            e = e.withBackup(b.toString());
            e = step(e, Phase.BACKED_UP, "verified backup " + b.getFileName());
        } catch (IOException x) {
            boolean back = startAndHealthy();
            step(e, Phase.ABORTED, "backup failed (" + x.getMessage() + "); nothing was changed");
            return done(Outcome.ABORTED, "backup failed: " + x.getMessage() + "; previous version " + (back ? "running" : "NOT healthy"));
        }
        if (e.schemaChanges()) {
            try {
                registry.recordSchema(e.toSchema());   // before the new version can migrate: older installers now refuse
            } catch (IOException x) {
                boolean back = startAndHealthy();
                step(e, Phase.ABORTED, "could not record the new schema for the installer (" + x.getMessage() + ")");
                return done(Outcome.ABORTED, "registry not writable; previous version " + (back ? "running" : "NOT healthy"));
            }
        }
        e = step(e, Phase.SWITCHING, "switching current -> " + e.toDir());
        try {
            pointer.switchTo(e.toDir());
        } catch (IOException x) {
            pointer.switchTo(e.fromDir());
            boolean back = startAndHealthy();
            step(e, Phase.ABORTED, "could not switch to the new version (" + x.getMessage() + ")");
            return done(Outcome.ABORTED, "switch failed; previous version " + (back ? "running" : "NOT healthy"));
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
                    + "migrated, so it was NOT downgraded. Server left stopped. Pre-update backup: " + e.backup();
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
        String msg = "rollback to " + e.fromDir() + " did not become healthy either";
        step(e, Phase.FAILED_NEEDS_ATTENTION, msg);
        return done(Outcome.FAILED_NEEDS_ATTENTION, msg);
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
        if (zip != null) Files.deleteIfExists(zip);
        return done(Outcome.INSTALLED, "updated " + e.fromDir() + " -> " + e.toDir() + (e.backup() != null ? " (backup " + e.backup() + ")" : ""));
    }

    /** Repairs an update interrupted by a crash or power failure. null = nothing was pending. */
    private Result recoverLocked() throws Exception {
        Entry e = journal.read();
        if (e == null || e.phase().isFinal()) return null;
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
                boolean up = startAndHealthy();
                step(e, Phase.ABORTED, "interrupted before switching; previous version restarted");
                return done(Outcome.ABORTED, "interrupted before switching; previous version " + (up ? "running" : "NOT healthy"));
            case SWITCHING:
                if (!e.toDir().equals(t)) {
                    if (!e.fromDir().equals(t)) pointer.switchTo(e.fromDir());
                    if (!cashier) startAndHealthy();
                    step(e, Phase.ABORTED, "interrupted while switching; back on " + e.fromDir());
                    return done(Outcome.ABORTED, "interrupted while switching; back on " + e.fromDir());
                }
                e = step(e, Phase.SWITCHED, "the switch had completed");
                // fall through: verify the new version
            case SWITCHED:
                return cashier ? finish(e, null) : verifyNewServer(e, null);
            case ROLLING_BACK:
                return rollback(e);
            default:
                return null;
        }
    }

    private boolean startAndHealthy() {
        if (!service.start(timeouts.start())) return false;
        long end = System.nanoTime() + timeouts.health().toNanos();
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
        return n;
    }

    private Result done(Outcome o, String detail) {
        log.accept(o + ": " + detail);
        return new Result(o, detail);
    }

    private String now() {
        return clock.instant().toString();
    }
}
