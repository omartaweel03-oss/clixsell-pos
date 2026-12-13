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
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyPair;
import java.util.List;
import java.util.Map;
import java.util.stream.Stream;

import static org.junit.jupiter.api.Assertions.*;

/** The 20 required auto-update scenarios, end to end on a simulated store computer (see TestKit). */
class AutoUpdateScenariosTest {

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

    private void assertUntouched(TestKit k) throws IOException {
        assertEquals(TestKit.OLD_DIR, k.current(), "current must still point to the installed version");
        assertEquals(100, k.installed().build());
        assertArrayEquals(TestKit.DB, Files.readAllBytes(k.dataDir.resolve("data/clixsell.db")));
        assertEquals(ServiceControl.State.RUNNING, k.service.state);
    }

    // 1
    @Test
    void s01_noUpdate_whenTheLatestReleaseIsInstalled() throws Exception {
        TestKit k = kit("server");
        Release same = new Release("1.0.0", 100, 10, "aaaaaaa" + "0".repeat(33));
        k.publish(same);
        assertOutcome(Outcome.NO_UPDATE, k.orchestrator("test").runOnce());
        assertTrue(k.service.calls.isEmpty(), "the service must not be touched");
        assertEquals(0, k.server.packageRequests.get(), "nothing is downloaded");
        assertUntouched(k);
    }

