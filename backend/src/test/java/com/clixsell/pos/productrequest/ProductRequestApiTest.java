package com.clixsell.pos.productrequest;

import com.clixsell.pos.ApiTestBase;
import com.clixsell.pos.fx.FxService;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.mock.web.MockMultipartFile;
import org.springframework.test.context.TestPropertySource;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.request.MockMultipartHttpServletRequestBuilder;

import javax.imageio.ImageIO;
import java.awt.Color;
import java.awt.Graphics2D;
import java.awt.image.BufferedImage;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.multipart;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * V11 product requests end to end through the real application, on the disposable test database
 * (backend/target/test-work/test-clixsell.db). Synthetic stores, users, products and generated images only.
 */
@TestPropertySource(properties = "clixsell.product-requests.enabled=true")
class ProductRequestApiTest extends ApiTestBase {

    private static final JsonMapper JSON = JsonMapper.builder().build();

    @Autowired
    ProductRequestService service;
    @Autowired
    FxService fx;

    StoreSetup shini;
    StoreSetup neshan;
    String cashier2Token;

    @BeforeEach
    void setUp() throws Exception {
        service.faultHook = null;
        shini = setupStore("Shini Market", "shini");
        neshan = setupStore("Neshan Market", "neshan");
        createCashier(shini.adminToken(), "shini.cashier2", CASHIER_PASSWORD);
        cashier2Token = login("shini.cashier2", CASHIER_PASSWORD);
    }

    @AfterEach
    void tearDown() {
        service.faultHook = null;
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────

    static byte[] jpeg(int w, int h) throws Exception {
        BufferedImage img = new BufferedImage(w, h, BufferedImage.TYPE_INT_RGB);
        Graphics2D g = img.createGraphics();
        g.setColor(Color.ORANGE);
        g.fillRect(0, 0, w, h);
        g.setColor(Color.BLUE);
        g.fillRect(0, 0, w / 4, h / 4);    // a marker in the top-left corner, to check the orientation
        g.dispose();
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        ImageIO.write(img, "jpg", out);
        return out.toByteArray();
    }

    /** A JPEG with an EXIF APP1 block: orientation 6 ("rotate 90° clockwise to view") and a fake GPS-like text. */
    static byte[] jpegWithExifOrientation6(int w, int h) throws Exception {
        byte[] plain = jpeg(w, h);
        ByteArrayOutputStream tiff = new ByteArrayOutputStream();
        tiff.write(new byte[]{'I', 'I', 42, 0, 8, 0, 0, 0});          // little-endian TIFF, IFD at 8
        tiff.write(new byte[]{1, 0});                                  // one entry
        tiff.write(new byte[]{0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0}); // 0x0112 SHORT 1 = 6
        tiff.write(new byte[]{0, 0, 0, 0});                            // no next IFD
        tiff.write("SECRET-METADATA-31.9N".getBytes());                // must never reach the stored photo
        byte[] t = tiff.toByteArray();
        int len = 2 + 6 + t.length;
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(plain, 0, 2);                                        // SOI
        out.write(new byte[]{(byte) 0xFF, (byte) 0xE1, (byte) (len >> 8), (byte) len});
        out.write(new byte[]{'E', 'x', 'i', 'f', 0, 0});
        out.write(t);
        out.write(plain, 2, plain.length - 2);
        return out.toByteArray();
    }

    static byte[] noisePng(int w, int h) throws Exception {
        BufferedImage img = new BufferedImage(w, h, BufferedImage.TYPE_INT_RGB);
        Random r = new Random(7);
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) img.setRGB(x, y, r.nextInt());
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        ImageIO.write(img, "png", out);
        return out.toByteArray();
    }

    MockMultipartHttpServletRequestBuilder submitReq(String token, String clientId, String name, String barcode, String source) {
        MockMultipartHttpServletRequestBuilder b = multipart("/api/product-requests");
        b.header("Authorization", bearer(token));
        b.param("clientRequestId", clientId).param("name", name).param("source", source);
        if (barcode != null) b.param("barcode", barcode);
        return b;
    }

    JsonNode body(MvcResult r) throws Exception {
        return JSON.readTree(r.getResponse().getContentAsString());
    }

    long submit(String token, String clientId, String name, String barcode) throws Exception {
        MvcResult r = mvc.perform(submitReq(token, clientId, name, barcode, barcode == null ? "MANUAL" : "BARCODE_SCAN"))
                .andExpect(status().isCreated()).andReturn();
        JsonNode n = body(r);
        assertThat(n.get("replayed").asBoolean()).isFalse();
        assertThat(n.get("request").get("status").asText()).isEqualTo("PENDING");
        return n.get("request").get("requestId").asLong();
    }

    MvcResult postJson(String token, String path, String json) throws Exception {
        return mvc.perform(post(path).header("Authorization", bearer(token)).contentType(MediaType.APPLICATION_JSON).content(json))
                .andReturn();
    }

    static String approveJson(long version, String name, String barcode, boolean generate, int qty) {
        return """
                {"version":%d,"name":"%s",%s"generateBarcode":%s,"category":"snacks","sellingPrice":4.5,"costPrice":3.0,
                 "openingQuantity":%d,"minStock":1,"supplierName":"Main Supplier","useRequestPhoto":false}
                """.formatted(version, name, barcode == null ? "" : "\"barcode\":\"" + barcode + "\",", generate, qty);
    }

    long count(String sql, Object... args) {
        return db.queryForObject(sql, Long.class, args);
    }

