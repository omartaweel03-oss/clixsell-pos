package com.clixsell.pos.system;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * The update as the desktop app shows it: only the REAL state reported by the updater on this computer (loopback +
 * the per-start token), the running release and the installation record; administrators may ask for a check or a
 * postponement, never change sources or trust. None of it counts as store activity or is blocked by the update gate.
 */
class UpdateStatusApiTest extends ApiTestBase {

    private static final String STATUS = "/api/system/update-status";
    private static final String REPORT = "/api/system/update-status/report";

    @Autowired
    UpdateStatusController controller;
    @Autowired
    UpdateGateController gate;
    @Autowired
    WriteActivityTracker activity;

    @BeforeEach
    @AfterEach
    void reset() {
        controller.resetForTests();
        activity.resetForTests();
    }

    private MockHttpServletRequestBuilder report(String json, String token, String from) {
        MockHttpServletRequestBuilder b = post(REPORT).with(r -> { r.setRemoteAddr(from); return r; })
                .contentType(MediaType.APPLICATION_JSON).content(json);
        return token == null ? b : b.header("X-ClixSell-Update-Token", token);
    }

    private static final String DOWNLOADING = "{\"state\":\"DOWNLOADING\",\"detail\":\"downloading ClixSell-1.0.1-abcdef1.zip\","
            + "\"fromVersionDir\":\"1.0.0-03d38cc\",\"toVersion\":\"1.0.1\",\"toBuild\":2,\"toVersionDir\":\"1.0.1-abcdef1\","
            + "\"downloadedBytes\":5000,\"totalBytes\":20000,\"environment\":\"test\",\"enabled\":true,\"updaterVersion\":1,"
            + "\"at\":\"2026-12-16T10:00:00Z\"}";

    @Test
    void noReportYet_isShownAsNoReport_notInvented_andOnlyAdminsMaySeeIt() throws Exception {
        StoreSetup shop = setupStore("Upd Shop", "upd");
        mvc.perform(get(STATUS).header("Authorization", bearer(shop.adminToken())))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.updater").isEmpty())
                .andExpect(jsonPath("$.running").isEmpty())          // run from sources: no release.json
                .andExpect(jsonPath("$.requests.postponedUntil").isEmpty());
        mvc.perform(get(STATUS).header("Authorization", bearer(sysadminToken()))).andExpect(status().isOk());
        mvc.perform(get(STATUS).header("Authorization", bearer(shop.cashierToken()))).andExpect(status().isForbidden());
        mvc.perform(get(STATUS)).andExpect(status().isUnauthorized());
        mvc.perform(post(STATUS + "/check").header("Authorization", bearer(shop.cashierToken()))).andExpect(status().isForbidden());
        mvc.perform(post(STATUS + "/postpone").header("Authorization", bearer(shop.cashierToken()))
                .contentType(MediaType.APPLICATION_JSON).content("{\"hours\":2}")).andExpect(status().isForbidden());
    }

    @Test
    void report_needsLoopbackAndTheToken_andIsStrictlyValidated() throws Exception {
        String tok = gate.tokenForTests();
        mvc.perform(report(DOWNLOADING, tok, "192.168.1.20")).andExpect(status().isNotFound());
        mvc.perform(report(DOWNLOADING, null, "127.0.0.1")).andExpect(status().isForbidden());
        mvc.perform(report(DOWNLOADING, "0".repeat(64), "127.0.0.1")).andExpect(status().isForbidden());
        // unknown state / unknown field / bad version folder / more bytes than the total / control characters
        mvc.perform(report("{\"state\":\"DONE_FAKE\"}", tok, "127.0.0.1")).andExpect(status().isBadRequest());
        mvc.perform(report("{\"state\":\"IDLE\",\"feedUrl\":\"http://x\"}", tok, "127.0.0.1")).andExpect(status().isBadRequest());
        mvc.perform(report("{\"state\":\"IDLE\",\"toVersionDir\":\"../../x\"}", tok, "127.0.0.1")).andExpect(status().isBadRequest());
        mvc.perform(report("{\"state\":\"DOWNLOADING\",\"downloadedBytes\":9,\"totalBytes\":5}", tok, "127.0.0.1")).andExpect(status().isBadRequest());
        mvc.perform(report("{\"state\":\"IDLE\",\"detail\":\"a\\nb\"}", tok, "127.0.0.1")).andExpect(status().isBadRequest());
        mvc.perform(report("{\"state\":\"IDLE\",\"detail\":\"" + "x".repeat(301) + "\"}", tok, "127.0.0.1")).andExpect(status().isBadRequest());
        assertThat(controller.status().get("updater")).as("nothing rejected was stored").isNull();
    }

