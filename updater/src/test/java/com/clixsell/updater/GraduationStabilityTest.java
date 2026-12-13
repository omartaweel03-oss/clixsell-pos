package com.clixsell.updater;

import com.clixsell.updater.TestKit.Release;
import com.clixsell.updater.UpdateJournal.Entry;
import com.clixsell.updater.UpdateJournal.Phase;
import com.clixsell.updater.UpdateOrchestrator.Outcome;
import com.clixsell.updater.UpdateOrchestrator.Result;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.stream.Stream;

import static org.junit.jupiter.api.Assertions.*;

/**
 * Regression tests of the graduation stability fixes (see the review's IDs): H-01 missing "current" link, H-02 hold and
 * administrator resolution after a failed schema-changing update, M-04 database backup safety, M-05 unexpected
 * exceptions after the update gate closed, M-06 short retry when the previous version is not healthy yet.
 */
class GraduationStabilityTest {

    @TempDir
    Path tmp;
    TestKit kit;

    TestKit kit(String mode) throws Exception {
        kit = new TestKit(tmp, mode);
        return kit;
    }

    @AfterEach
    void close() {
        if (kit != null) kit.close();
    }

    private static void assertOutcome(Outcome expected, Result r) {
        assertEquals(expected, r.outcome(), r.detail());
    }

    private static Phase phase(TestKit k) throws IOException {
        return new UpdateJournal(k.dataDir.resolve("updates/journal.json")).read().phase();
    }

    private static void removeCurrentLink(TestKit k) throws IOException {
        Path c = k.appDir.resolve("current");
        if (Files.isSymbolicLink(c)) {
            Files.delete(c);
        } else {   // Windows test run: a junction ("rmdir" removes only the link)
            Process p = new ProcessBuilder("cmd.exe", "/d", "/c", "rmdir", c.toString()).redirectErrorStream(true).start();
            try {
                p.getInputStream().readAllBytes();
                assertEquals(0, p.waitFor());
            } catch (InterruptedException e) {
                throw new IOException(e);
            }
        }
        assertFalse(Files.exists(c, LinkOption.NOFOLLOW_LINKS));
    }

    private static void journal(TestKit k, Phase p, Release r, int toSchema, String backup) throws IOException {
        new UpdateJournal(k.dataDir.resolve("updates/journal.json")).write(new Entry(p, TestKit.OLD_DIR, r.versionDir(), 100, r.build,
                10, toSchema, r.sequence, backup, "test", TestKit.NOW.toString()));
    }

    private static List<String> completedBackups(TestKit k) throws IOException {
        try (Stream<Path> b = Files.list(k.dataDir.resolve("backups"))) {
            return b.map(p -> p.getFileName().toString()).filter(n -> n.startsWith("update-") && !n.endsWith(".incomplete")).toList();
        }
    }

    // ── H-01 ────────────────────────────────────────────────────────────────────────────────────

    @Test
    void h01_missingCurrentLink_isRestoredAtStartUp_andTheServerStarted() throws Exception {
        TestKit k = kit("server");
        removeCurrentLink(k);                                // power cut between "remove old link" and "rename new link"
        k.service.state = ServiceControl.State.STOPPED;      // the server service could not start without it
        Result r = k.orchestrator("test").recover();
        assertOutcome(Outcome.REPAIRED, r);
        assertEquals(TestKit.OLD_DIR, k.current());
        assertEquals(ServiceControl.State.RUNNING, k.service.state);
        assertTrue(k.probe.healthy());
        assertEquals(0, Main.exitCode(r.outcome()));
        // nothing else to repair the next time
        assertOutcome(Outcome.NO_UPDATE, k.orchestrator("test").recover());
    }

    @Test
    void h01_missingCurrentLink_cashier_isRestoredWithoutAnyService() throws Exception {
        TestKit k = kit("cashier");
        removeCurrentLink(k);
        assertOutcome(Outcome.REPAIRED, k.orchestrator("test").recover());
        assertEquals(TestKit.OLD_DIR, k.current());
        assertTrue(k.service.calls.isEmpty());
    }