    String code(MvcResult r) throws Exception {
        JsonNode n = body(r);
        return n.has("code") ? n.get("code").asText() : n.toString();
    }

    // ── photo privacy expiry ─────────────────────────────────────────────────────────────

    long submitPhoto(String token, String clientId, String name) throws Exception {
        MvcResult r = mvc.perform(submitReq(token, clientId, name, null, "PHOTO_AI")
                .file(new MockMultipartFile("image", "p.jpg", "image/jpeg", jpegWithExifOrientation6(320, 160))))
                .andExpect(status().isCreated()).andReturn();
        return body(r).get("request").get("requestId").asLong();
    }

    @Test
    void decisionRemovesThePhotoInTheSameTransactionAndCanceledPhotosAreRemovedAtTheNextDecision() throws Exception {
        long rejected = submitPhoto(shini.cashierToken(), "purge-rej-1", "Snack to reject");
        long canceled = submitPhoto(cashier2Token, "purge-can-1", "Snack to cancel");
        long approved = submitPhoto(shini.cashierToken(), "purge-app-1", "Snack to approve");

        // cancel by the requester: the photo is no longer served, but only a Store Admin may record its removal
        assertThat(postJson(cashier2Token, "/api/product-requests/" + canceled + "/cancel", "{\"version\":0}").getResponse().getStatus()).isEqualTo(200);
        mvc.perform(get("/api/product-requests/" + canceled + "/image").header("Authorization", bearer(cashier2Token))).andExpect(status().isNotFound());
        assertThat(count("SELECT COUNT(*) FROM product_requests WHERE request_id = ? AND image IS NOT NULL", canceled)).isEqualTo(1);

        // rejection: this photo AND the canceled one are removed with the decision; one IMAGE_PURGED event each
        assertThat(postJson(shini.adminToken(), "/api/product-requests/" + rejected + "/reject",
                "{\"version\":0,\"reason\":\"Not sold here\"}").getResponse().getStatus()).isEqualTo(200);
        for (long id : new long[]{rejected, canceled}) {
            assertThat(count("SELECT COUNT(*) FROM product_requests WHERE request_id = ? AND image IS NULL AND image_mime IS NULL "
                    + "AND image_purged_at IS NOT NULL", id)).isEqualTo(1);
            assertThat(count("SELECT COUNT(*) FROM product_request_events WHERE request_id = ? AND action = 'IMAGE_PURGED'", id)).isEqualTo(1);
        }
        assertThat(count("SELECT COUNT(*) FROM product_requests WHERE request_id = ? AND status = 'REJECTED' "
                + "AND decision_note = 'Not sold here'", rejected)).isEqualTo(1);   // nothing else of the request changed
        mvc.perform(get("/api/product-requests/" + rejected + "/image").header("Authorization", bearer(shini.adminToken()))).andExpect(status().isNotFound());

        // the pending one keeps its photo until it is decided; approval with "use the photo" copies it to the product first
        assertThat(count("SELECT COUNT(*) FROM product_requests WHERE request_id = ? AND image IS NOT NULL", approved)).isEqualTo(1);
        String json = approveJson(0, "Snack Approved", null, true, 3).replace("\"useRequestPhoto\":false", "\"useRequestPhoto\":true");
        MvcResult ok = postJson(shini.adminToken(), "/api/product-requests/" + approved + "/approve", json);
        assertThat(ok.getResponse().getStatus()).isEqualTo(200);
        long pid = body(ok).get("createdProductId").asLong();
        assertThat(count("SELECT COUNT(*) FROM products WHERE product_id = ? AND image IS NOT NULL", pid)).isEqualTo(1);
        assertThat(count("SELECT COUNT(*) FROM product_requests WHERE request_id = ? AND image IS NULL AND image_purged_at IS NOT NULL", approved)).isEqualTo(1);
        assertThat(count("SELECT COUNT(*) FROM product_request_events WHERE request_id = ? AND action = 'IMAGE_PURGED'", approved)).isEqualTo(1);
    }

    // ── submit, idempotency, validation ──────────────────────────────────────────────────

    @Test
    void cashierSubmitsAndAnIdenticalRetryReturnsTheSameRequestWithoutWritingAgain() throws Exception {
        long id = submit(shini.cashierToken(), "c1-req-0001", "Choco Wafer 40g", "7290000001111");
        assertThat(db.queryForObject("SELECT business_date FROM product_requests WHERE request_id = ?", String.class, id))
                .isEqualTo(fx.businessDate(shini.storeId()).toString());   // the store-local day, not the server's UTC day

        // the phone did not get the answer (timeout after commit) and sends exactly the same again
        MvcResult again = mvc.perform(submitReq(shini.cashierToken(), "c1-req-0001", "  choco   WAFER 40g ", "7290000001111", "BARCODE_SCAN"))
                .andExpect(status().isOk()).andReturn();
        assertThat(body(again).get("replayed").asBoolean()).isTrue();
        assertThat(body(again).get("request").get("requestId").asLong()).isEqualTo(id);
        assertThat(count("SELECT COUNT(*) FROM product_requests")).isEqualTo(1);
        assertThat(count("SELECT COUNT(*) FROM product_request_events WHERE request_id = ?", id)).isEqualTo(1);

        // the same id with other content is refused
        MvcResult reused = mvc.perform(submitReq(shini.cashierToken(), "c1-req-0001", "Another product", null, "MANUAL")).andReturn();
        assertThat(reused.getResponse().getStatus()).isEqualTo(409);
        assertThat(code(reused)).isEqualTo("CLIENT_REQUEST_ID_REUSED");

        // the same client id from ANOTHER cashier is a different request (the key is store + requester + id)
        long other = submit(cashier2Token, "c1-req-0001", "Another product", null);
        assertThat(other).isNotEqualTo(id);
    }