    @Test
    void realReport_isShownAsReported_withItsAge_andTheCheckNowRequestReachesTheUpdater() throws Exception {
        StoreSetup shop = setupStore("Upd Shop 2", "upd2");
        String tok = gate.tokenForTests();
        mvc.perform(report(DOWNLOADING, tok, "127.0.0.1")).andExpect(status().isOk())
                .andExpect(jsonPath("$.checkRequestedAt").isEmpty()).andExpect(jsonPath("$.postponedUntil").isEmpty());
        mvc.perform(get(STATUS).header("Authorization", bearer(shop.adminToken())))
                .andExpect(jsonPath("$.updater.state").value("DOWNLOADING"))
                .andExpect(jsonPath("$.updater.downloadedBytes").value(5000))
                .andExpect(jsonPath("$.updater.totalBytes").value(20000))
                .andExpect(jsonPath("$.updater.toVersionDir").value("1.0.1-abcdef1"))
                .andExpect(jsonPath("$.updater.live").value(true));
        Instant before = Instant.now().minusSeconds(1);
        mvc.perform(post(STATUS + "/check").header("Authorization", bearer(shop.adminToken())))
                .andExpect(status().isAccepted()).andExpect(jsonPath("$.checkRequestedBy").value("upd2.admin"));
        MvcResult r = mvc.perform(report("{\"state\":\"IDLE\"}", tok, "127.0.0.1")).andExpect(status().isOk()).andReturn();
        Instant asked = Instant.parse(jsonString(r, "checkRequestedAt"));
        assertThat(asked).isAfter(before);
        assertThat(r.getResponse().getContentAsString()).doesNotContain("upd2.admin");   // the updater needs no user names
    }

    @Test
    void postpone_isLimitedTo72Hours_checkNowEndsIt_andResumeToo() throws Exception {
        StoreSetup shop = setupStore("Upd Shop 3", "upd3");
        String admin = bearer(shop.adminToken());
        for (String bad : new String[] {"{}", "{\"hours\":0}", "{\"hours\":73}", "{\"hours\":2.5}", "{\"hours\":\"5\"}"}) {
            mvc.perform(post(STATUS + "/postpone").header("Authorization", admin).contentType(MediaType.APPLICATION_JSON).content(bad))
                    .andExpect(status().isBadRequest()).andExpect(jsonPath("$.code").value("INVALID_POSTPONE"));
        }
        mvc.perform(post(STATUS + "/postpone").header("Authorization", admin).contentType(MediaType.APPLICATION_JSON).content("{\"hours\":24}"))
                .andExpect(status().isOk()).andExpect(jsonPath("$.postponedBy").value("upd3.admin"));
        MvcResult r = mvc.perform(report("{\"state\":\"IDLE\"}", gate.tokenForTests(), "127.0.0.1")).andReturn();
        Instant until = Instant.parse(jsonString(r, "postponedUntil"));
        assertThat(until).isBetween(Instant.now().plusSeconds(23 * 3600), Instant.now().plusSeconds(24 * 3600 + 5));
        mvc.perform(post(STATUS + "/resume").header("Authorization", admin)).andExpect(jsonPath("$.postponedUntil").isEmpty());
        mvc.perform(post(STATUS + "/postpone").header("Authorization", admin).contentType(MediaType.APPLICATION_JSON).content("{\"hours\":1}"))
                .andExpect(status().isOk());
        mvc.perform(post(STATUS + "/check").header("Authorization", admin)).andExpect(jsonPath("$.postponedUntil").isEmpty());
    }

