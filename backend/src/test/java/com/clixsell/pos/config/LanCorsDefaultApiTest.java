package com.clixsell.pos.config;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.Test;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.options;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/** Default (nothing configured): only this computer. */
class LanCorsDefaultApiTest extends ApiTestBase {
    @Test
    void noLanOriginByDefault() throws Exception {
        mvc.perform(options("/api/auth/login").header("Origin", "http://192.168.1.20:8090")
                .header("Access-Control-Request-Method", "POST")).andExpect(status().isForbidden());
    }
}