    @Test
    void forgedFieldsAndUnknownFilesAreRefused() throws Exception {
        for (String forged : List.of("price", "sellingPrice", "quantity", "status", "storeId", "requestedBy", "createdProductId",
                "decidedBy", "version", "costPrice", "supplierName")) {
            MvcResult r = mvc.perform(submitReq(shini.cashierToken(), "forge-" + forged, "Juice 1L", null, "MANUAL").param(forged, "1"))
                    .andReturn();
            assertThat(r.getResponse().getStatus()).as(forged).isEqualTo(400);
            assertThat(code(r)).isEqualTo("UNKNOWN_FIELD");
        }
        MvcResult file = mvc.perform(submitReq(shini.cashierToken(), "forge-file", "Juice 1L", null, "MANUAL")
                .file(new MockMultipartFile("receipt", "x.jpg", "image/jpeg", jpeg(100, 100)))).andReturn();
        assertThat(file.getResponse().getStatus()).isEqualTo(400);
        MvcResult twice = mvc.perform(submitReq(shini.cashierToken(), "dup-field", "Juice 1L", null, "MANUAL").param("name", "Other"))
                .andReturn();
        assertThat(code(twice)).isEqualTo("DUPLICATE_FIELD");
        MvcResult badSource = mvc.perform(submitReq(shini.cashierToken(), "bad-source", "Juice", null, "GUARDIAN")).andReturn();
        assertThat(badSource.getResponse().getStatus()).isEqualTo(400);
        MvcResult badId = mvc.perform(submitReq(shini.cashierToken(), "x", "Juice", null, "MANUAL")).andReturn();
        assertThat(badId.getResponse().getStatus()).isEqualTo(400);
        MvcResult badBarcode = mvc.perform(submitReq(shini.cashierToken(), "bad-barcode", "Juice", "12AB", "BARCODE_SCAN")).andReturn();
        assertThat(badBarcode.getResponse().getStatus()).isEqualTo(400);
        assertThat(count("SELECT COUNT(*) FROM product_requests")).isZero();
    }

    @Test
    void photoIsSanitizedReorientedAndStrippedAndOnlyVisibleToAllowedUsers() throws Exception {
        byte[] exif = jpegWithExifOrientation6(320, 160);   // landscape pixels, camera says "portrait"
        MvcResult r = mvc.perform(submitReq(shini.cashierToken(), "photo-0001", "Unknown snack", null, "PHOTO_AI")
                .file(new MockMultipartFile("image", "p.jpg", "image/jpeg", exif))).andExpect(status().isCreated()).andReturn();
        long id = body(r).get("request").get("requestId").asLong();
        assertThat(body(r).get("request").get("hasImage").asBoolean()).isTrue();

        MvcResult img = mvc.perform(get("/api/product-requests/" + id + "/image").header("Authorization", bearer(shini.adminToken())))
                .andExpect(status().isOk()).andReturn();
        assertThat(img.getResponse().getContentType()).isEqualTo("image/jpeg");
        assertThat(img.getResponse().getHeader("Cache-Control")).contains("no-store");
        assertThat(img.getResponse().getHeader("X-Content-Type-Options")).isEqualTo("nosniff");
        byte[] stored = img.getResponse().getContentAsByteArray();
        assertThat(new String(stored, java.nio.charset.StandardCharsets.ISO_8859_1)).doesNotContain("SECRET-METADATA").doesNotContain("Exif");
        BufferedImage back = ImageIO.read(new ByteArrayInputStream(stored));
        assertThat(back.getWidth()).isEqualTo(160);   // turned upright
        assertThat(back.getHeight()).isEqualTo(320);
        Color topRight = new Color(back.getRGB(back.getWidth() - 10, 10));
        assertThat(topRight.getBlue()).isGreaterThan(150);   // the top-left marker moved to the top-right (90° clockwise)

        // the requester sees it; another cashier of the same store and another store do not even learn it exists
        mvc.perform(get("/api/product-requests/" + id + "/image").header("Authorization", bearer(shini.cashierToken()))).andExpect(status().isOk());
        mvc.perform(get("/api/product-requests/" + id + "/image").header("Authorization", bearer(cashier2Token))).andExpect(status().isNotFound());
        mvc.perform(get("/api/product-requests/" + id + "/image").header("Authorization", bearer(neshan.adminToken()))).andExpect(status().isNotFound());
        mvc.perform(get("/api/product-requests/" + id + "/image").header("Authorization", bearer(sysadminToken()))).andExpect(status().isForbidden());

        // lists never carry photo bytes
        String list = mvc.perform(get("/api/product-requests").header("Authorization", bearer(shini.adminToken())))
                .andExpect(status().isOk()).andReturn().getResponse().getContentAsString();
        assertThat(list).doesNotContain("\"image\"").contains("\"hasImage\":true");
    }

