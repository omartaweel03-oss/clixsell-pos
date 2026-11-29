package com.clixsell.pos.config;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.Test;
import org.springframework.test.context.TestPropertySource;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.options;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/** Through the real security chain (preflight and actual request). */
@TestPropertySource(properties = "clixsell.cors.allowed-origins=http://192.168.1.20:8090")
class LanCorsConfiguredApiTest extends ApiTestBase {

    private org.springframework.test.web.servlet.ResultActions preflight(String origin) throws Exception {
        return mvc.perform(options("/api/auth/login").header("Origin", origin)
                .header("Access-Control-Request-Method", "POST").header("Access-Control-Request-Headers", "content-type"));
    }

    @Test
    void listedLanDeviceAllowed_othersRefused_localhostStillAllowed() throws Exception {
        preflight("http://192.168.1.20:8090").andExpect(status().isOk())
                .andExpect(header().string("Access-Control-Allow-Origin", "http://192.168.1.20:8090"));
        preflight("http://localhost:5173").andExpect(status().isOk())
                .andExpect(header().string("Access-Control-Allow-Origin", "http://localhost:5173"));
        for (String other : new String[]{"http://192.168.1.21:8090", "http://192.168.1.20:8091", "https://192.168.1.20:8090",
                "http://evil.example", "null"}) {
            preflight(other).andExpect(status().isForbidden()).andExpect(header().doesNotExist("Access-Control-Allow-Origin"));
        }
        // an actual cross-origin request from an unlisted origin is refused too
        mvc.perform(post("/api/auth/login").header("Origin", "http://192.168.1.99:8090").contentType("application/json")
                .content("{\"username\":\"sysadmin\",\"password\":\"" + SYSADMIN_PASSWORD + "\"}")).andExpect(status().isForbidden());
        mvc.perform(post("/api/auth/login").header("Origin", "http://192.168.1.20:8090").contentType("application/json")
                .content("{\"username\":\"sysadmin\",\"password\":\"" + SYSADMIN_PASSWORD + "\"}")).andExpect(status().isOk())
                .andExpect(header().string("Access-Control-Allow-Origin", "http://192.168.1.20:8090"));
    }
}
