package com.clixsell.updater;

import com.clixsell.updater.TestKit.Release;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.function.Function;

import static org.junit.jupiter.api.Assertions.*;

/**
 * The live update state the updater reports to the local store server (shown in the desktop app), and the two
 * requests a store administrator can make there: "check now" and "postpone". Reports are display only: they must
 * never change what an update does, and the security checks run exactly as before.
 */
class StatusReportingTest {

    @TempDir
    Path tmp;

    /** A clock that the fake sleeper moves forward, so hours pass instantly. */
    static final class MovingClock extends Clock {
        Instant now = Instant.parse("2026-12-16T10:00:00Z");

        @Override public ZoneOffset getZone() { return ZoneOffset.UTC; }
        @Override public Clock withZone(java.time.ZoneId zone) { return this; }
        @Override public Instant instant() { return now; }
    }

    /** Records every report; the answer (administrator requests) is decided by {@code answer}. */
    static final class FakeReporter implements StatusReporter {
        final List<Map<String, Object>> reports = new CopyOnWriteArrayList<>();
        volatile Function<Integer, Requests> answer = n -> Requests.NONE;

        @Override
        public Requests report(Map<String, Object> status) {
            reports.add(status);
            return answer.apply(reports.size());
        }

        List<String> states() {
            List<String> s = new ArrayList<>();
            for (Map<String, Object> r : reports) s.add(String.valueOf(r.get("state")));
            return s;
        }
    }

    private record Run(List<Duration> sleeps, int exit) {
    }

    private Run loop(TestKit k, boolean enabled, int checks, FakeReporter rep, MovingClock clock) throws Exception {
        List<Duration> sleeps = new ArrayList<>();
        ServiceLoop l = new ServiceLoop(() -> new ServiceLoop.Settings(enabled, "test", Duration.ofHours(6), Duration.ofMinutes(5),
                Duration.ofMinutes(30), () -> k.orchestrator("test"), rep), k.log::add, new Random(1));
        l.clock = clock;
        l.sleeper = d -> {
            sleeps.add(d);
            clock.now = clock.now.plus(d);
            return true;
        };
        l.maxChecks = checks;
        return new Run(sleeps, l.run());
    }