    @Test
    void oversizedAndInvalidPhotosAreRefused() throws Exception {
        byte[] big = noisePng(800, 800);   // ~1.9 MB: above the 1.5 MB limit, below the 3 MB upload limit
        assertThat(big.length).isGreaterThan(1_572_864).isLessThan(3 * 1024 * 1024);
        MvcResult r = mvc.perform(submitReq(shini.cashierToken(), "big-photo-1", "Big", null, "PHOTO_AI")
                .file(new MockMultipartFile("image", "b.png", "image/png", big))).andReturn();
        assertThat(r.getResponse().getStatus()).isEqualTo(413);
        assertThat(code(r)).isEqualTo("IMAGE_TOO_LARGE");
        MvcResult notImage = mvc.perform(submitReq(shini.cashierToken(), "fake-photo-1", "Fake", null, "PHOTO_AI")
                .file(new MockMultipartFile("image", "f.jpg", "image/jpeg", "<html>not an image</html>".getBytes()))).andReturn();
        assertThat(notImage.getResponse().getStatus()).isEqualTo(415);   // not a JPEG/PNG at all
        MvcResult tiny = mvc.perform(submitReq(shini.cashierToken(), "tiny-photo-1", "Tiny", null, "PHOTO_AI")
                .file(new MockMultipartFile("image", "t.jpg", "image/jpeg", jpeg(20, 20)))).andReturn();
        assertThat(tiny.getResponse().getStatus()).isEqualTo(400);
        assertThat(count("SELECT COUNT(*) FROM product_requests")).isZero();
    }

    @Test
    void pendingAndDailyLimitsUseTheStoreLocalDay() throws Exception {
        List<Long> ids = new ArrayList<>();
        for (int i = 0; i < 10; i++) ids.add(submit(shini.cashierToken(), "limit-a-" + i, "Item A" + i, null));
        MvcResult eleventh = mvc.perform(submitReq(shini.cashierToken(), "limit-a-10", "Item A10", null, "MANUAL")).andReturn();
        assertThat(eleventh.getResponse().getStatus()).isEqualTo(429);
        assertThat(code(eleventh)).isEqualTo("TOO_MANY_PENDING_REQUESTS");
        // another cashier of the same store has their own allowance
        submit(cashier2Token, "limit-b-0", "Item B0", null);
        for (long id : ids) {
            assertThat(postJson(shini.cashierToken(), "/api/product-requests/" + id + "/cancel", "{\"version\":0}").getResponse().getStatus())
                    .isEqualTo(200);
        }
        long last = 0;
        for (int i = 10; i < 20; i++) last = submit(shini.cashierToken(), "limit-a-" + i, "Item A" + i, null);
        postJson(shini.cashierToken(), "/api/product-requests/" + last + "/cancel", "{\"version\":0}");   // 9 pending, 20 today
        MvcResult daily = mvc.perform(submitReq(shini.cashierToken(), "limit-a-20", "Item A20", null, "MANUAL")).andReturn();
        assertThat(daily.getResponse().getStatus()).isEqualTo(429);
        assertThat(code(daily)).isEqualTo("DAILY_REQUEST_LIMIT");
        // requests of an earlier store day do not count
        String trigger = db.queryForObject("SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = 'trg_product_requests_update'",
                String.class);
        db.execute("DROP TRIGGER trg_product_requests_update");   // test database only: age the rows, then restore the trigger
        try {
            db.update("UPDATE product_requests SET business_date = '2026-01-01' WHERE requested_by = (SELECT user_id FROM users WHERE username = 'shini.cashier')");
        } finally {
            db.execute(trigger);
        }
        MvcResult nextDay = mvc.perform(submitReq(shini.cashierToken(), "limit-a-21", "Item A21", null, "MANUAL")).andReturn();
        assertThat(nextDay.getResponse().getStatus()).isEqualTo(201);
    }

    // ── reading ──────────────────────────────────────────────────────────────────────────

    @Test
    void listsArePagedSortedFilteredAndScopedToTheRightPeople() throws Exception {
        for (int i = 0; i < 7; i++) submit(shini.cashierToken(), "page-req-" + i, "Snack " + i, null);
        submit(cashier2Token, "page-req-x", "Shampoo 100_% special", null);
        submit(neshan.cashierToken(), "page-req-n", "Neshan only", null);

        JsonNode p0 = body(mvc.perform(get("/api/product-requests?size=3&page=0").header("Authorization", bearer(shini.adminToken())))
                .andExpect(status().isOk()).andReturn());
        assertThat(p0.get("total").asLong()).isEqualTo(8);
        assertThat(p0.get("items")).hasSize(3);
        JsonNode p2 = body(mvc.perform(get("/api/product-requests?size=3&page=2").header("Authorization", bearer(shini.adminToken())))
                .andReturn());
        assertThat(p2.get("items")).hasSize(2);
        List<Long> all = new ArrayList<>();
        for (int page = 0; page < 3; page++) {
            JsonNode p = body(mvc.perform(get("/api/product-requests?size=3&page=" + page).header("Authorization", bearer(shini.adminToken())))
                    .andReturn());
            p.get("items").forEach(n -> all.add(n.get("requestId").asLong()));
        }
        assertThat(all).doesNotHaveDuplicates().hasSize(8);
        assertThat(all).isSortedAccordingTo((a, b) -> Long.compare(b, a));   // same second: newest id first, deterministic

        // the search treats % and _ literally
        JsonNode q = body(mvc.perform(get("/api/product-requests").param("q", "100_%").header("Authorization", bearer(shini.adminToken())))
                .andReturn());
        assertThat(q.get("total").asLong()).isEqualTo(1);
        JsonNode none = body(mvc.perform(get("/api/product-requests").param("q", "_").header("Authorization", bearer(shini.adminToken())))
                .andReturn());
        assertThat(none.get("total").asLong()).isEqualTo(1);

        // the cashier only sees their own requests and cannot list the store
        JsonNode mine = body(mvc.perform(get("/api/product-requests/mine").header("Authorization", bearer(cashier2Token))).andReturn());
        assertThat(mine.get("total").asLong()).isEqualTo(1);
        mvc.perform(get("/api/product-requests").header("Authorization", bearer(shini.cashierToken()))).andExpect(status().isForbidden());

        // bounds
        for (String bad : List.of("size=0", "size=51", "page=-1", "status=DONE")) {
            assertThat(mvc.perform(get("/api/product-requests?" + bad).header("Authorization", bearer(shini.adminToken()))).andReturn()
                    .getResponse().getStatus()).as(bad).isEqualTo(400);
        }
        // counts: the manager sees the store, the cashier their own
        assertThat(body(mvc.perform(get("/api/product-requests/pending-count").header("Authorization", bearer(shini.adminToken()))).andReturn())
                .get("pending").asLong()).isEqualTo(8);
        assertThat(body(mvc.perform(get("/api/product-requests/pending-count").header("Authorization", bearer(shini.cashierToken()))).andReturn())
                .get("pending").asLong()).isEqualTo(7);
        assertThat(body(mvc.perform(get("/api/product-requests/pending-count").header("Authorization", bearer(neshan.adminToken()))).andReturn())
                .get("pending").asLong()).isEqualTo(1);
    }