    // 2 + 3 + 17
    @Test
    void s02_s03_s17_discoversDownloadsVerifiesInstalls_andPreservesData() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.INSTALLED, res);
        assertEquals(r.versionDir(), k.current());
        InstalledState s = k.installed();
        assertEquals(101, s.build());
        assertEquals(r.versionDir(), s.versionDir());
        assertEquals(TestKit.OLD_DIR, s.previousVersionDir());
        assertEquals("127.0.0.1", s.raw().get("bindAddress"), "installer settings are kept");
        assertEquals(List.of("stop", "start"), k.service.calls);
        assertEquals(List.of("close 15m"), k.probe.gateCalls, "new writes were blocked before the server was stopped");
        assertEquals(List.of("Installed=" + r.versionDir() + "/101/V10"), k.registry, "the installer's downgrade guard is kept current");
        // data preserved: database and key untouched, previous version folder kept for rollback
        assertArrayEquals(TestKit.DB, Files.readAllBytes(k.dataDir.resolve("data/clixsell.db")));
        assertEquals("secret-test-value", Files.readString(k.dataDir.resolve("keys/receipt-link.key")));
        assertTrue(Files.isRegularFile(k.appDir.resolve("versions").resolve(TestKit.OLD_DIR).resolve("server/clixsell-backend.jar")));
        // verified pre-update backup
        try (Stream<Path> b = Files.list(k.dataDir.resolve("backups"))) {
            List<Path> backups = b.toList();
            assertEquals(1, backups.size());
            Path dir = backups.get(0);
            assertFalse(dir.getFileName().toString().endsWith(".incomplete"));
            assertArrayEquals(TestKit.DB, Files.readAllBytes(dir.resolve("clixsell.db")));
            Map<String, Object> rec = Json.parseObject(Files.readString(dir.resolve("BACKUP.json")));
            assertEquals(Files2.sha256(TestKit.DB), ((Map<?, ?>) rec.get("sha256")).get("clixsell.db"));
            assertEquals("ok (fake)", rec.get("integrityCheck"), "M-04: the COPY passed SQLite's integrity check");
            assertEquals(List.of("clixsell.db"), k.integrityChecked);
        }
        // the download lived in updates\downloads (not in data\) and is removed after success
        try (Stream<Path> d = Files.list(k.dataDir.resolve("updates/downloads"))) {
            assertEquals(0, d.count());
        }
        assertEquals(2, UpdaterState.read(k.dataDir.resolve("updates/updater-state.json")).lastSequence());
        assertEquals(Phase.DONE, new UpdateJournal(k.dataDir.resolve("updates/journal.json")).read().phase());
        // and the next check finds nothing new
        assertOutcome(Outcome.NO_UPDATE, k.orchestrator("test").runOnce());
    }

    // 4
    @Test
    void s04_interruptedDownload_resumesWithRange() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        long half = Files.size(r.zip) / 2;
        k.server.cutAfterBytes = half;
        // first run: one attempt only, the connection drops: nothing installed, the partial file is kept
        Result first = k.orchestrator("test", k.pointer, 1).runOnce();
        assertOutcome(Outcome.REJECTED, first);
        assertTrue(first.detail().startsWith("NETWORK"), first.detail());
        Path partial = k.dataDir.resolve("updates/downloads/" + r.zip.getFileName() + ".partial");
        assertTrue(Files.exists(partial));
        assertTrue(Files.size(partial) > 0 && Files.size(partial) < Files.size(r.zip));
        assertUntouched(k);
        long kept = Files.size(partial);
        // next run resumes from where it stopped
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").runOnce());
        assertTrue(k.server.rangeHeaders.contains("/pkg/" + r.zip.getFileName() + " bytes=" + kept + "-"), k.server.rangeHeaders.toString());
        assertEquals(2, k.server.packageRequests.get(), "the first half was not downloaded again");
        assertEquals(r.versionDir(), k.current());
    }

    // 4b: a server that ignores Range still gives a correct file
    @Test
    void s04b_serverIgnoringRange_restartsCleanly() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        k.server.cutAfterBytes = 1000;
        k.server.ignoreRange = true;
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").runOnce());
    }

    // 5
    @Test
    void s05_corruptedPackage_isRejectedAndDeleted() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.server.corrupt = true;
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.REJECTED, res);
        assertTrue(res.detail().startsWith("HASH_MISMATCH"), res.detail());
        assertFalse(Files.exists(k.dataDir.resolve("updates/downloads/" + r.zip.getFileName() + ".partial")));
        assertFalse(Files.exists(k.appDir.resolve("versions").resolve(r.versionDir())));
        assertTrue(k.service.calls.isEmpty());
        assertUntouched(k);
    }

    // 5b: the outer hash matches the signed one, but a file inside differs from SHA256SUMS (bad build)
    @Test
    void s05b_fileInsidePackageNotMatchingSha256Sums_isRejected() throws Exception {
        TestKit k = kit("server");
        Release r = Release.next(101, 10, 2);
        r.tamperAfterSums.put("server/clixsell-backend.jar", "tampered".getBytes());
        k.publish(r);   // the signature over the package is valid; a file inside does not match SHA256SUMS
        k.probe.healthyDirs.add(r.versionDir());
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.REJECTED, res);
        assertTrue(res.detail().contains("hash mismatch: server/clixsell-backend.jar") || res.detail().startsWith("HASH_MISMATCH"), res.detail());
        assertFalse(Files.exists(k.appDir.resolve("versions").resolve(r.versionDir())));
        assertFalse(Files.exists(k.appDir.resolve("versions").resolve(r.versionDir() + ".staging")));
        assertUntouched(k);
    }

    // 6
    @Test
    void s06_invalidSignature_unknownKey_andModifiedManifest_areRejected() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        // a) manifest changed after signing (e.g. package URL swapped)
        String text = new String(r.manifest, java.nio.charset.StandardCharsets.UTF_8).replace("\"sequence\": 2", "\"sequence\": 3");
        k.server.files.put("/clixsell-manifest.json", text.getBytes(java.nio.charset.StandardCharsets.UTF_8));
        Result a = k.orchestrator("test").runOnce();
        assertTrue(a.detail().startsWith("BAD_SIGNATURE"), a.detail());
        // b) signed by a key nobody trusts
        KeyPair stranger = ReleaseSigning.newKeyPair();
        k.publish(Release.next(101, 10, 2), stranger, "test");
        Result b = k.orchestrator("test").runOnce();
        assertTrue(b.detail().startsWith("UNTRUSTED_KEY"), b.detail());
        // c) no / garbage signature
        k.server.files.put("/clixsell-manifest.json.sig", "{}".getBytes());
        assertTrue(k.orchestrator("test").runOnce().detail().startsWith("BAD_SIGNATURE"));
        assertEquals(0, k.server.packageRequests.get(), "an unverified manifest's package is never downloaded");
        assertUntouched(k);
    }

    // 6b: test keys can never update a production installation
    @Test
    void s06b_testKeyNeverAcceptedByProduction() throws Exception {
        TestKit k = kit("server");
        k.publish(Release.next(101, 10, 2));                                  // test manifest, test key
        Result a = k.orchestrator("production").runOnce();
        assertTrue(a.detail().startsWith("ENVIRONMENT_MISMATCH"), a.detail());
        k.publish(Release.next(101, 10, 2), k.testKey, "production");          // "production" manifest signed with a TEST key
        Result b = k.orchestrator("production").runOnce();
        assertTrue(b.detail().startsWith("ENVIRONMENT_MISMATCH"), b.detail());
        assertEquals(0, TrustStore.builtIn().count("test"), "the built-in trust store holds no test key");
        assertUntouched(k);
    }

    // 7
    @Test
    void s07_incompatibleVersion_isRejected() throws Exception {
        TestKit k = kit("server");
        Release r = Release.next(105, 11, 2);
        r.minInstalledBuild = 103;       // must go through 103 first
        k.publish(r);
        Result res = k.orchestrator("test").runOnce();
        assertTrue(res.detail().startsWith("INCOMPATIBLE_FROM_BUILD"), res.detail());
        assertUntouched(k);
    }

    // 8
    @Test
    void s08_downgrade_schemaDowngrade_andReplay_areRejected() throws Exception {
        TestKit k = kit("server");
        k.publish(Release.next(99, 10, 5));
        assertTrue(k.orchestrator("test").runOnce().detail().startsWith("DOWNGRADE"));
        k.publish(Release.next(101, 9, 5));
        assertTrue(k.orchestrator("test").runOnce().detail().startsWith("SCHEMA_DOWNGRADE"));
        // install sequence 5, then an OLDER signed manifest (sequence 4) for a newer build is a replay
        Release good = k.publish(Release.next(101, 10, 5));
        k.probe.healthyDirs.add(good.versionDir());
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").runOnce());
        k.publish(Release.next(102, 10, 4));
        Result replay = k.orchestrator("test").runOnce();
        assertTrue(replay.detail().startsWith("REPLAY"), replay.detail());
        assertEquals(good.versionDir(), k.current());
    }

    // 9
    @Test
    void s09_noInternet_changesNothing() throws Exception {
        TestKit k = kit("server");
        k.publish(Release.next(101, 10, 2));
        k.server.close();
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.REJECTED, res);
        assertTrue(res.detail().startsWith("NETWORK"), res.detail());
        assertTrue(k.service.calls.isEmpty());
        assertUntouched(k);
    }

    // 10 + 11
    @Test
    void s10_s11_activeSaleOrOpenShift_deferWithoutStopping() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        for (String reason : List.of("WRITE_IN_PROGRESS", "RECENT_ACTIVITY", "OPEN_SHIFTS")) {
            k.probe.readiness = new ServerProbe.Readiness(false, "not safe now: [" + reason + "]");
            Result res = k.orchestrator("test").runOnce();
            assertOutcome(Outcome.DEFERRED, res);
            assertTrue(res.detail().contains(reason));
            assertTrue(k.service.calls.isEmpty(), "the server is never stopped while unsafe");
            assertFalse(k.probe.gateCalls.contains("open"), "a refused gate was never closed");
            assertUntouched(k);
        }
        // the server not answering the readiness check is also "not safe" (fail closed)
        k.probe.readiness = new ServerProbe.Readiness(false, "the store server did not answer the readiness check");
        assertOutcome(Outcome.DEFERRED, k.orchestrator("test").runOnce());
        // once safe, the already verified, staged version is installed
        k.probe.readiness = new ServerProbe.Readiness(true, "safe");
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").runOnce());
    }

    // 12
    @Test
    void s12_serviceDoesNotStop_abortsAndKeepsServing() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        k.service.stopWorks = false;
        assertOutcome(Outcome.ABORTED, k.orchestrator("test").runOnce());
        assertUntouched(k);
        assertEquals(List.of("close 15m", "open"), k.probe.gateCalls, "sales are allowed again when the server keeps running");
        try (Stream<Path> b = Files.list(k.dataDir.resolve("backups"))) {
            assertEquals(0, b.count(), "no backup or switch after a failed stop");
        }
    }

    // 13
    @Test
    void s13_installFailure_switchOrBackupFails_previousVersionRestored() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        CurrentPointer failing = new CurrentPointer() {
            @Override
            public String target() throws IOException {
                return k.pointer.target();
            }

            @Override
            public void switchTo(String dir) throws IOException {
                if (dir.equals(r.versionDir())) throw new IOException("simulated: access denied");
                k.pointer.switchTo(dir);
            }
        };
        assertOutcome(Outcome.ABORTED, k.orchestrator("test", failing, 3).runOnce());
        assertUntouched(k);
        assertTrue(k.probe.healthy());
        // backup impossible (database missing): aborted before switching, server restarted
        TestKit.FakeService s = k.service;
        s.calls.clear();
        Files.move(k.dataDir.resolve("data/clixsell.db"), k.dataDir.resolve("data/moved.db"));
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.ABORTED, res);
        assertTrue(res.detail().contains("backup failed"), res.detail());
        assertEquals(TestKit.OLD_DIR, k.current());
        assertEquals(ServiceControl.State.RUNNING, s.state);
    }

    // 14 + 15
    @Test
    void s14_s15_newVersionUnhealthy_sameSchema_rollsBackAndNeverRetries() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));    // NOT in healthyDirs: it will not start
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.ROLLED_BACK, res);
        assertUntouched(k);
        assertTrue(k.probe.healthy());
        assertEquals(Phase.ROLLED_BACK, new UpdateJournal(k.dataDir.resolve("updates/journal.json")).read().phase());
        assertTrue(Files.exists(k.appDir.resolve("versions").resolve(r.versionDir())), "kept for diagnosis");
        Result again = k.orchestrator("test").runOnce();
        assertTrue(again.detail().startsWith("PREVIOUSLY_FAILED"), again.detail());
    }

    // 16
    @Test
    void s16_migrationFailure_neverDowngradesTheDatabase() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 11, 2));    // schema V10 -> V11, and it will not start
        Result res = k.orchestrator("test").runOnce();
        assertOutcome(Outcome.FAILED_NEEDS_ATTENTION, res);
        assertTrue(res.detail().contains("NOT downgraded"), res.detail());
        assertEquals(r.versionDir(), k.current(), "no automatic switch back to the old binaries");
        assertEquals(ServiceControl.State.STOPPED, k.service.state, "left stopped instead of running old code on a new schema");
        assertEquals(100, k.installed().build(), "install-state is not marked as updated");
        assertTrue(res.detail().contains("backup"), "the verified pre-update backup is named for the support person");
        assertEquals(List.of("Schema=11"), k.registry, "older installers refuse to put old code on the migrated database");
        // later checks do nothing automatic until a person resolves it
        k.publish(Release.next(102, 11, 3));
        assertOutcome(Outcome.FAILED_NEEDS_ATTENTION, k.orchestrator("test").runOnce());
    }

    // 16b: the schema cannot be recorded for the installer -> nothing switched
    @Test
    void s16b_schemaIncrease_withoutRegistryRecord_isAborted() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 11, 2));
        k.probe.healthyDirs.add(r.versionDir());
        k.registryWritable = false;
        assertOutcome(Outcome.ABORTED, k.orchestrator("test").runOnce());
        assertUntouched(k);
    }

    // 18
    @Test
    void s18_cashierComputers_waitForTheServer_thenUpdateOnlyTheApp() throws Exception {
        TestKit k = kit("cashier");
        Release r = Release.next(101, 11, 2);
        r.minServerBuild = 101;
        k.publish(r);
        k.serverBuild = null;     // server build unknown
        Result wait = k.orchestrator("test").runOnce();
        assertTrue(wait.detail().startsWith("WAIT_FOR_SERVER"), wait.detail());
        k.serverBuild = 100;      // server still old
        assertTrue(k.orchestrator("test").runOnce().detail().startsWith("WAIT_FOR_SERVER"));
        k.serverBuild = 101;      // the store server was updated first
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").runOnce());
        assertEquals(r.versionDir(), k.current());
        assertTrue(k.service.calls.isEmpty(), "a cashier computer has no server service to touch");
        try (Stream<Path> b = Files.list(k.dataDir.resolve("backups"))) {
            assertEquals(0, b.count(), "no database on a cashier computer");
        }
    }

    // 19
    @Test
    void s19_secondUpdater_isRefused_inProcessAndAcrossProcesses() throws Exception {
        TestKit k = kit("server");
        k.publish(Release.next(101, 10, 2));
        Path lock = k.dataDir.resolve("updates/updater.lock");
        try (UpdaterLock held = UpdaterLock.acquire(lock)) {
            assertOutcome(Outcome.BUSY, k.orchestrator("test").runOnce());
        }
        Process other = new ProcessBuilder(Path.of(System.getProperty("java.home"), "bin", "java").toString(), "-cp",
                System.getProperty("java.class.path"), LockHolder.class.getName(), lock.toString()).redirectErrorStream(true).start();
        try {
            var reader = new java.io.BufferedReader(new java.io.InputStreamReader(other.getInputStream()));
            String line;
            do {
                line = reader.readLine();   // skips JVM notices such as "Picked up JAVA_TOOL_OPTIONS"
            } while (line != null && !line.equals("LOCKED"));
            assertEquals("LOCKED", line);
            assertOutcome(Outcome.BUSY, k.orchestrator("test").runOnce());
            assertTrue(k.service.calls.isEmpty());
        } finally {
            other.destroyForcibly().waitFor();
        }
        // the OS released the lock of the killed process: no stale lock
        k.probe.healthyDirs.add(Release.next(101, 10, 2).versionDir());
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").runOnce());
    }

    // 20: power failure at every step
    @Test
    void s20_powerFailure_beforeSwitch_restartsPreviousVersion() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        for (Phase p : List.of(Phase.STAGED, Phase.STOPPING, Phase.BACKED_UP)) {
            k.service.state = ServiceControl.State.STOPPED;
            journal(k, p, r, 10);
            Result res = k.orchestrator("test").recover();
            assertOutcome(Outcome.ABORTED, res);
            assertEquals(TestKit.OLD_DIR, k.current());
            if (p != Phase.STAGED) assertEquals(ServiceControl.State.RUNNING, k.service.state, p.name());
        }
    }

    @Test
    void s20b_powerFailure_duringSwitch_repairsEitherWay() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        PackageStager.stage(fetch(k, r), k.appDir.resolve("versions"), manifest(k, r));
        k.probe.healthyDirs.add(r.versionDir());
        // a) the link had not been changed yet
        k.service.state = ServiceControl.State.STOPPED;
        journal(k, Phase.SWITCHING, r, 10);
        assertOutcome(Outcome.ABORTED, k.orchestrator("test").recover());
        assertEquals(TestKit.OLD_DIR, k.current());
        assertEquals(ServiceControl.State.RUNNING, k.service.state);
        // b) the link was already switched: the new version is verified and the update completed
        k.service.state = ServiceControl.State.STOPPED;
        k.pointer.switchTo(r.versionDir());
        journal(k, Phase.SWITCHING, r, 10);
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").recover());
        assertEquals(101, k.installed().build());
    }

    @Test
    void s20c_powerFailure_afterSwitch_unhealthy_rollsBack_orNeedsAttention() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        PackageStager.stage(fetch(k, r), k.appDir.resolve("versions"), manifest(k, r));
        k.pointer.switchTo(r.versionDir());
        k.service.state = ServiceControl.State.STOPPED;
        journal(k, Phase.SWITCHED, r, 10);
        assertOutcome(Outcome.ROLLED_BACK, k.orchestrator("test").recover());
        assertEquals(TestKit.OLD_DIR, k.current());
        // interrupted in the middle of a rollback: finished on the next start
        k.pointer.switchTo(r.versionDir());
        journal(k, Phase.ROLLING_BACK, r, 10);
        assertOutcome(Outcome.ROLLED_BACK, k.orchestrator("test").recover());
        assertEquals(TestKit.OLD_DIR, k.current());
        // a schema change: never rolled back automatically
        k.pointer.switchTo(r.versionDir());
        journal(k, Phase.SWITCHED, r, 11);
        assertOutcome(Outcome.FAILED_NEEDS_ATTENTION, k.orchestrator("test").recover());
        assertEquals(r.versionDir(), k.current());
    }

    @Test
    void s20d_realCrashMidUpdate_thenRecoveryOnNextStart() throws Exception {
        TestKit k = kit("server");
        Release r = k.publish(Release.next(101, 10, 2));
        k.probe.healthyDirs.add(r.versionDir());
        class PowerCut extends Error {
        }
        CurrentPointer cutAfterSwitch = new CurrentPointer() {
            @Override
            public String target() throws IOException {
                return k.pointer.target();
            }

            @Override
            public void switchTo(String dir) throws IOException {
                k.pointer.switchTo(dir);
                throw new PowerCut();      // the machine dies right after the link changed
            }
        };
        assertThrows(PowerCut.class, () -> k.orchestrator("test", cutAfterSwitch, 3).runOnce());
        assertEquals(Phase.SWITCHING, new UpdateJournal(k.dataDir.resolve("updates/journal.json")).read().phase());
        k.service.state = ServiceControl.State.STOPPED;   // after the reboot
        assertOutcome(Outcome.INSTALLED, k.orchestrator("test").recover());
        assertEquals(r.versionDir(), k.current());
        assertEquals(101, k.installed().build());
        assertArrayEquals(TestKit.DB, Files.readAllBytes(k.dataDir.resolve("data/clixsell.db")));
    }

    // helpers
    private static void journal(TestKit k, Phase p, Release r, int toSchema) throws IOException {
        new UpdateJournal(k.dataDir.resolve("updates/journal.json")).write(new Entry(p, TestKit.OLD_DIR, r.versionDir(), 100, r.build,
                10, toSchema, r.sequence, null, "test", TestKit.NOW.toString()));
    }

    private static Path fetch(TestKit k, Release r) {
        return r.zip;
    }

    private static ReleaseManifest manifest(TestKit k, Release r) throws Exception {
        return ReleaseManifest.parse(r.manifest);
    }
}
