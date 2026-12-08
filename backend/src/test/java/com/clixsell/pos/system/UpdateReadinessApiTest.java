package com.clixsell.pos.system;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.MvcResult;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Automatic updates: the local update-readiness answer. Fail closed: open cash shifts, a write in progress or recent
 * store activity make the store NOT safe to update; the answer is given only to the local machine.
 */
class UpdateReadinessApiTest extends ApiTestBase {

    private static final String URL = "/api/system/update-readiness";

    @Autowired
    WriteActivityTracker activity;

    @BeforeEach
    void quiet() {
        activity.resetForTests();
    }

    private MvcResult readiness() throws Exception {
        return mvc.perform(get(URL).with(r -> { r.setRemoteAddr("127.0.0.1"); return r; }))
                .andExpect(status().isOk()).andReturn();
    }

    /** The boolean "safeToUpdate" of an answer. */
    private static boolean safe(MvcResult r) throws Exception {
        String body = r.getResponse().getContentAsString();
        if (body.contains("\"safeToUpdate\":true")) return true;
        if (body.contains("\"safeToUpdate\":false")) return false;
        throw new AssertionError("no safeToUpdate in " + body);
    }

    @Test
    void quietStore_noShifts_isSafe_withVersionAndSchema_andNoLoginNeeded() throws Exception {
        mvc.perform(get(URL).with(r -> { r.setRemoteAddr("127.0.0.1"); return r; }))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.safeToUpdate").value(true))
                .andExpect(jsonPath("$.reasons").isEmpty())
                .andExpect(jsonPath("$.openShifts").value(0))
                .andExpect(jsonPath("$.writesInProgress").value(0))
                .andExpect(jsonPath("$.schemaVersion").value(10))
                .andExpect(jsonPath("$.serverVersion").isString());
        // IPv6 loopback too
        mvc.perform(get(URL).with(r -> { r.setRemoteAddr("::1"); return r; })).andExpect(status().isOk());
    }

    @Test
    void otherComputers_getNothing() throws Exception {
        for (String address : new String[] {"192.168.1.20", "10.0.0.5", "8.8.8.8", "", "not-an-address"}) {
            mvc.perform(get(URL).with(r -> { r.setRemoteAddr(address); return r; })).andExpect(status().isNotFound());
        }
    }

    @Test
    void openCashShift_blocksUpdates_untilClosed() throws Exception {
        StoreSetup shop = setupStore("Update Shop", "upd");
        openCashShifts(shop);
        activity.resetForTests(); // only the shift should block here
        MvcResult r = readiness();
        assertThat(safe(r)).isEqualTo(false);
        assertThat(r.getResponse().getContentAsString()).contains("OPEN_SHIFTS");
        assertThat(jsonLong(r, "openShifts")).isGreaterThanOrEqualTo(1);

        // once every shift is closed (as a cashier closes it at the end of the day) the shift no longer blocks
        for (Long shift : db.queryForList("SELECT shift_id FROM cash_shifts WHERE status = 'OPEN'", Long.class)) {
            int closed = 0;
            for (String token : new String[] {shop.cashierToken(), shop.adminToken()}) {
                int code = mvc.perform(post("/api/shifts/" + shift + "/close").header("Authorization", bearer(token))
                        .contentType(MediaType.APPLICATION_JSON).content("{\"countedCash\":1000}"))
                        .andReturn().getResponse().getStatus();
                if (code == 200) closed++;
            }
            assertThat(closed).as("shift " + shift + " closed by its cashier").isEqualTo(1);
        }
        activity.resetForTests(); // the closes themselves were writes; only the shift state is under test here
        MvcResult after = readiness();
        assertThat(after.getResponse().getContentAsString()).doesNotContain("OPEN_SHIFTS");
        assertThat(safe(after)).isEqualTo(true);
    }

    @Test
    void recentWrite_blocksUpdates_duringTheQuietPeriod_butReadsDoNot() throws Exception {
        StoreSetup shop = setupStore("Busy Shop", "busy");
        activity.resetForTests();
        // reads do not count as activity
        mvc.perform(get("/api/products").header("Authorization", bearer(shop.adminToken()))).andExpect(status().isOk());
        assertThat(safe(readiness())).isEqualTo(true);
        // a write (here: creating a product) does
        mvc.perform(post("/api/products").header("Authorization", bearer(shop.adminToken()))
                        .contentType(MediaType.APPLICATION_JSON)
                        .content(productJson("Rice 1kg", "6291041500213", 7.5, 10, 2, "Supplier A")))
                .andExpect(status().isCreated());
        MvcResult r = readiness();
        assertThat(safe(r)).isEqualTo(false);
        assertThat(r.getResponse().getContentAsString()).contains("RECENT_ACTIVITY");
        assertThat(jsonLong(r, "writesInProgress")).isZero();
    }

    @Test
    void loginAndLogout_areNotStoreActivity() throws Exception {
        activity.resetForTests();
        login("sysadmin", SYSADMIN_PASSWORD);
        assertThat(safe(readiness())).isEqualTo(true);
    }

    @Test
    void writeClassification() {
        org.springframework.mock.web.MockHttpServletRequest r = new org.springframework.mock.web.MockHttpServletRequest();
        for (String[] c : new String[][] {
                {"POST", "/api/sales", "true"}, {"PUT", "/api/products/1", "true"}, {"PATCH", "/api/x", "true"},
                {"DELETE", "/api/sales/suspended/3", "true"}, {"GET", "/api/sales", "false"},
                {"POST", "/api/auth/login", "false"}, {"POST", "/api/auth/logout", "false"}, {"POST", "/api/system/update-gate", "false"}, {"POST", "/r/abc", "false"}}) {
            r.setMethod(c[0]);
            r.setRequestURI(c[1]);
            assertThat(WriteActivityTracker.isWrite(r)).as(c[0] + " " + c[1]).isEqualTo(Boolean.parseBoolean(c[2]));
        }
        assertThat(UpdateReadinessController.isLoopback("127.0.0.1")).isTrue();
        assertThat(UpdateReadinessController.isLoopback("127.5.5.5")).isTrue();
        assertThat(UpdateReadinessController.isLoopback("::1")).isTrue();
        assertThat(UpdateReadinessController.isLoopback("192.168.0.2")).isFalse();
        assertThat(UpdateReadinessController.isLoopback(null)).isFalse();
    }
}