    @Test
    void permissionMatrix() throws Exception {
        long id = submit(shini.cashierToken(), "perm-0001", "Perm product", null);
        String sys = sysadminToken();
        // System Admin: never (403 from the security rules, before any data)
        mvc.perform(get("/api/product-requests").header("Authorization", bearer(sys))).andExpect(status().isForbidden());
        mvc.perform(get("/api/product-requests/" + id).header("Authorization", bearer(sys))).andExpect(status().isForbidden());
        mvc.perform(submitReq(sys, "sys-req-01", "X", null, "MANUAL")).andExpect(status().isForbidden());
        assertThat(postJson(sys, "/api/product-requests/" + id + "/approve", approveJson(0, "X", null, true, 0)).getResponse().getStatus())
                .isEqualTo(403);
        // no token
        mvc.perform(get("/api/product-requests/" + id)).andExpect(status().isUnauthorized());
        // another store: as if it did not exist
        mvc.perform(get("/api/product-requests/" + id).header("Authorization", bearer(neshan.adminToken()))).andExpect(status().isNotFound());
        assertThat(postJson(neshan.adminToken(), "/api/product-requests/" + id + "/approve", approveJson(0, "X", null, true, 0))
                .getResponse().getStatus()).isEqualTo(404);
        assertThat(postJson(neshan.adminToken(), "/api/product-requests/" + id + "/reject", "{\"version\":0,\"reason\":\"no way\"}")
                .getResponse().getStatus()).isEqualTo(404);
        assertThat(postJson(neshan.cashierToken(), "/api/product-requests/" + id + "/cancel", "{\"version\":0}").getResponse().getStatus())
                .isEqualTo(404);
        // another cashier of the same store
        mvc.perform(get("/api/product-requests/" + id).header("Authorization", bearer(cashier2Token))).andExpect(status().isNotFound());
        assertThat(postJson(cashier2Token, "/api/product-requests/" + id + "/cancel", "{\"version\":0}").getResponse().getStatus())
                .isEqualTo(404);
        // the requesting cashier cannot decide; the manager cannot cancel on their behalf (they reject with a reason)
        assertThat(postJson(shini.cashierToken(), "/api/product-requests/" + id + "/approve", approveJson(0, "X", null, true, 0))
                .getResponse().getStatus()).isEqualTo(403);
        assertThat(postJson(shini.cashierToken(), "/api/product-requests/" + id + "/reject", "{\"version\":0,\"reason\":\"self\"}")
                .getResponse().getStatus()).isEqualTo(403);
        assertThat(postJson(shini.adminToken(), "/api/product-requests/" + id + "/cancel", "{\"version\":0}").getResponse().getStatus())
                .isEqualTo(403);
        // unknown id: 404 too
        mvc.perform(get("/api/product-requests/999999").header("Authorization", bearer(shini.adminToken()))).andExpect(status().isNotFound());
        // nothing changed
        assertThat(db.queryForObject("SELECT status FROM product_requests WHERE request_id = ?", String.class, id)).isEqualTo("PENDING");
        assertThat(count("SELECT COUNT(*) FROM product_request_events WHERE request_id = ?", id)).isEqualTo(1);
    }

    // ── decisions ────────────────────────────────────────────────────────────────────────

