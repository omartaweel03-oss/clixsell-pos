package com.clixsell.updater;

import com.clixsell.updater.TestKit.Release;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Random;

import static org.junit.jupiter.api.Assertions.*;

/** The service schedule (6 h default, deferred retry, disabled production) and the least-privilege file handling. */
class ServiceLoopAndConfigTest {

    @TempDir
    Path tmp;

    @Test
    void defaults_every6Hours_firstCheckAfter5Minutes_deferredRetry30Minutes_productionDisabled() throws Exception {
        Path data = tmp.resolve("data");
        Files.createDirectories(data.resolve("config"));
        UpdaterConfig c = UpdaterConfig.read(data);
        assertEquals(Duration.ofHours(6), c.checkInterval());
        assertEquals(Duration.ofMinutes(5), c.initialDelay());
        assertEquals(Duration.ofMinutes(30), c.deferredRetry());
        assertFalse(c.updatesEnabled(), "production stays off until an approved production key is built in");
        Files.writeString(data.resolve("config/updater.json"), "{\"checkIntervalHours\":0.1}");
        assertThrows(java.io.IOException.class, () -> UpdaterConfig.read(data), "less than 1 hour is refused");
        Files.writeString(data.resolve("config/updater.json"), "{\"checkIntervalHours\":12,\"initialDelaySeconds\":10}");
        assertEquals(Duration.ofHours(12), UpdaterConfig.read(data).checkInterval());
        Files.writeString(data.resolve("config/clixsell-client.json"), "{\"mode\":\"cashier\",\"serverUrl\":\"http://192.168.1.5:8080/api\"}");
        assertEquals("http://192.168.1.5:8080/api", UpdaterConfig.read(data).storeServerApi().toString());
    }

    private record Run(List<Duration> sleeps, List<String> log, int exit) {
    }

    private Run loop(TestKit k, boolean enabled, int checks) throws Exception {
        List<Duration> sleeps = new ArrayList<>();
        ServiceLoop l = new ServiceLoop(() -> new ServiceLoop.Settings(enabled, "test", Duration.ofHours(6), Duration.ofMinutes(5),
                Duration.ofMinutes(30), () -> k.orchestrator("test")), k.log::add, new Random(1));
        l.sleeper = d -> {
            sleeps.add(d);
            return true;
        };
        l.maxChecks = checks;
        int exit = l.run();
        return new Run(sleeps, new ArrayList<>(k.log), exit);
    }

