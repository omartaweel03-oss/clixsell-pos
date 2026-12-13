package com.clixsell.pos.system;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import java.io.File;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Automatic updates: the update gate closes the race between "the store is idle" and "stop the server": once closed,
 * every new write is refused (503, nothing saved) until the updater opens it again or the lease ends. Only a local
 * caller that can read the server's token file may use it.
 */
class UpdateGateApiTest extends ApiTestBase {

    private static final String URL = "/api/system/update-gate";

    @Autowired
    WriteActivityTracker activity;

    @BeforeEach
    @AfterEach
    void reset() {
        activity.resetForTests();
    }

    @Autowired
    private UpdateGateController gateController;

    /** This context's token (other cached test contexts may have rewritten the shared file since). */
    private String token() {
        return gateController.tokenForTests();
    }

    private static MockHttpServletRequestBuilder gate(String json, String token, String from) {
        MockHttpServletRequestBuilder b = post(URL).with(r -> { r.setRemoteAddr(from); return r; })
                .contentType(MediaType.APPLICATION_JSON).content(json);
        return token == null ? b : b.header("X-ClixSell-Update-Token", token);
    }

    @Test
    void tokenFileIsWritten_andTheGateNeedsLoopbackAndTheToken() throws Exception {
        assertThat(token()).matches("[0-9a-f]{64}");
        assertThat(Files.readString(Path.of("test-update/update-gate.token")).trim()).matches("[0-9a-f]{64}");
        String close = "{\"action\":\"close\",\"leaseSeconds\":600}";
        mvc.perform(gate(close, token(), "192.168.1.9")).andExpect(status().isNotFound());
        mvc.perform(gate(close, null, "127.0.0.1")).andExpect(status().isForbidden());
        mvc.perform(gate(close, "0".repeat(64), "127.0.0.1")).andExpect(status().isForbidden());
        mvc.perform(gate("{\"action\":\"x\"}", token(), "127.0.0.1")).andExpect(status().isBadRequest());
        assertThat(activity.gateClosed()).isFalse();
    }

    @Test
    void closedGate_refusesNewWrites_keepsReads_andReopens() throws Exception {
        StoreSetup shop = setupStore("Gate Shop", "gate");
        activity.resetForTests();
        mvc.perform(gate("{\"action\":\"close\",\"leaseSeconds\":600}", token(), "127.0.0.1"))
                .andExpect(status().isOk()).andExpect(jsonPath("$.closed").value(true));
        assertThat(activity.gateClosed()).isTrue();
        long before = db.queryForObject("SELECT COUNT(*) FROM products", Long.class);
        mvc.perform(post("/api/products").header("Authorization", bearer(shop.adminToken()))
                        .contentType(MediaType.APPLICATION_JSON)
                        .content(productJson("Tea 100g", "6291041500220", 3.5, 10, 2, "Supplier A")))
                .andExpect(status().isServiceUnavailable())
                .andExpect(jsonPath("$.code").value("UPDATE_IN_PROGRESS"));
        assertThat(db.queryForObject("SELECT COUNT(*) FROM products", Long.class)).as("nothing saved").isEqualTo(before);
        mvc.perform(get("/api/products").header("Authorization", bearer(shop.adminToken()))).andExpect(status().isOk());
        mvc.perform(get("/api/system/update-readiness").with(r -> { r.setRemoteAddr("127.0.0.1"); return r; }))
                .andExpect(jsonPath("$.gateClosed").value(true));
        // the updater decided not to stop the server: open again, writes work
        mvc.perform(gate("{\"action\":\"open\"}", token(), "127.0.0.1")).andExpect(status().isOk());
        mvc.perform(post("/api/products").header("Authorization", bearer(shop.adminToken()))
                        .contentType(MediaType.APPLICATION_JSON)
                        .content(productJson("Tea 100g", "6291041500220", 3.5, 10, 2, "Supplier A")))
                .andExpect(status().isCreated());
    }

    @Test
    void gateRefusesToClose_whenAShiftIsOpen_orTheStoreWasJustBusy() throws Exception {
        StoreSetup shop = setupStore("Busy Gate Shop", "bgate");
        mvc.perform(gate("{\"action\":\"close\"}", token(), "127.0.0.1"))
                .andExpect(status().isConflict()).andExpect(jsonPath("$.reasons[0]").value("RECENT_ACTIVITY"));
        openCashShifts(shop);
        activity.resetForTests();
        mvc.perform(gate("{\"action\":\"close\"}", token(), "127.0.0.1"))
                .andExpect(status().isConflict()).andExpect(jsonPath("$.reasons[0]").value("OPEN_SHIFTS"));
        assertThat(activity.gateClosed()).isFalse();
    }