    @Test
    void approvalWithTheScannedBarcodeCreatesOneSellableProductInOneStep() throws Exception {
        long id = submit(shini.cashierToken(), "appr-0001", "Mango Juice 1L", "7290000002222");
        long outboxBefore = count("SELECT COUNT(*) FROM sync_outbox");
        // forged / unknown approval fields
        MvcResult forged = postJson(shini.adminToken(), "/api/product-requests/" + id + "/approve",
                approveJson(0, "Mango Juice 1L", "7290000002222", false, 5).replace("{\"version\"", "{\"storeId\":2,\"version\""));
        assertThat(forged.getResponse().getStatus()).isEqualTo(400);
        // a stale version
        MvcResult stale = postJson(shini.adminToken(), "/api/product-requests/" + id + "/approve",
                approveJson(3, "Mango Juice 1L", "7290000002222", false, 5));
        assertThat(code(stale)).isEqualTo("PRODUCT_REQUEST_CHANGED");

        MvcResult ok = postJson(shini.adminToken(), "/api/product-requests/" + id + "/approve",
                approveJson(0, "Mango Juice 1L", "7290000002222", false, 5));
        assertThat(ok.getResponse().getStatus()).as(ok.getResponse().getContentAsString()).isEqualTo(200);
        JsonNode s = body(ok);
        assertThat(s.get("status").asText()).isEqualTo("APPROVED");
        long productId = s.get("createdProductId").asLong();
        Map<String, Object> p = db.queryForMap("SELECT store_id, barcode, quantity, selling_price FROM products WHERE product_id = ?", productId);
        assertThat(((Number) p.get("store_id")).longValue()).isEqualTo(shini.storeId());
        assertThat(p.get("barcode")).isEqualTo("7290000002222");
        assertThat(((Number) p.get("quantity")).intValue()).isEqualTo(5);
        assertThat(count("SELECT COUNT(*) FROM sync_outbox")).isGreaterThan(outboxBefore);  // the normal product sync path
        assertThat(db.queryForList("SELECT action FROM product_request_events WHERE request_id = ? ORDER BY event_id", String.class, id))
                .containsExactly("SUBMITTED", "APPROVED");

        // the cashier sees the outcome and the created product
        JsonNode d = body(mvc.perform(get("/api/product-requests/" + id).header("Authorization", bearer(shini.cashierToken()))).andReturn());
        assertThat(d.get("request").get("status").asText()).isEqualTo("APPROVED");
        assertThat(d.get("product").get("barcode").asText()).isEqualTo("7290000002222");

        // the approved product is found by the normal scan lookup (also in its UPC-A form? 13 digits here: exact)
        mvc.perform(get("/api/products/by-barcode").param("code", "7290000002222").header("Authorization", bearer(shini.cashierToken())))
                .andExpect(status().isOk());

        // a second decision: refused, nothing changes
        MvcResult again = postJson(shini.adminToken(), "/api/product-requests/" + id + "/approve",
                approveJson(1, "Mango Juice 1L", "7290000002222", false, 5));
        assertThat(code(again)).isEqualTo("PRODUCT_REQUEST_ALREADY_DECIDED");
        MvcResult cancel = postJson(shini.cashierToken(), "/api/product-requests/" + id + "/cancel", "{\"version\":1}");
        assertThat(cancel.getResponse().getStatus()).isEqualTo(409);
        assertThat(count("SELECT COUNT(*) FROM products WHERE store_id = ?", shini.storeId())).isEqualTo(1);

        // a product that came from a request is still an ordinary product: it can be deleted as before
        mvc.perform(org.springframework.test.web.servlet.request.MockMvcRequestBuilders.delete("/api/products/" + productId)
                .header("Authorization", bearer(shini.adminToken()))).andExpect(status().is2xxSuccessful());
        JsonNode gone = body(mvc.perform(get("/api/product-requests/" + id).header("Authorization", bearer(shini.adminToken()))).andReturn());
        assertThat(gone.get("productStillExists").asBoolean()).isFalse();
    }

    @Test
    void approvalWithoutABarcodeGeneratesAStoreBarcode() throws Exception {
        long id = submit(shini.cashierToken(), "gen-0001", "Loose dates 500g", null);
        MvcResult missing = postJson(shini.adminToken(), "/api/product-requests/" + id + "/approve", approveJson(0, "Dates 500g", null, false, 0));
        assertThat(code(missing)).isEqualTo("BARCODE_REQUIRED");
        MvcResult ok = postJson(shini.adminToken(), "/api/product-requests/" + id + "/approve", approveJson(0, "Dates 500g", null, true, 0));
        assertThat(ok.getResponse().getStatus()).as(ok.getResponse().getContentAsString()).isEqualTo(200);
        long productId = body(ok).get("createdProductId").asLong();
        String barcode = db.queryForObject("SELECT barcode FROM products WHERE product_id = ?", String.class, productId);
        assertThat(barcode).matches("\\d{8,14}");
        assertThat(db.queryForObject("SELECT details FROM product_request_events WHERE request_id = ? AND action = 'APPROVED'", String.class, id))
                .contains("\"barcodeGenerated\":true").contains("\"openingQuantity\":0");
    }

    @Test
    void equivalentBarcodeFormsAreOneProduct() throws Exception {
        createProduct(shini.adminToken(), "Known cola", "0049000000443", 3.0, 10);   // EAN-13 with a leading zero
        // a scan of its UPC-A form is the SAME product: no request is created
        MvcResult r = mvc.perform(submitReq(shini.cashierToken(), "eq-form-01", "Cola", "049000000443", "BARCODE_SCAN")).andReturn();
        assertThat(r.getResponse().getStatus()).isEqualTo(409);
        assertThat(code(r)).isEqualTo("PRODUCT_ALREADY_EXISTS");
        assertThat(body(r).get("details").get("productName").asText()).isEqualTo("Known cola");
        // two requests for one barcode (also in another form) while the first is pending: one request
        submit(shini.cashierToken(), "eq-form-02", "New chips", "0012345678905");
        MvcResult dup = mvc.perform(submitReq(cashier2Token, "eq-form-03", "Chips", "012345678905", "BARCODE_SCAN")).andReturn();
        assertThat(code(dup)).isEqualTo("REQUEST_ALREADY_PENDING_FOR_BARCODE");
        // the same barcode in another store is unrelated
        submit(neshan.cashierToken(), "eq-form-04", "Chips", "0012345678905");
    }

