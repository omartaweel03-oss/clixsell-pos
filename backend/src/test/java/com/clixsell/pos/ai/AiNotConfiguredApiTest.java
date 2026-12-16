package com.clixsell.pos.ai;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.Test;
import org.springframework.mock.web.MockMultipartFile;
import org.springframework.test.context.TestPropertySource;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.multipart;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * No AI key on the server (the default): the application starts, the AI endpoints say so clearly, and
 * login, barcode lookup and the rest work exactly as before. No network is used.
 */
@TestPropertySource(properties = {"clixsell.ai.gemini.api-key=", "clixsell.ai.gemini.api-key-file="})
class AiNotConfiguredApiTest extends ApiTestBase {

    @Test
    void missingKeyIsReportedAndEverythingElseKeepsWorking() throws Exception {
        StoreSetup s = setupStore("Shini Market", "shini"); // login works
        long id = createProduct(s.adminToken(), "Jericho Milk 1L", "4006381333931", 5.5, 12);

        mvc.perform(get("/api/ai/status").header("Authorization", bearer(s.cashierToken())))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.available").value(false))
                .andExpect(jsonPath("$.state").value("NOT_CONFIGURED"))
                .andExpect(jsonPath("$.model").doesNotExist());
        mvc.perform(multipart("/api/ai/identify")
                        .file(new MockMultipartFile("image", "p.jpg", "image/jpeg", new byte[]{1, 2, 3}))
                        .header("Authorization", bearer(s.cashierToken())))
                .andExpect(status().isServiceUnavailable())
                .andExpect(jsonPath("$.code").value("AI_NOT_CONFIGURED"));

        // barcode lookup (the phone's main path) is unaffected
        mvc.perform(get("/api/products/by-barcode").param("code", "4006381333931").header("Authorization", bearer(s.cashierToken())))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.product.productId").value(id));
    }

    @Test
    void turnedOffIsReportedAsDisabled() throws Exception {
        // the settings object itself: enabled=false wins even with a key
        AiSettings off = new AiSettings(false, "placeholder", "", "m", "f",
                "https://example.invalid/v1beta", 15, 2_000_000, 6, 30, 300);
        AiIdentifyService svc = new AiIdentifyService(off, new GeminiProvider(off, null), null);
        org.assertj.core.api.Assertions.assertThat(svc.status().state()).isEqualTo("DISABLED");
        org.assertj.core.api.Assertions.assertThat(svc.status().available()).isFalse();
    }
}