    @Test
    void serviceLoop_checksAfterTheInitialDelay_thenAbout6Hours_andRetriesDeferredSooner() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            k.publish(new Release("1.0.0", 100, 10, "aaaaaaa" + "0".repeat(33)));   // nothing new
            Run r = loop(k, true, 2);
            assertEquals(Duration.ofMinutes(5), r.sleeps().get(0));
            Duration second = r.sleeps().get(1);
            assertTrue(second.compareTo(Duration.ofMinutes(324)) >= 0 && second.compareTo(Duration.ofHours(6)) <= 0, second.toString());
            assertTrue(r.log().stream().anyMatch(l -> l.startsWith("NO_UPDATE")));
            // deferred (open shift): next try after 30 minutes, not 6 hours
            Release n = k.publish(Release.next(101, 10, 2));
            k.probe.healthyDirs.add(n.versionDir());
            k.probe.readiness = new ServerProbe.Readiness(false, "not safe now: [OPEN_SHIFTS]");
            Run d = loop(k, true, 2);
            assertEquals(Duration.ofMinutes(30), d.sleeps().get(1));
            // once installed the service asks Windows to restart it (to run the new updater)
            k.probe.readiness = new ServerProbe.Readiness(true, "safe");
            Run i = loop(k, true, 3);
            assertEquals(Main.RESTART_FOR_NEW_UPDATER, i.exit());
            assertEquals(n.versionDir(), k.current());
        }
    }

    @Test
    void disabledUpdates_makeNoRequestAtAll() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            k.publish(Release.next(101, 10, 2));
            Run r = loop(k, false, 3);
            assertEquals(0, k.server.packageRequests.get());
            assertTrue(k.server.rangeHeaders.isEmpty(), "not even the manifest was requested");
            assertTrue(r.log().stream().anyMatch(l -> l.contains("automatic updates are DISABLED")));
            assertEquals(TestKit.OLD_DIR, k.current());
        }
    }

    @Test
    void installState_isRewrittenInPlace_andRecoveredFromTheUpdatersCopyAfterAPowerCut() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            Path file = k.dataDir.resolve("config/install-state.json");
            Path pending = k.dataDir.resolve("updates/install-state.pending.json");
            boolean unix = file.getFileSystem().supportedFileAttributeViews().contains("unix");
            Object key = unix ? Files.getAttribute(file, "unix:ino") : null;
            InstalledState s = k.installed().updatedTo("1.0.1", 101, 10, "1.0.1-bbbbbbb", "b".repeat(40), "now");
            s.write(file, pending);
            if (unix) assertEquals(key, Files.getAttribute(file, "unix:ino"), "same file (its permissions stay), not a new one");
            assertEquals(101, InstalledState.read(file, pending).build());
            Files.writeString(file, "{\"mode\":\"ser");   // torn write
            assertEquals(101, InstalledState.read(file, pending).build());
            assertEquals("127.0.0.1", InstalledState.read(file, pending).raw().get("bindAddress"));
        }
    }

    @Test
    void httpProbe_usesTheTokenFile_andReadsTheServerBuild() throws Exception {
        com.sun.net.httpserver.HttpServer http = com.sun.net.httpserver.HttpServer.create(new java.net.InetSocketAddress("127.0.0.1", 0), 0);
        List<String> seen = new ArrayList<>();
        http.createContext("/api/system/update-gate", ex -> {
            String body = new String(ex.getRequestBody().readAllBytes());
            seen.add(ex.getRequestHeaders().getFirst("X-ClixSell-Update-Token") + " " + body);
            boolean ok = "secret-token".equals(ex.getRequestHeaders().getFirst("X-ClixSell-Update-Token"));
            byte[] out = (ok ? "{\"closed\":true,\"reasons\":[]}" : "{}").getBytes();
            ex.sendResponseHeaders(ok ? 200 : 403, out.length);
            ex.getResponseBody().write(out);
            ex.close();
        });
        http.createContext("/api/system/compatibility", ex -> {
            byte[] out = "{\"product\":\"ClixSell POS\",\"build\":105,\"apiLevel\":1}".getBytes();
            ex.sendResponseHeaders(200, out.length);
            ex.getResponseBody().write(out);
            ex.close();
        });
        http.start();
        try {
            java.net.URI base = java.net.URI.create("http://127.0.0.1:" + http.getAddress().getPort() + "/");
            Path token = tmp.resolve("update-gate.token");
            ServerProbe.Http probe = new ServerProbe.Http(base, token);
            assertFalse(probe.closeGate(Duration.ofMinutes(15)).safe(), "no token file: fail closed");
            Files.writeString(token, "wrong");
            assertFalse(probe.closeGate(Duration.ofMinutes(15)).safe());
            Files.writeString(token, "secret-token\n");
            assertTrue(probe.closeGate(Duration.ofMinutes(15)).safe());
            assertTrue(seen.get(seen.size() - 1).contains("\"leaseSeconds\":900"));
            assertFalse(probe.healthy(), "no health endpoint: not healthy");
            assertEquals(105, ServerProbe.Http.serverBuild(base.resolve("api")));
            assertNull(ServerProbe.Http.serverBuild(java.net.URI.create("http://127.0.0.1:1/api")), "unreachable server: unknown");
        } finally {
            http.stop(0);
        }
    }
}