    @Test
    void productThatAppearedSinceTheRequestIsNotDuplicated() throws Exception {
        long id = submit(shini.cashierToken(), "appear-001", "Biscuits", "7290000003333");
        long existing = createProduct(shini.adminToken(), "Biscuits (added by hand)", "7290000003333", 2.0, 4);
        // the manager sees it in the review
        JsonNode d = body(mvc.perform(get("/api/product-requests/" + id).header("Authorization", bearer(shini.adminToken()))).andReturn());
        assertThat(d.get("sameBarcodeProducts").get(0).get("productId").asLong()).isEqualTo(existing);
        MvcResult r = postJson(shini.adminToken(), "/api/product-requests/" + id + "/approve", approveJson(0, "Biscuits", "7290000003333", false, 3));
        assertThat(r.getResponse().getStatus()).isEqualTo(409);
        assertThat(code(r)).isEqualTo("PRODUCT_ALREADY_EXISTS");
        assertThat(count("SELECT COUNT(*) FROM products WHERE store_id = ? AND barcode = '7290000003333'", shini.storeId())).isEqualTo(1);
        assertThat(db.queryForObject("SELECT status FROM product_requests WHERE request_id = ?", String.class, id)).isEqualTo("PENDING");
        // the manager rejects with a reason that points to the existing product
        MvcResult rej = postJson(shini.adminToken(), "/api/product-requests/" + id + "/reject",
                "{\"version\":0,\"reason\":\"Already in stock as 'Biscuits (added by hand)'\"}");
        assertThat(rej.getResponse().getStatus()).isEqualTo(200);
        JsonNode mine = body(mvc.perform(get("/api/product-requests/mine").header("Authorization", bearer(shini.cashierToken()))).andReturn());
        assertThat(mine.get("items").get(0).get("decisionNote").asText()).contains("Biscuits (added by hand)");
    }

    @Test
    void rejectNeedsAReasonAndCancelNeedsTheCurrentVersion() throws Exception {
        long id = submit(shini.cashierToken(), "rej-00001", "Strange item", null);
        for (String bad : List.of("{\"version\":0}", "{\"version\":0,\"reason\":\"  \"}", "{\"version\":0,\"reason\":\"no\"}",
                "{\"version\":0,\"reason\":\"" + "x".repeat(301) + "\"}")) {
            assertThat(postJson(shini.adminToken(), "/api/product-requests/" + id + "/reject", bad).getResponse().getStatus()).as(bad)
                    .isEqualTo(400);
        }
        assertThat(postJson(shini.adminToken(), "/api/product-requests/" + id + "/reject", "{\"version\":0,\"reason\":\"ok\",\"status\":\"APPROVED\"}")
                .getResponse().getStatus()).isEqualTo(400);
        long id2 = submit(shini.cashierToken(), "can-00001", "Changed my mind", null);
        assertThat(code(postJson(shini.cashierToken(), "/api/product-requests/" + id2 + "/cancel", "{\"version\":5}"))).isEqualTo("PRODUCT_REQUEST_CHANGED");
        assertThat(postJson(shini.cashierToken(), "/api/product-requests/" + id2 + "/cancel", "{}").getResponse().getStatus()).isEqualTo(400);
        MvcResult c = postJson(shini.cashierToken(), "/api/product-requests/" + id2 + "/cancel", "{\"version\":0}");
        assertThat(body(c).get("status").asText()).isEqualTo("CANCELED");
        assertThat(count("SELECT COUNT(*) FROM product_requests WHERE status = 'PENDING'")).isEqualTo(1);
    }

    // ── concurrency ──────────────────────────────────────────────────────────────────────

    private List<MvcResult> race(List<Callable<MvcResult>> calls) throws Exception {
        ExecutorService pool = Executors.newFixedThreadPool(calls.size());
        CountDownLatch go = new CountDownLatch(1);
        try {
            List<Future<MvcResult>> fs = new ArrayList<>();
            for (Callable<MvcResult> c : calls) fs.add(pool.submit(() -> {
                go.await();
                return c.call();
            }));
            go.countDown();
            List<MvcResult> out = new ArrayList<>();
            for (Future<MvcResult> f : fs) out.add(f.get());
            return out;
        } finally {
            pool.shutdownNow();
        }
    }

    private static String statuses(List<MvcResult> rs) {
        StringBuilder b = new StringBuilder();
        for (MvcResult r : rs) {
            try {
                b.append(r.getResponse().getStatus()).append(' ').append(r.getResponse().getContentAsString()).append(" | ");
            } catch (Exception e) {
                b.append("? | ");
            }
        }
        return b.toString();
    }

    private static long statusCount(List<MvcResult> rs, int status) {
        return rs.stream().filter(r -> r.getResponse().getStatus() == status).count();
    }

    @Test
    void approveRejectAndCancelRacingOnOneRequestHaveExactlyOneWinner() throws Exception {
        for (int round = 0; round < 3; round++) {
            String name = "Race " + round;
            long id = submit(shini.cashierToken(), "race-" + round + "-0001", name, null);
            String path = "/api/product-requests/" + id;
            List<MvcResult> rs = race(List.of(
                    () -> postJson(shini.adminToken(), path + "/approve", approveJson(0, name, null, true, 2)),
                    () -> postJson(shini.adminToken(), path + "/approve", approveJson(0, name, null, true, 2)),
                    () -> postJson(shini.adminToken(), path + "/reject", "{\"version\":0,\"reason\":\"Parallel reject\"}"),
                    () -> postJson(shini.cashierToken(), path + "/cancel", "{\"version\":0}")));
            assertThat(statusCount(rs, 200)).as("round " + round + ": " + rs.stream().map(r -> r.getResponse().getStatus()).toList())
                    .isEqualTo(1);
            assertThat(statusCount(rs, 409)).isEqualTo(3);
            String finalStatus = db.queryForObject("SELECT status FROM product_requests WHERE request_id = ?", String.class, id);
            long products = count("SELECT COUNT(*) FROM products WHERE name = ?", name);
            assertThat(products).isEqualTo("APPROVED".equals(finalStatus) ? 1 : 0);
            assertThat(count("SELECT COUNT(*) FROM product_request_events WHERE request_id = ?", id)).isEqualTo(2);
            assertThat(db.queryForObject("SELECT version FROM product_requests WHERE request_id = ?", Long.class, id)).isEqualTo(1);
        }
    }