    @Test
    void waitingUpdater_reportsEvery30Seconds_withTheNextCheckTime_andChecksOnTime() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            k.publish(new Release("1.0.0", 100, 10, "aaaaaaa" + "0".repeat(33)));   // nothing new
            FakeReporter rep = new FakeReporter();
            MovingClock clock = new MovingClock();
            Instant start = clock.now;
            Run r = loop(k, true, 1, rep, clock);
            assertEquals(10, r.sleeps().size(), "5 minutes in 30-second steps");
            assertTrue(r.sleeps().stream().allMatch(d -> d.equals(ServiceLoop.POLL)));
            assertEquals(start.plus(Duration.ofMinutes(5)).toString(), rep.reports.get(0).get("nextCheckAt"));
            assertEquals("IDLE", rep.reports.get(0).get("state"));
            assertEquals("test", rep.reports.get(0).get("environment"));
            assertEquals(Boolean.TRUE, rep.reports.get(0).get("enabled"));
            List<String> s = rep.states();
            assertTrue(s.contains("CHECKING"), s.toString());
            assertEquals("UP_TO_DATE", s.get(s.size() - 1), "the real outcome of the check: " + s);
        }
    }

    @Test
    void checkNow_fromTheApp_startsTheCheckAtOnce_onlyOncePerRequest() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            k.publish(new Release("1.0.0", 100, 10, "aaaaaaa" + "0".repeat(33)));
            FakeReporter rep = new FakeReporter();
            MovingClock clock = new MovingClock();
            Instant askedAt = clock.now.plusSeconds(61);
            // the administrator presses "Check now" a minute after the updater started; the server keeps answering with it
            rep.answer = n -> clock.now.isBefore(askedAt) ? StatusReporter.Requests.NONE : new StatusReporter.Requests(askedAt, null);
            Run r = loop(k, true, 2, rep, clock);
            assertTrue(k.log.stream().anyMatch(l -> l.contains("check requested by a store administrator")), String.join("\n", k.log));
            long early = r.sleeps().stream().limit(3).mapToLong(Duration::toSeconds).sum();
            assertEquals(90, early, "first check after 90 s (the 30-second step after the request), not 5 minutes: " + r.sleeps());
            // the same request does not trigger again: the second check waits the regular ~6 hours
            long total = r.sleeps().stream().mapToLong(Duration::toSeconds).sum();
            assertTrue(total >= 90 + 324 * 60, "second check waited the regular interval, total " + total + " s");
            assertEquals(2, k.log.stream().filter(l -> l.startsWith("NO_UPDATE: up to date")).count());
        }
    }

    @Test
    void postponed_noRequestToTheFeed_untilThePostponementEnds_thenInstalls() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            Release n = k.publish(Release.next(101, 10, 2));
            k.probe.healthyDirs.add(n.versionDir());
            FakeReporter rep = new FakeReporter();
            MovingClock clock = new MovingClock();
            Instant until = clock.now.plus(Duration.ofHours(2));
            rep.answer = x -> new StatusReporter.Requests(null, until);
            Run r = loop(k, true, 1, rep, clock);
            assertEquals(0, r.exit());
            assertEquals(0, k.server.packageRequests.get(), "postponed: nothing downloaded");
            assertTrue(k.server.rangeHeaders.isEmpty(), "postponed: not even the manifest was requested");
            assertEquals(TestKit.OLD_DIR, k.current());
            assertTrue(rep.states().contains("POSTPONED"), rep.states().toString());
            assertTrue(k.log.stream().anyMatch(l -> l.startsWith("POSTPONED: a store administrator postponed")));
            // after the postponement the next check installs normally (all checks unchanged)
            Run after = loop(k, true, 3, rep, clock);
            assertEquals(Main.RESTART_FOR_NEW_UPDATER, after.exit());
            assertEquals(n.versionDir(), k.current());
            assertEquals("INSTALLED", rep.states().get(rep.states().size() - 1));
        }
    }

    @Test
    void anUpdate_reportsAvailable_realDownloadBytes_verifying_installing_andTheOutcome() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            Release n = k.publish(Release.next(101, 10, 2));
            k.probe.healthyDirs.add(n.versionDir());
            FakeReporter rep = new FakeReporter();
            Run r = loop(k, true, 1, rep, new MovingClock());
            assertEquals(Main.RESTART_FOR_NEW_UPDATER, r.exit());
            List<String> s = rep.states();
            int avail = s.indexOf("AVAILABLE"), down = s.indexOf("DOWNLOADING"), ver = s.indexOf("VERIFYING"),
                    inst = s.indexOf("INSTALLING"), done = s.lastIndexOf("INSTALLED");
            assertTrue(avail >= 0 && avail < down && down < ver && ver < inst && inst < done, s.toString());
            Map<String, Object> last = null;
            for (Map<String, Object> m : rep.reports) if ("DOWNLOADING".equals(m.get("state"))) last = m;
            assertNotNull(last);
            long size = Files.size(n.zip);
            assertEquals(size, last.get("totalBytes"), "the signed package size");
            assertEquals(size, last.get("downloadedBytes"), "the last progress report is the whole file");
            Map<String, Object> fin = rep.reports.get(rep.reports.size() - 1);
            assertEquals(TestKit.OLD_DIR, fin.get("fromVersionDir"));
            assertEquals(n.versionDir(), fin.get("toVersionDir"));
            assertEquals(101L, fin.get("toBuild"));
        }
    }

    @Test
    void rejectedAndRolledBack_areReportedAsSuch_reportsNeverChangeTheDecision() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            // a downgrade is still refused, and the app is told so
            k.publish(new Release("0.9.0", 99, 10, "9999999" + "0".repeat(33)));
            FakeReporter rep = new FakeReporter();
            loop(k, true, 1, rep, new MovingClock());
            assertEquals("REJECTED", rep.states().get(rep.states().size() - 1));
            assertEquals(TestKit.OLD_DIR, k.current());
            // a release that never becomes healthy: rolled back, and reported as such (no fake success)
            Release bad = k.publish(Release.next(102, 10, 3));
            FakeReporter rep2 = new FakeReporter();
            loop(k, true, 1, rep2, new MovingClock());
            assertEquals("ROLLED_BACK", rep2.states().get(rep2.states().size() - 1));
            assertEquals(TestKit.OLD_DIR, k.current());
            assertNotEquals(bad.versionDir(), k.current());
        }
    }

    @Test
    void disabledProductionInstallation_reportsDisabled_andStillMakesNoRequest() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            k.publish(Release.next(101, 10, 2));
            FakeReporter rep = new FakeReporter();
            rep.answer = n -> new StatusReporter.Requests(Instant.parse("2026-12-16T10:00:10Z"), null);   // even "check now"
            loop(k, false, 2, rep, new MovingClock());
            assertEquals(0, k.server.packageRequests.get());
            assertTrue(k.server.rangeHeaders.isEmpty());
            assertTrue(rep.states().contains("DISABLED"), rep.states().toString());
            assertFalse(rep.states().contains("CHECKING"));
        }
    }

    @Test
    void aReporterThatFails_neverStopsTheUpdate() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            Release n = k.publish(Release.next(101, 10, 2));
            k.probe.healthyDirs.add(n.versionDir());
            // a status sink that throws (e.g. the server is stopped mid-update): the orchestrator ignores it
            UpdateOrchestrator o = k.orchestrator("test");
            o.onStatus(s -> { throw new IllegalStateException("server stopped"); });
            assertEquals(UpdateOrchestrator.Outcome.INSTALLED, o.runOnce().outcome());
            assertEquals(n.versionDir(), k.current());
        }
    }

    @Test
    void httpReporter_sendsTheToken_andReadsTheRequests_failsQuietly() throws Exception {
        com.sun.net.httpserver.HttpServer http = com.sun.net.httpserver.HttpServer.create(new java.net.InetSocketAddress("127.0.0.1", 0), 0);
        List<String> seen = new CopyOnWriteArrayList<>();
        http.createContext("/api/system/update-status/report", ex -> {
            String body = new String(ex.getRequestBody().readAllBytes());
            seen.add(ex.getRequestHeaders().getFirst("X-ClixSell-Update-Token") + " " + body);
            byte[] out = "{\"checkRequestedAt\":\"2026-12-16T10:01:00Z\",\"postponedUntil\":null}".getBytes();
            ex.sendResponseHeaders(200, out.length);
            ex.getResponseBody().write(out);
            ex.close();
        });
        http.start();
        try {
            Path token = tmp.resolve("update-gate.token");
            Files.writeString(token, "tok-123\n");
            StatusReporter.Http r = new StatusReporter.Http(java.net.URI.create("http://127.0.0.1:" + http.getAddress().getPort() + "/"), token);
            StatusReporter.Requests q = r.report(Map.of("state", "IDLE"));
            assertEquals(Instant.parse("2026-12-16T10:01:00Z"), q.checkRequestedAt());
            assertNull(q.postponedUntil());
            assertTrue(seen.get(0).startsWith("tok-123 {"), seen.get(0));
            assertTrue(seen.get(0).contains("\"state\": \"IDLE\""), seen.get(0));
            // no token file / server gone: NONE, no exception
            assertSame(StatusReporter.Requests.NONE, new StatusReporter.Http(java.net.URI.create("http://127.0.0.1:1/"), token).report(Map.of("state", "IDLE")));
            int before = seen.size();
            assertSame(StatusReporter.Requests.NONE, new StatusReporter.Http(java.net.URI.create("http://127.0.0.1:" + http.getAddress().getPort() + "/"),
                    tmp.resolve("missing.token")).report(Map.of("state", "IDLE")));
            assertEquals(before, seen.size(), "without the token file nothing is sent");
        } finally {
            http.stop(0);
        }
    }
}
