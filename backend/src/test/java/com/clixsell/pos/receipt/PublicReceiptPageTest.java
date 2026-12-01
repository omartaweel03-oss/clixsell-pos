package com.clixsell.pos.receipt;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * M5.2 / approval A6: the public read-only receipt page. Unguessable links, one receipt per link, no cross-store
 * access, the same 404 for anything wrong, rate limiting, minimal personal data, escaped content, strict headers.
 */
class PublicReceiptPageTest extends ApiTestBase {

    @Autowired
    PublicRateLimiter limiter;
    @Autowired
    ReceiptLinks links;

    private StoreSetup shini;
    private StoreSetup neshan;
    private long saleA;
    private long saleB;
    private long saleOther;

    @BeforeEach
    void sales() throws Exception {
        limiter.reset();
        shini = setupStore("Shini Receipt", "shr");
        neshan = setupStore("Neshan Receipt", "ner");
        long water = createProduct(shini.adminToken(), "Water <b>1.5L</b> & 'Co'", "4006381333931", 2.5, 100);
        long juice = createProduct(neshan.adminToken(), "Juice", "5000112637922", 4.0, 100);
        saleA = sale(shini.cashierToken(), water, 2);
        saleB = sale(shini.cashierToken(), water, 1);
        saleOther = sale(neshan.cashierToken(), juice, 3);
    }

    private ResultActions as(String token, MockHttpServletRequestBuilder r, String body) throws Exception {
        if (body != null) r = r.contentType(MediaType.APPLICATION_JSON).content(body);
        return mvc.perform(token == null ? r : r.header("Authorization", bearer(token)));
    }

    private long sale(String token, long product, int qty) throws Exception {
        return jsonLong(as(token, post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":" + qty
                + "}],\"paymentMethod\":\"CARD\"}").andExpect(status().isCreated()).andReturn(), "saleId");
    }

    private String link(String token, long saleId) throws Exception {
        String body = as(token, get("/api/sales/" + saleId + "/receipt-link"), null).andExpect(status().isOk())
                .andReturn().getResponse().getContentAsString();
        return body.replaceAll(".*\"path\":\"([^\"]+)\".*", "$1");
    }

    private MvcResult open(String path) throws Exception {
        return mvc.perform(get(path).with(r -> { r.setRemoteAddr("192.0.2.10"); return r; })).andReturn();
    }

    @Test
    void theLinkShowsOnlyThatReceipt_withoutLogin_minimalData_escaped() throws Exception {
        String path = link(shini.cashierToken(), saleA);
        assertThat(path).matches("/r/[0-9]+\\.[A-Za-z0-9_-]{22}");
        MvcResult r = open(path);
        assertThat(r.getResponse().getStatus()).isEqualTo(200);
        String html = r.getResponse().getContentAsString();
        String invoice = db.queryForObject("SELECT invoice_number FROM sales WHERE sale_id = ?", String.class, saleA);
        assertThat(html).contains("Shini Receipt").contains(invoice).contains("5.00")
                .contains("Water &lt;b&gt;1.5L&lt;/b&gt; &amp; &#39;Co&#39;").doesNotContain("<b>1.5L</b>");
        // no cashier, no user names, no receipt QR code, no other sale
        String cashierName = db.queryForObject("SELECT full_name FROM users WHERE username = ?", String.class, shini.cashierUsername());
        String qr = db.queryForObject("SELECT qr_code_value FROM receipts WHERE sale_id = ?", String.class, saleA);
        String other = db.queryForObject("SELECT invoice_number FROM sales WHERE sale_id = ?", String.class, saleB);
        assertThat(html).doesNotContain(cashierName).doesNotContain(shini.cashierUsername()).doesNotContain(qr)
                .doesNotContain(">" + other + "<");
    }

    @Test
    void wrongForgedOrForeignLinks_allTheSame404() throws Exception {
        String a = link(shini.cashierToken(), saleA);
        String mac = a.substring(a.indexOf('.') + 1);
        String notFound = open("/r/999999." + mac).getResponse().getContentAsString();
        for (String bad : new String[]{"/r/" + saleB + "." + mac, "/r/" + saleOther + "." + mac, "/r/999999." + mac,
                a.substring(0, a.length() - 1) + (a.endsWith("A") ? "B" : "A"), "/r/" + saleA, "/r/abc", "/r/" + saleA + ".x",
                "/r/0." + mac, "/r/-1." + mac, "/r/" + saleA + "." + mac + "x"}) {
            MvcResult r = open(bad);
            assertThat(r.getResponse().getStatus()).as(bad).isEqualTo(404);
            assertThat(r.getResponse().getContentAsString()).as(bad).isEqualTo(notFound);
        }
        // a cashier cannot get a link for another store's sale
        as(shini.cashierToken(), get("/api/sales/" + saleOther + "/receipt-link"), null).andExpect(status().isNotFound());
        as(sysadminToken(), get("/api/sales/" + saleA + "/receipt-link"), null).andExpect(status().isForbidden());
        as(null, get("/api/sales/" + saleA + "/receipt-link"), null).andExpect(status().isUnauthorized());
        // each sale has its own, unrelated link
        assertThat(link(shini.cashierToken(), saleB).substring(link(shini.cashierToken(), saleB).indexOf('.')))
                .isNotEqualTo(a.substring(a.indexOf('.')));
    }