    @Test
    void parallelIdenticalSubmissionsCreateOneRequest() throws Exception {
        List<Callable<MvcResult>> calls = new ArrayList<>();
        for (int i = 0; i < 5; i++) {
            calls.add(() -> mvc.perform(submitReq(shini.cashierToken(), "tap-tap-0001", "Rapid taps", "7290000004444", "BARCODE_SCAN"))
                    .andReturn());
        }
        List<MvcResult> rs = race(calls);
        assertThat(statusCount(rs, 201)).as(rs.stream().map(r -> r.getResponse().getStatus()).toList().toString()).isEqualTo(1);
        assertThat(statusCount(rs, 200)).as(statuses(rs)).isEqualTo(4);   // the others are answered as retries of the same request
        assertThat(count("SELECT COUNT(*) FROM product_requests")).isEqualTo(1);
        assertThat(count("SELECT COUNT(*) FROM product_request_events")).isEqualTo(1);

        // two different cashiers racing for the same new barcode: one request, the other is told it is pending
        List<MvcResult> two = race(List.of(
                () -> mvc.perform(submitReq(shini.cashierToken(), "same-bc-001", "Same", "7290000005555", "BARCODE_SCAN")).andReturn(),
                () -> mvc.perform(submitReq(cashier2Token, "same-bc-002", "Same", "7290000005555", "BARCODE_SCAN")).andReturn()));
        assertThat(statusCount(two, 201)).isEqualTo(1);
        assertThat(statusCount(two, 409)).isEqualTo(1);
        assertThat(count("SELECT COUNT(*) FROM product_requests WHERE barcode = '7290000005555'")).isEqualTo(1);
    }

    // ── one transaction: a failure at any point leaves nothing ───────────────────────────

    @Test
    void aFailureInsideTheApprovalLeavesNoProductNoStockNoSyncEntryAndThePendingRequest() throws Exception {
        long id = submit(shini.cashierToken(), "fault-0001", "Fault product", "7290000006666");
        for (String point : List.of("after-product", "after-request-update", "after-event")) {
            long products = count("SELECT COUNT(*) FROM products");
            long outbox = count("SELECT COUNT(*) FROM sync_outbox");
            long events = count("SELECT COUNT(*) FROM product_request_events");
            long movements = count("SELECT COUNT(*) FROM activity_log");
            service.faultHook = p -> {
                if (p.equals(point)) throw new IllegalStateException("forced test failure at " + p);
            };
            int st;
            try {
                st = postJson(shini.adminToken(), "/api/product-requests/" + id + "/approve",
                        approveJson(0, "Fault product", "7290000006666", false, 7)).getResponse().getStatus();
            } catch (Exception e) {
                st = 500;   // MockMvc rethrows an unhandled server error
            }
            assertThat(st).as(point).isGreaterThanOrEqualTo(500);
            assertThat(count("SELECT COUNT(*) FROM products")).as(point).isEqualTo(products);
            assertThat(count("SELECT COUNT(*) FROM sync_outbox")).as(point).isEqualTo(outbox);
            assertThat(count("SELECT COUNT(*) FROM product_request_events")).as(point).isEqualTo(events);
            assertThat(count("SELECT COUNT(*) FROM activity_log")).as(point).isEqualTo(movements);
            Map<String, Object> r = db.queryForMap("SELECT status, version, created_product_id, decided_by FROM product_requests WHERE request_id = ?", id);
            assertThat(r.get("status")).as(point).isEqualTo("PENDING");
            assertThat(((Number) r.get("version")).longValue()).isZero();
            assertThat(r.get("created_product_id")).isNull();
            assertThat(r.get("decided_by")).isNull();
        }
        service.faultHook = null;
        MvcResult ok = postJson(shini.adminToken(), "/api/product-requests/" + id + "/approve", approveJson(0, "Fault product", "7290000006666", false, 7));
        assertThat(ok.getResponse().getStatus()).isEqualTo(200);   // after the failures the same approval still works
        assertThat(count("SELECT COUNT(*) FROM products WHERE barcode = '7290000006666'")).isEqualTo(1);
    }

    @Test
    void statusDescribesTheSwitchAndLimits() throws Exception {
        JsonNode s = body(mvc.perform(get("/api/product-requests/status").header("Authorization", bearer(shini.cashierToken())))
                .andExpect(status().isOk()).andReturn());
        assertThat(s.get("enabled").asBoolean()).isTrue();
        assertThat(s.get("canReview").asBoolean()).isFalse();
        assertThat(s.get("maxImageBytes").asInt()).isEqualTo(1_572_864);
        assertThat(body(mvc.perform(get("/api/product-requests/status").header("Authorization", bearer(shini.adminToken()))).andReturn())
                .get("canReview").asBoolean()).isTrue();
    }
}