    @Test
    void quietSeconds_mayOnlyShortenTheQuietPeriod_neverBelow30s_andNeverIgnoresOpenShifts() throws Exception {
        StoreSetup shop = setupStore("Manual Setup Shop", "msetup");
        activity.resetForTests();
        // a sale 45 s ago: the configured 600 s quiet period refuses; setup's 60 s does too; 30 s (the minimum) allows
        activity.lastFinishedForTests(java.time.Instant.now().minusSeconds(45));
        mvc.perform(gate("{\"action\":\"close\"}", token(), "127.0.0.1"))
                .andExpect(status().isConflict()).andExpect(jsonPath("$.reasons[0]").value("RECENT_ACTIVITY"));
        mvc.perform(gate("{\"action\":\"close\",\"quietSeconds\":60}", token(), "127.0.0.1"))
                .andExpect(status().isConflict()).andExpect(jsonPath("$.quietSeconds").value(60));
        mvc.perform(gate("{\"action\":\"close\",\"quietSeconds\":0}", token(), "127.0.0.1"))
                .andExpect(status().isOk()).andExpect(jsonPath("$.quietSeconds").value(30));
        mvc.perform(gate("{\"action\":\"open\"}", token(), "127.0.0.1")).andExpect(status().isOk());
        // it can never LENGTHEN the configured period into a denial of updates, nor skip the open-shift rule
        activity.lastFinishedForTests(java.time.Instant.now().minusSeconds(700));
        mvc.perform(gate("{\"action\":\"close\",\"quietSeconds\":100000}", token(), "127.0.0.1"))
                .andExpect(status().isOk()).andExpect(jsonPath("$.quietSeconds").value(600));
        mvc.perform(gate("{\"action\":\"open\"}", token(), "127.0.0.1")).andExpect(status().isOk());
        openCashShifts(shop);
        activity.resetForTests();
        mvc.perform(gate("{\"action\":\"close\",\"quietSeconds\":30}", token(), "127.0.0.1"))
                .andExpect(status().isConflict()).andExpect(jsonPath("$.reasons[0]").value("OPEN_SHIFTS"));
        assertThat(activity.gateClosed()).isFalse();
    }

    @Test
    void race_aWriteInProgressBlocksClosing_andAClosedGateBlocksEveryLaterWrite() throws Exception {
        // a write holds the critical section open; the gate must not close underneath it
        CountDownLatch inside = new CountDownLatch(1), release = new CountDownLatch(1);
        ExecutorService ex = Executors.newFixedThreadPool(9);
        try {
            Future<?> write = ex.submit(() -> {
                activity.doFilter(write("POST", "/api/sales"), new org.springframework.mock.web.MockHttpServletResponse(), (q, s) -> {
                    inside.countDown();
                    try {
                        release.await();
                    } catch (InterruptedException e) {
                        Thread.currentThread().interrupt();
                    }
                });
                return null;
            });
            inside.await();
            assertThat(activity.tryCloseGate(java.time.Duration.ofMinutes(5), java.time.Duration.ZERO, () -> 0)).containsExactly("WRITE_IN_PROGRESS");
            release.countDown();
            write.get();
            // now idle: close; then many concurrent writes: none passes
            assertThat(activity.tryCloseGate(java.time.Duration.ofMinutes(5), java.time.Duration.ZERO, () -> 0)).isEmpty();
            List<Future<Integer>> codes = new ArrayList<>();
            for (int i = 0; i < 8; i++) {
                codes.add(ex.submit(() -> {
                    var res = new org.springframework.mock.web.MockHttpServletResponse();
                    activity.doFilter(write("POST", "/api/sales"), res, (q, s) -> ((jakarta.servlet.http.HttpServletResponse) s).setStatus(201));
                    return res.getStatus();
                }));
            }
            for (Future<Integer> c : codes) assertThat(c.get()).isEqualTo(503);
            assertThat(activity.inFlight()).isZero();
        } finally {
            ex.shutdownNow();
        }
    }

    private static org.springframework.mock.web.MockHttpServletRequest write(String method, String uri) {
        var r = new org.springframework.mock.web.MockHttpServletRequest(method, uri);
        r.setRequestURI(uri);
        return r;
    }

    @Test
    void compatibility_reportsBuildFromReleaseJson_andNullWhenUnknown() throws Exception {
        mvc.perform(get("/api/system/compatibility"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.product").value("ClixSell POS"))
                .andExpect(jsonPath("$.apiLevel").value(1))
                .andExpect(jsonPath("$.build").isEmpty());   // run from sources: unknown (cashiers wait)
        File rj = Files.createTempFile("release", ".json").toFile();
        Files.writeString(rj.toPath(), "{\"version\":\"1.0.0\",\"build\":123}");
        assertThat(CompatibilityController.readBuild(rj)).isEqualTo(123);
        Files.writeString(rj.toPath(), "{\"build\":\"x\"}");
        assertThat(CompatibilityController.readBuild(rj)).isNull();
        assertThat(CompatibilityController.readBuild(new File("missing.json"))).isNull();
        rj.delete();
    }
}