    @Test
    void enumerationIsRateLimitedPerClient() throws Exception {
        String a = link(shini.cashierToken(), saleA);
        int ok = 0, limited = 0;
        for (int i = 0; i < 40; i++) {
            int s = mvc.perform(get("/r/" + (100000 + i) + ".AAAAAAAAAAAAAAAAAAAAAA").with(r -> { r.setRemoteAddr("198.51.100.7"); return r; }))
                    .andReturn().getResponse().getStatus();
            if (s == 404) ok++;
            if (s == 429) limited++;
        }
        assertThat(ok).isEqualTo(30);
        assertThat(limited).isEqualTo(10);
        // the limited client cannot open even a valid link meanwhile; another client can
        assertThat(mvc.perform(get(a).with(r -> { r.setRemoteAddr("198.51.100.7"); return r; })).andReturn().getResponse().getStatus())
                .isEqualTo(429);
        assertThat(open(a).getResponse().getStatus()).isEqualTo(200);
    }

    @Test
    void strictHeaders_noCache_noIndex_noFrames_printScriptOnlyByHash() throws Exception {
        String a = link(shini.cashierToken(), saleA);
        mvc.perform(get(a + "?print=1")).andExpect(status().isOk())
                .andExpect(header().string("Cache-Control", "no-store"))
                .andExpect(header().string("X-Robots-Tag", "noindex, nofollow"))
                .andExpect(header().string("Referrer-Policy", "no-referrer"))
                .andExpect(header().string("X-Frame-Options", "DENY"))
                .andExpect(header().string("Content-Security-Policy",
                        org.hamcrest.Matchers.containsString("script-src 'sha256-" + PublicReceiptController.PRINT_HASH + "'")))
                .andExpect(header().string("Content-Security-Policy", org.hamcrest.Matchers.containsString("default-src 'none'")));
        assertThat(mvc.perform(get(a)).andReturn().getResponse().getContentAsString()).doesNotContain("<script");
        assertThat(mvc.perform(get(a + "?print=1")).andReturn().getResponse().getContentAsString())
                .contains("<script>" + PublicReceiptController.PRINT_SCRIPT + "</script>");
    }

    @Test
    void returnedItemsShown_andTheLinkStaysValidAfterAReturn() throws Exception {
        String a = link(shini.cashierToken(), saleA);
        long item = db.queryForObject("SELECT sale_item_id FROM sale_items WHERE sale_id = ?", Long.class, saleA);
        as(shini.adminToken(), post("/api/returns"), "{\"saleId\":" + saleA + ",\"saleItemId\":" + item + ",\"quantity\":1,\"reason\":\"Leaking\"}")
                .andExpect(status().isCreated());
        assertThat(open(a).getResponse().getContentAsString()).contains("Returned / مُرجع: 1");
    }

    @Test
    void theKeyLivesInItsOwnOwnerOnlyFile_notInTheDatabase() throws Exception {
        link(shini.cashierToken(), saleA);
        java.nio.file.Path key = java.nio.file.Path.of("test-receipt", "receipt-link.key");
        assertThat(key).exists();
        if (java.nio.file.Files.getFileAttributeView(key, java.nio.file.attribute.PosixFileAttributeView.class) != null) {
            // POSIX (Linux, macOS): owner-only, as ReceiptLinks creates it
            assertThat(java.nio.file.attribute.PosixFilePermissions.toString(java.nio.file.Files.getPosixFilePermissions(key)))
                    .isEqualTo("rw-------");
        } else {
            // Windows (NTFS): the file takes the ACL of its folder (restricted by the installer); ACLs must exist
            assertThat(java.nio.file.Files.getFileAttributeView(key, java.nio.file.attribute.AclFileAttributeView.class)).isNotNull();
        }
        String secret = java.nio.file.Files.readString(key).trim();
        assertThat(db.queryForObject("SELECT COUNT(*) FROM sqlite_master WHERE sql LIKE '%link%key%'", Long.class)).isZero();
        assertThat(secret).hasSizeGreaterThanOrEqualTo(43);
    }
}