    @Test
    void statusTraffic_isNotStoreActivity_andWorksWhileTheGateIsClosed() throws Exception {
        StoreSetup shop = setupStore("Upd Shop 4", "upd4");
        activity.resetForTests();
        String tok = gate.tokenForTests();
        mvc.perform(post(STATUS + "/check").header("Authorization", bearer(shop.adminToken()))).andExpect(status().isAccepted());
        mvc.perform(report("{\"state\":\"IDLE\"}", tok, "127.0.0.1")).andExpect(status().isOk());
        assertThat(activity.lastFinished()).as("does not restart the quiet period").isNull();
        mvc.perform(post("/api/system/update-gate").with(r -> { r.setRemoteAddr("127.0.0.1"); return r; })
                        .header("X-ClixSell-Update-Token", tok).contentType(MediaType.APPLICATION_JSON)
                        .content("{\"action\":\"close\",\"leaseSeconds\":120}"))
                .andExpect(status().isOk());
        mvc.perform(report("{\"state\":\"INSTALLING\",\"detail\":\"STOPPING\"}", tok, "127.0.0.1")).andExpect(status().isOk());
        mvc.perform(post(STATUS + "/postpone").header("Authorization", bearer(shop.adminToken()))
                .contentType(MediaType.APPLICATION_JSON).content("{\"hours\":1}")).andExpect(status().isOk());
        mvc.perform(post("/api/system/update-gate").with(r -> { r.setRemoteAddr("127.0.0.1"); return r; })
                .header("X-ClixSell-Update-Token", tok).contentType(MediaType.APPLICATION_JSON).content("{\"action\":\"open\"}"))
                .andExpect(status().isOk());
    }

    @Test
    void runningRelease_andInstallationRecord_areReadFromTheRealFiles_withoutPathsOrSecrets() throws Exception {
        Path dir = Files.createTempDirectory("upd-status");
        Path rj = dir.resolve("release.json");
        Files.writeString(rj, "{\"product\":\"ClixSell POS\",\"version\":\"1.0.1\",\"build\":2,\"channel\":\"release-candidate\","
                + "\"sourceCommit\":\"abcdef1234567890abcdef1234567890abcdef12\",\"schemaLatest\":\"V10\"}");
        Path is = dir.resolve("install-state.json");
        Files.writeString(is, "{\"mode\":\"server\",\"version\":\"1.0.1\",\"build\":2,\"schema\":10,\"versionDir\":\"1.0.1-abcdef1\","
                + "\"previousVersionDir\":\"1.0.0-03d38cc\",\"updatedAt\":\"2026-12-16T10:05:00Z\",\"updatedBy\":\"clixsell-updater\","
                + "\"bindAddress\":\"0.0.0.0\",\"serverHold\":{\"reason\":\"x\",\"backup\":\"C:\\\\ProgramData\\\\ClixSell\\\\backups\\\\b\"}}");
        UpdateStatusController c = new UpdateStatusController(gate, rj.toString(), is.toString());
        Map<String, Object> s = c.status();
        @SuppressWarnings("unchecked") Map<String, Object> running = (Map<String, Object>) s.get("running");
        assertThat(running).containsEntry("version", "1.0.1").containsEntry("build", 2).containsEntry("schema", "V10")
                .containsEntry("versionDir", "1.0.1-abcdef1");
        @SuppressWarnings("unchecked") Map<String, Object> inst = (Map<String, Object>) s.get("installation");
        assertThat(inst).containsEntry("previousVersionDir", "1.0.0-03d38cc").containsEntry("updatedBy", "clixsell-updater")
                .containsEntry("serverHold", true).doesNotContainKey("bindAddress");
        assertThat(String.valueOf(s)).doesNotContain("ProgramData").doesNotContain("backups");
        Files.writeString(is, "not json");
        assertThat(new UpdateStatusController(gate, rj.toString(), is.toString()).status().get("installation")).isNull();
    }

    @Test
    void validate_keepsOnlyKnownTypedFields() {
        Map<String, Object> in = new LinkedHashMap<>();
        in.put("state", "INSTALLED");
        in.put("toBuild", 2);
        in.put("enabled", "yes");
        assertThat(UpdateStatusController.validate(in)).isNull();
        in.put("enabled", true);
        assertThat(UpdateStatusController.validate(in)).containsEntry("toBuild", 2L).containsEntry("enabled", true);
        in.put("environment", "staging");
        assertThat(UpdateStatusController.validate(in)).isNull();
    }
}
