package com.clixsell.pos.productrequest;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.Test;
import org.springframework.http.MediaType;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.multipart;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * The DEFAULT configuration: product requests are off. Permissions are still checked first (a System Admin or
 * a stranger never learns more), then every write is refused with 503 and nothing is stored. The V11 tables
 * exist anyway: the switch does not prevent the Flyway migration.
 */
class ProductRequestDisabledApiTest extends ApiTestBase {

    @Test
    void offByDefaultPermissionsFirstThenRefusedAndNothingStored() throws Exception {
        StoreSetup s = setupStore("Off Market", "off");
        String sys = sysadminToken();

        mvc.perform(get("/api/product-requests/status").header("Authorization", bearer(s.cashierToken())))
                .andExpect(status().isOk()).andExpect(jsonPath("$.enabled").value(false));
        mvc.perform(get("/api/product-requests/pending-count").header("Authorization", bearer(s.adminToken())))
                .andExpect(status().isOk()).andExpect(jsonPath("$.enabled").value(false)).andExpect(jsonPath("$.pending").value(0));

        // authorization before the switch
        mvc.perform(multipart("/api/product-requests").param("clientRequestId", "off-req-001").param("name", "X").param("source", "MANUAL")
                .header("Authorization", bearer(sys))).andExpect(status().isForbidden());
        mvc.perform(multipart("/api/product-requests").param("clientRequestId", "off-req-001").param("name", "X").param("source", "MANUAL"))
                .andExpect(status().isUnauthorized());
        // then the switch
        mvc.perform(multipart("/api/product-requests").param("clientRequestId", "off-req-001").param("name", "X").param("source", "MANUAL")
                        .header("Authorization", bearer(s.cashierToken())))
                .andExpect(status().isServiceUnavailable()).andExpect(jsonPath("$.code").value("PRODUCT_REQUESTS_DISABLED"));
        mvc.perform(post("/api/product-requests/1/approve").header("Authorization", bearer(sys)).contentType(MediaType.APPLICATION_JSON)
                .content("{\"version\":0}")).andExpect(status().isForbidden());
        mvc.perform(post("/api/product-requests/1/reject").header("Authorization", bearer(s.adminToken())).contentType(MediaType.APPLICATION_JSON)
                .content("{\"version\":0,\"reason\":\"none\"}")).andExpect(status().isNotFound());

        // the migration ran regardless of the switch
        assertThat(db.queryForObject("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN ('product_requests', 'product_request_events')",
                Integer.class)).isEqualTo(2);
        assertThat(db.queryForObject("SELECT COUNT(*) FROM product_requests", Integer.class)).isZero();
        assertThat(db.queryForObject("SELECT MAX(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1", Integer.class)).isEqualTo(11);
    }
}