    @Test
    void h01_linkLostAfterTheSwitch_isPutBackWhereTheJournalSays_andTheUpdateCompleted() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        PackageStager.stage(r.zip, k.appDir.resolve("versions"), ReleaseManifest.parse(r.manifest));
        k.probe.healthyDirs.add(r.versionDir());
        k.service.state = ServiceControl.State.STOPPED;
        journal(k, Phase.SWITCHED, r, 10, null);
        removeCurrentLink(k);
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").recover());
        assertEquals(r.versionDir(), k.current());
        assertEquals(101, k.installed().build());
    }

    @Test
    void h01_interruptedWhileSwitching_withNoLinkAtAll_returnsToThePreviousVersion() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        PackageStager.stage(r.zip, k.appDir.resolve("versions"), ReleaseManifest.parse(r.manifest));
        k.service.state = ServiceControl.State.STOPPED;
        journal(k, Phase.SWITCHING, r, 10, null);
        removeCurrentLink(k);
        assertOutcome(Outcome.ABORTED, k.orchestrator("test").recover());
        assertEquals(TestKit.OLD_DIR, k.current());
        assertEquals(ServiceControl.State.RUNNING, k.service.state);
    }

    @Test
    void h01_theUpdaterServiceRunsFromItsVersionFolder_andIsRepointedAfterAVerifiedUpdate() throws Exception {
        TestKit k = kit("server");
        Path xml = k.appDir.resolve("service/ClixSellUpdater.xml");
        Files.createDirectories(xml.getParent());
        String app = "C:\\Program Files\\ClixSell";
        String def = "<service>\n  <executable>" + app + "\\versions\\" + TestKit.OLD_DIR + "\\runtime\\bin\\java.exe</executable>\n"
                + "  <arguments>-Xmx128m -jar \"" + app + "\\versions\\" + TestKit.OLD_DIR + "\\updater\\clixsell-updater.jar\" service</arguments>\n</service>\n";
        Files.writeString(xml, def);
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").runOnce());
        String now = Files.readString(xml);
        assertEquals(def.replace(TestKit.OLD_DIR, r.versionDir()), now, "only the version folder name changed");
        assertFalse(now.contains(TestKit.OLD_DIR));
        // a definition that does not have exactly the two expected paths is never touched
        assertNull(UpdateOrchestrator.repointedXml(def + def, "1.0.2-ccccccc"));
        assertNull(UpdateOrchestrator.repointedXml("<executable>" + app + "\\current\\runtime\\bin\\java.exe</executable>", "1.0.2-ccccccc"));
        assertNull(UpdateOrchestrator.repointedXml(def.replaceFirst(TestKit.OLD_DIR, "9.9.9-other00"), "1.0.2-ccccccc"));
    }

    @Test
    void h01_theShippedUpdaterTemplate_isRepointedExactly_inBothPaths() throws Exception {
        Path template = Path.of("..", "tools", "windows_service", "ClixSellUpdater.xml.template");
        String xml = Files.readString(template).replace("{{APP_DIR}}", "C:\\Program Files\\ClixSell")
                .replace("{{DATA_DIR}}", "C:\\ProgramData\\ClixSell").replace("{{VERSION_DIR}}", "1.0.0-73e9c28");
        assertFalse(xml.contains("\\current\\"), "the updater never runs through the current link");
        String n = UpdateOrchestrator.repointedXml(xml, "1.0.1-b100000");
        assertNotNull(n, "the installer's definition has exactly the two version-folder paths");
        assertEquals(xml.replace("\\versions\\1.0.0-73e9c28\\", "\\versions\\1.0.1-b100000\\"), n);
    }

    @Test
    void h01_anOlderUpdaterDefinitionThroughCurrent_isLeftAsItIs() throws Exception {
        TestKit k = kit("server");
        Path xml = k.appDir.resolve("service/ClixSellUpdater.xml");
        Files.createDirectories(xml.getParent());
        String def = "<executable>C:\\Program Files\\ClixSell\\current\\runtime\\bin\\java.exe</executable>";
        Files.writeString(xml, def);
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").runOnce());
        assertEquals(def, Files.readString(xml));
    }

    // ── H-02 ────────────────────────────────────────────────────────────────────────────────────

    private Result failSchemaUpdate(TestKit k, Release r) throws Exception {
        Result res = k.orchestrator("test").runOnce();        // V10 -> V11, the new version never becomes healthy
        assertOutcome(Outcome.FAILED_NEEDS_ATTENTION, res);
        return res;
    }

    @Test
    void h02_failedSchemaUpdate_holdsTheServer_untilAnAdministratorResolves() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 11, 2));
        Result res = failSchemaUpdate(k, r);
        assertTrue(res.detail().contains("HELD"), res.detail());
        Map<String, Object> hold = k.installed().serverHold();
        assertNotNull(hold, "install-state.json carries the hold the store server honours at start-up");
        assertEquals(r.versionDir(), hold.get("versionDir"));
        assertNotNull(hold.get("backup"));
        assertEquals(ServiceControl.State.STOPPED, k.service.state);
        // no repair, restart or retry happens by itself
        k.service.calls.clear();
        assertOutcome(Outcome.FAILED_NEEDS_ATTENTION, k.orchestrator("test").recover());
        assertOutcome(Outcome.FAILED_NEEDS_ATTENTION, k.orchestrator("test").runOnce());
        assertTrue(k.service.calls.isEmpty(), "the held server is never started automatically");
        // even a lost "current" link is put back without starting the server
        removeCurrentLink(k);
        assertOutcome(Outcome.REPAIRED, k.orchestrator("test").recover());
        assertEquals(r.versionDir(), k.current());
        assertEquals(ServiceControl.State.STOPPED, k.service.state);
    }

    @Test
    void h02_resolveRetryNew_completesTheUpdate_whenTheNewVersionStarts() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 11, 2));
        failSchemaUpdate(k, r);
        // still broken: stopped and held again, nothing downgraded
        assertOutcome(Outcome.FAILED_NEEDS_ATTENTION, k.orchestrator("test").resolve("retry-new", false, Duration.ofMillis(50)));
        assertNotNull(k.installed().serverHold());
        assertEquals(ServiceControl.State.STOPPED, k.service.state);
        // the cause was fixed (e.g. a slow computer): the administrator retries
        k.probe.healthyDirs.add(r.versionDir());
        Result res = k.orchestrator("test").resolve("retry-new", false, Duration.ofMillis(50));
        assertOutcome(Outcome.RESOLVED, res);
        assertNull(k.installed().serverHold());
        assertEquals(101, k.installed().build());
        assertEquals(11, k.installed().schema());
        assertEquals(r.versionDir(), k.current());
        assertEquals(Phase.DONE, phase(k));
        assertTrue(k.probe.healthy());
    }

    @Test
    void h02_resolveRestoreBackup_needsConfirmation_keepsTheMigratedDatabase_andReturnsToThePreviousVersion() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 11, 2));
        failSchemaUpdate(k, r);
        byte[] migrated = "SQLite format 3\0 migrated by V11".getBytes(StandardCharsets.US_ASCII);
        Files.write(k.dataDir.resolve("data/clixsell.db"), migrated);
        // without --confirm RESTORE: nothing changes
        assertOutcome(Outcome.REJECTED, k.orchestrator("test").resolve("restore-backup", false, Duration.ofMillis(50)));
        assertArrayEquals(migrated, Files.readAllBytes(k.dataDir.resolve("data/clixsell.db")));
        assertTrue(k.restores.isEmpty());
        // confirmed
        k.registry.clear();
        Result res = k.orchestrator("test").resolve("restore-backup", true, Duration.ofMillis(50));
        assertOutcome(Outcome.RESOLVED, res);
        assertEquals(List.of(TestKit.OLD_DIR), k.restores, "the PREVIOUS version's own restore tool was used");
        assertArrayEquals(TestKit.DB, Files.readAllBytes(k.dataDir.resolve("data/clixsell.db")), "pre-update database back");
        assertArrayEquals(migrated, Files.readAllBytes(k.dataDir.resolve("data/clixsell-before-restore-test.db")), "migrated one kept");
        assertEquals(TestKit.OLD_DIR, k.current());
        assertNull(k.installed().serverHold());
        assertEquals(List.of("Installed=" + TestKit.OLD_DIR + "/100/V10"), k.registry, "setup's guard is back on the previous schema");
        assertEquals(Phase.RESOLVED, phase(k));
        assertTrue(k.probe.healthy());
        // the failed release is never installed again automatically
        assertTrue(k.orchestrator("test").runOnce().detail().startsWith("PREVIOUSLY_FAILED"));
    }

    @Test
    void h02_restoreBackup_refusesABackupThatChangedSinceItWasMade() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 11, 2));
        failSchemaUpdate(k, r);
        Entry e = new UpdateJournal(k.dataDir.resolve("updates/journal.json")).read();
        Files.write(Path.of(e.backup()).resolve("clixsell.db"), "tampered".getBytes(StandardCharsets.US_ASCII));
        assertOutcome(Outcome.ERROR, k.orchestrator("test").resolve("restore-backup", true, Duration.ofMillis(50)));
        assertTrue(k.restores.isEmpty());
        assertNotNull(k.installed().serverHold(), "still held");
        assertEquals(Phase.FAILED_NEEDS_ATTENTION, phase(k));
    }

    @Test
    void h02_resolve_withNothingToResolve_changesNothing() throws Exception {
        TestKit k = kit("server");
        assertOutcome(Outcome.NO_UPDATE, k.orchestrator("test").resolve("restore-backup", true, Duration.ofMillis(50)));
        assertTrue(k.service.calls.isEmpty());
    }

    // ── M-04 ────────────────────────────────────────────────────────────────────────────────────

    @Test
    void m04_aDatabaseNotClosedCleanly_isNeverBackedUp_andTheUpdateIsAbandoned() throws Exception {
        for (String companion : List.of("clixsell.db-journal", "clixsell.db-wal")) {
            TestKit k = new TestKit(tmp.resolve(companion), "server");
            try {
                Release r = k.publish(Release.next(101, 10, 2));
                k.probe.healthyDirs.add(r.versionDir());
                Files.writeString(k.dataDir.resolve("data/" + companion), "uncommitted transaction");
                Result res = k.orchestrator("test").runOnce();
                assertOutcome(Outcome.ABORTED, res);
                assertTrue(res.detail().contains("not closed cleanly"), res.detail());
                assertEquals(TestKit.OLD_DIR, k.current());
                assertEquals(ServiceControl.State.RUNNING, k.service.state);
                assertEquals(List.of("close 15m", "open"), k.probe.gateCalls, "sales allowed again");
                assertTrue(completedBackups(k).isEmpty());
                assertEquals(Phase.ABORTED, phase(k));
            } finally {
                k.close();
            }
        }
    }

    @Test
    void m04_aBackupCopyFailingSqlitesIntegrityCheck_isNeverUsed() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 11, 2));
        k.probe.healthyDirs.add(r.versionDir());
        k.integrityFailure = "database disk image is malformed";
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.ABORTED, res);
        assertTrue(res.detail().contains("malformed"), res.detail());
        assertTrue(completedBackups(k).isEmpty(), "the folder stays .incomplete: never mistaken for a verified backup");
        assertTrue(k.registry.isEmpty(), "aborted before the schema was raised");
        assertEquals(TestKit.OLD_DIR, k.current());
        assertEquals(ServiceControl.State.RUNNING, k.service.state);
    }

    @Test
    void m04_noCheckToolInEitherRelease_meansNoBackup() throws Exception {
        TestKit k = kit("server");
        Path db = k.dataDir.resolve("data/clixsell.db");
        BackupStep.IntegrityCheck real = new BackupStep.ServerTool(List.of(k.appDir.resolve("versions").resolve(TestKit.OLD_DIR)),
                k.dataDir.resolve("updates/tmp"));
        IOException x = assertThrows(IOException.class, () -> BackupStep.run(db, k.dataDir.resolve("backups"), "a", "b", TestKit.NOW, real));
        assertTrue(x.getMessage().contains("no database check tool"), x.getMessage());
        assertTrue(completedBackups(k).isEmpty());
    }

    // ── M-05 ────────────────────────────────────────────────────────────────────────────────────

    @Test
    void m05_unexpectedExceptionAfterTheGateClosed_reopensSales_andRestartsWhatWasStopped() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        k.service.stopThrows = new IllegalStateException("simulated: service control crashed");
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.ERROR, res);
        assertTrue(k.probe.gateCalls.contains("open"), "the gate is not left closed for its 15-minute lease");
        assertEquals(ServiceControl.State.RUNNING, k.service.state);
        assertEquals(TestKit.OLD_DIR, k.current());
        assertEquals(Phase.ABORTED, phase(k), "the journal is finished, not left half-way");
    }

    @Test
    void m05_journalNotWritable_afterTheGateClosed_reopensSales() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        Path blocker = k.dataDir.resolve("updates/journal.json.tmp");
        Files.createDirectories(blocker);
        Files.writeString(blocker.resolve("x"), "blocks the atomic write");
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.ERROR, res);
        assertEquals(List.of("close 15m", "open"), k.probe.gateCalls);
        assertTrue(k.service.calls.isEmpty(), "the server was never stopped");
        assertEquals(TestKit.OLD_DIR, k.current());
    }

    // ── M-06 ────────────────────────────────────────────────────────────────────────────────────

    @Test
    void m06_previousVersionNotHealthyYet_isRetriedWithinMinutes_notAfterSixHours() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        k.integrityFailure = "simulated: backup refused";            // the update is abandoned before the switch ...
        k.probe.healthyDirs.remove(TestKit.OLD_DIR);                 // ... and the previous version is slow to come back
        List<Duration> sleeps = new ArrayList<>();
        ServiceLoop l = new ServiceLoop(() -> new ServiceLoop.Settings(true, "test", Duration.ofHours(6), Duration.ofMinutes(5),
                Duration.ofMinutes(30), () -> k.orchestrator("test")), k.log::add, new Random(1));
        l.sleeper = d -> {
            sleeps.add(d);
            if (sleeps.size() == 2) k.probe.healthyDirs.add(TestKit.OLD_DIR);   // it recovers a few minutes later
            return true;
        };
        l.maxChecks = 3;
        l.run();
        assertEquals(Duration.ofMinutes(5), sleeps.get(1), "repair retried after 5 minutes");
        assertTrue(sleeps.size() >= 3 && sleeps.get(2).compareTo(Duration.ofHours(5)) > 0, "then back to the normal schedule: " + sleeps);
        assertEquals(Phase.ABORTED, phase(k));
        assertTrue(k.probe.healthy());
        assertTrue(k.probe.gateCalls.contains("open"));
    }

    @Test
    void m06_rollbackNotHealthyYet_isRetried_insteadOfNeedingAttention() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));                  // will not start; same schema
        k.probe.healthyDirs.remove(TestKit.OLD_DIR);
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.ROLLED_BACK, res);
        assertTrue(res.retrySoon(), res.detail());
        assertEquals(Phase.RESTARTING, phase(k));
        assertEquals(TestKit.OLD_DIR, k.current());
        assertNull(k.installed().serverHold(), "same schema: no hold");
        k.probe.healthyDirs.add(TestKit.OLD_DIR);
        Result again = k.orchestrator("test").recover();
        assertOutcome(Outcome.ROLLED_BACK, again);
        assertFalse(again.retrySoon());
        assertEquals(Phase.ROLLED_BACK, phase(k));
        assertTrue(k.orchestrator("test").runOnce().detail().startsWith("PREVIOUSLY_FAILED"), "the broken release is not retried");
    }
}
