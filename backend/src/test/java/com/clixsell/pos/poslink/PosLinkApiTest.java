package com.clixsell.pos.poslink;

import com.clixsell.pos.ApiTestBase;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneId;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.delete;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;

/**
 * Mobile ↔ Desktop POS link: secure pairing and invoice-bound transfer of scanned products.
 * No database table is involved; the service keeps everything in memory.
 */
class PosLinkApiTest extends ApiTestBase {

    private static final JsonMapper JSON = JsonMapper.builder().build();

    @Autowired
    private PosLinkService service;

    private final MutableClock clock = new MutableClock();
    private StoreSetup shini;
    private StoreSetup neshan;
    private String phone;      // a second login of the Shini cashier (the phone)
    private long milk;

    @BeforeEach
    void setUp() throws Exception {
        service.clearForTests();
        service.setClock(clock);
        shini = setupStore("Shini Supermarket", "shini");
        neshan = setupStore("Neshan Market", "neshan");
        phone = login(shini.cashierUsername(), CASHIER_PASSWORD);
        milk = createProduct(shini.adminToken(), "Jericho Milk 1L", "4006381333931", 5.5, 12);
    }

    @AfterEach
    void tearDown() {
        service.setClock(Clock.systemUTC());
        service.clearForTests();
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    private record Res(int status, JsonNode body) {
        String code() {
            return body == null || body.get("code") == null ? null : body.get("code").asText();
        }
    }

    private Res call(String token, MockHttpServletRequestBuilder req, String body) throws Exception {
        if (token != null) req = req.header("Authorization", bearer(token));
        if (body != null) req = req.contentType(MediaType.APPLICATION_JSON).content(body);
        MvcResult r = mvc.perform(req).andReturn();
        String text = r.getResponse().getContentAsString();
        return new Res(r.getResponse().getStatus(), text.isEmpty() ? null : JSON.readTree(text));
    }

    private JsonNode create(String token) throws Exception {
        Res r = call(token, post("/api/pos-link/pairings"), null);
        assertThat(r.status()).isEqualTo(200);
        return r.body();
    }

    private Res pair(String token, String code) throws Exception {
        return call(token, post("/api/pos-link/pair"), JSON.writeValueAsString(java.util.Map.of("code", code)));
    }

    private Res poll(String token, String pairingId, String cartId, boolean accepting) throws Exception {
        var m = new java.util.HashMap<String, Object>();
        m.put("pairingId", pairingId);
        m.put("cartId", cartId);
        m.put("accepting", accepting);
        return call(token, post("/api/pos-link/desktop/poll"), JSON.writeValueAsString(m));
    }

    private Res ack(String token, String pairingId, String clientItemId, String outcome) throws Exception {
        return call(token, post("/api/pos-link/desktop/ack"), """
                {"pairingId":"%s","results":[{"clientItemId":"%s","outcome":"%s"}]}"""
                .formatted(pairingId, clientItemId, outcome));
    }

    private Res send(String token, String pairingId, String clientItemId, String cartId, long productId,
                     Long packageId, int qty) throws Exception {
        var m = new java.util.HashMap<String, Object>();
        m.put("pairingId", pairingId);
        m.put("clientItemId", clientItemId);
        m.put("cartId", cartId);
        m.put("productId", productId);
        m.put("packageId", packageId);
        m.put("quantity", qty);
        return call(token, post("/api/pos-link/phone/transfers"), JSON.writeValueAsString(m));
    }

    private Res status(String token, String pairingId, String clientItemId) throws Exception {
        return call(token, get("/api/pos-link/phone/transfers/" + clientItemId).param("pairingId", pairingId), null);
    }

    private Res phoneState(String token, String pairingId) throws Exception {
        return call(token, get("/api/pos-link/phone/state").param("pairingId", pairingId), null);
    }

    /** Desktop = the cashier's first login; phone = its second login; paired, desktop on invoice CART-A. */
    private String linked() throws Exception {
        JsonNode c = create(shini.cashierToken());
        String id = c.get("pairingId").asText();
        poll(shini.cashierToken(), id, "CART-AAAAAAAAAAAAAAAA", true);
        assertThat(pair(phone, c.get("qrCode").asText()).status()).isEqualTo(200);
        return id;
    }

    private static final String CART_A = "CART-AAAAAAAAAAAAAAAA";
    private static final String CART_B = "CART-BBBBBBBBBBBBBBBB";

    private static String item(int n) {
        return "item-0000000000000" + String.format("%03d", n);
    }

    // ── pairing ──────────────────────────────────────────────────────────────

    @Test
    void theQrCodeHoldsOnlyAPairingIdAndASecretNeverTheLoginToken() throws Exception {
        JsonNode c = create(shini.cashierToken());
        String qr = c.get("qrCode").asText();
        assertThat(qr).startsWith(PosLinkService.QR_PREFIX);
        assertThat(qr).doesNotContain(shini.cashierToken());
        String secret = qr.substring(qr.lastIndexOf(':') + 1);
        // 16 random bytes = 128 bits, base64url without padding
        assertThat(secret).hasSize(22).matches("[A-Za-z0-9_-]+");
        assertThat(c.get("expiresInSeconds").asLong()).isEqualTo(120);
        assertThat(c.toString()).doesNotContain(shini.cashierToken());
        // two pairings never share a secret
        String qr2 = create(shini.cashierToken()).get("qrCode").asText();
        assertThat(qr2).isNotEqualTo(qr);
    }

    @Test
    void thePhoneOfTheSameCashierPairsAndTheDesktopSeesIt() throws Exception {
        JsonNode c = create(shini.cashierToken());
        String id = c.get("pairingId").asText();
        Res before = poll(shini.cashierToken(), id, CART_A, true);
        assertThat(before.body().get("state").asText()).isEqualTo("PENDING");
        assertThat(before.body().get("phoneConnected").asBoolean()).isFalse();

        Res p = pair(phone, c.get("qrCode").asText());
        assertThat(p.status()).isEqualTo(200);
        assertThat(p.body().get("state").asText()).isEqualTo("CONNECTED");
        assertThat(p.body().get("cartId").asText()).isEqualTo(CART_A);
        assertThat(p.body().get("accepting").asBoolean()).isTrue();
        assertThat(p.body().get("desktopOnline").asBoolean()).isTrue();

        Res after = poll(shini.cashierToken(), id, CART_A, true);
        assertThat(after.body().get("phoneConnected").asBoolean()).isTrue();
    }

    @Test
    void anExpiredCodeIsRefused() throws Exception {
        JsonNode c = create(shini.cashierToken());
        clock.advance(Duration.ofSeconds(121));
        Res r = pair(phone, c.get("qrCode").asText());
        assertThat(r.status()).isEqualTo(409);
        assertThat(r.code()).isEqualTo("PAIRING_EXPIRED");
    }

    @Test
    void aWrongSecretIsCountedAndFiveFailuresBurnTheCode() throws Exception {
        JsonNode c = create(shini.cashierToken());
        String qr = c.get("qrCode").asText();
        String bad = qr.substring(0, qr.lastIndexOf(':') + 1) + "AAAAAAAAAAAAAAAAAAAAAA";
        for (int i = 0; i < 5; i++) {
            Res r = pair(phone, bad);
            assertThat(r.status()).isEqualTo(409);
            assertThat(r.code()).isEqualTo("PAIRING_INVALID");
        }
        // the right code no longer works
        assertThat(pair(phone, qr).code()).isEqualTo("PAIRING_EXPIRED");
    }

    @Test
    void aCodeIsSingleUse() throws Exception {
        JsonNode c = create(shini.cashierToken());
        assertThat(pair(phone, c.get("qrCode").asText()).status()).isEqualTo(200);
        String phone2 = login(shini.cashierUsername(), CASHIER_PASSWORD);
        Res r = pair(phone2, c.get("qrCode").asText());
        assertThat(r.status()).isEqualTo(409);
        assertThat(r.code()).isEqualTo("PAIRING_USED");
    }

    @Test
    void malformedAndProductBarcodesAreNotPairingCodes() throws Exception {
        assertThat(pair(phone, "4006381333931").status()).isEqualTo(400);
        assertThat(pair(phone, "CLIXSELL-PAIR:1:short:x").status()).isEqualTo(400);
        assertThat(pair(phone, "").status()).isEqualTo(400);
        assertThat(call(phone, post("/api/pos-link/pair"), "{}").status()).isEqualTo(400);
        // an unknown (well-formed) id
        assertThat(pair(phone, PosLinkService.QR_PREFIX + "AAAAAAAAAAAAAAAAAAAAAA:BBBBBBBBBBBBBBBBBBBBBB").code())
                .isEqualTo("PAIRING_NOT_FOUND");
    }

    @Test
    void anotherStoreCannotPairOrReachTheLink() throws Exception {
        JsonNode c = create(shini.cashierToken());
        String id = c.get("pairingId").asText();
        Res r = pair(neshan.cashierToken(), c.get("qrCode").asText());
        assertThat(r.status()).isEqualTo(404);
        assertThat(r.code()).isEqualTo("PAIRING_NOT_FOUND");
        // the wrong-store attempt does not count against the real phone
        assertThat(pair(phone, c.get("qrCode").asText()).status()).isEqualTo(200);
        poll(shini.cashierToken(), id, CART_A, true);
        assertThat(phoneState(neshan.cashierToken(), id).code()).isEqualTo("PAIRING_NOT_FOUND");
        assertThat(send(neshan.cashierToken(), id, item(1), CART_A, milk, null, 1).code()).isEqualTo("PAIRING_NOT_FOUND");
        assertThat(poll(neshan.cashierToken(), id, CART_A, true).code()).isEqualTo("PAIRING_NOT_FOUND");
        assertThat(call(neshan.adminToken(), delete("/api/pos-link/pairings/" + id), null).code())
                .isEqualTo("PAIRING_NOT_FOUND");
    }

    @Test
    void aDifferentAccountOfTheSameStoreIsRefusedWhileThatOptionIsDisabled() throws Exception {
        JsonNode c = create(shini.cashierToken());
        Res r = pair(shini.adminToken(), c.get("qrCode").asText());
        assertThat(r.status()).isEqualTo(409);
        assertThat(r.code()).isEqualTo("DIFFERENT_ACCOUNT");
        assertThat(PosLinkService.ALLOW_OTHER_ACCOUNT).isFalse();
    }

    @Test
    void theDesktopSessionCannotPairWithItself() throws Exception {
        JsonNode c = create(shini.cashierToken());
        assertThat(pair(shini.cashierToken(), c.get("qrCode").asText()).code()).isEqualTo("SAME_SESSION");
    }

    @Test
    void systemAdminAndAnonymousCallersAreRefused() throws Exception {
        String sys = sysadminToken();
        assertThat(call(sys, post("/api/pos-link/pairings"), null).status()).isEqualTo(403);
        assertThat(call(sys, post("/api/pos-link/pair"), "{\"code\":\"x\"}").status()).isEqualTo(403);
        assertThat(call(null, post("/api/pos-link/pairings"), null).status()).isIn(401, 403);
        assertThat(call(null, get("/api/pos-link/phone/state").param("pairingId", "x"), null).status()).isIn(401, 403);
    }

    @Test
    void onlyTheTwoPairedSessionsCanUseTheLink() throws Exception {
        String id = linked();
        String other = login(shini.cashierUsername(), CASHIER_PASSWORD);
        assertThat(phoneState(other, id).code()).isEqualTo("NOT_LINK_MEMBER");
        assertThat(send(other, id, item(1), CART_A, milk, null, 1).code()).isEqualTo("NOT_LINK_MEMBER");
        assertThat(poll(other, id, CART_A, true).code()).isEqualTo("NOT_LINK_MEMBER");
        // the phone cannot act as the desktop
        assertThat(poll(phone, id, CART_A, true).code()).isEqualTo("NOT_LINK_MEMBER");
    }

    @Test
    void eitherSideCanDisconnect() throws Exception {
        String id = linked();
        assertThat(call(phone, delete("/api/pos-link/pairings/" + id), null).status()).isEqualTo(204);
        Res p = poll(shini.cashierToken(), id, CART_A, true);
        assertThat(p.body().get("state").asText()).isEqualTo("CLOSED");
        assertThat(p.body().get("closeReason").asText()).isEqualTo("PHONE_DISCONNECTED");

        String id2 = linked();
        assertThat(call(shini.cashierToken(), delete("/api/pos-link/pairings/" + id2), null).status()).isEqualTo(204);
        assertThat(phoneState(phone, id2).code()).isEqualTo("LINK_CLOSED");
    }

    @Test
    void logoutOfEitherSideEndsTheLinkAtOnce() throws Exception {
        String id = linked();
        call(phone, post("/api/auth/logout"), null);
        Res p = poll(shini.cashierToken(), id, CART_A, true);
        assertThat(p.body().get("state").asText()).isEqualTo("CLOSED");
        assertThat(p.body().get("closeReason").asText()).isEqualTo("LOGGED_OUT");

        phone = login(shini.cashierUsername(), CASHIER_PASSWORD);
        String id2 = linked();
        call(shini.cashierToken(), post("/api/auth/logout"), null);
        assertThat(phoneState(phone, id2).code()).isEqualTo("LINK_CLOSED");
        assertThat(send(phone, id2, item(1), CART_A, milk, null, 1).code()).isEqualTo("LINK_CLOSED");
    }

    @Test
    void anEndedSessionOfTheOtherSideEndsTheLink() throws Exception {
        String id = linked();
        // the desktop's session is gone (expired, or ended by a password change)
        db.update("DELETE FROM user_sessions WHERE token_hash = ?",
                com.clixsell.pos.auth.AuthService.sessionKey(shini.cashierToken()));
        Res r = phoneState(phone, id);
        assertThat(r.code()).isEqualTo("LINK_CLOSED");
        assertThat(r.body().get("message").asText()).contains("SESSION_ENDED");
    }

    @Test
    void aNewPairingOfTheSameDesktopReplacesTheOldOne() throws Exception {
        String id = linked();
        create(shini.cashierToken());
        assertThat(phoneState(phone, id).code()).isEqualTo("LINK_CLOSED");
    }

    // ── transfer ─────────────────────────────────────────────────────────────

    @Test
    void aConfirmedProductReachesTheOpenInvoiceAndThePhoneGetsTheResult() throws Exception {
        String id = linked();
        Res s = send(phone, id, item(1), CART_A, milk, null, 2);
        assertThat(s.status()).isEqualTo(200);
        assertThat(s.body().get("status").asText()).isEqualTo("QUEUED");

        Res p = poll(shini.cashierToken(), id, CART_A, true);
        JsonNode items = p.body().get("items");
        assertThat(items).hasSize(1);
        assertThat(items.get(0).get("productId").asLong()).isEqualTo(milk);
        assertThat(items.get(0).get("quantity").asInt()).isEqualTo(2);
        assertThat(items.get(0).get("cartId").asText()).isEqualTo(CART_A);
        assertThat(status(phone, id, item(1)).body().get("status").asText()).isEqualTo("DELIVERING");

        assertThat(ack(shini.cashierToken(), id, item(1), "ADDED").status()).isEqualTo(204);
        JsonNode done = status(phone, id, item(1)).body();
        assertThat(done.get("status").asText()).isEqualTo("DONE");
        assertThat(done.get("outcome").asText()).isEqualTo("ADDED");
        // finished items are not delivered again
        assertThat(poll(shini.cashierToken(), id, CART_A, true).body().get("items")).isEmpty();
    }

    @Test
    void sendingTheSameItemAgainNeverCreatesASecondItem() throws Exception {
        String id = linked();
        send(phone, id, item(1), CART_A, milk, null, 1);
        Res again = send(phone, id, item(1), CART_A, milk, null, 1);
        assertThat(again.status()).isEqualTo(200);
        assertThat(poll(shini.cashierToken(), id, CART_A, true).body().get("items")).hasSize(1);
        // the same id for different content is refused
        assertThat(send(phone, id, item(1), CART_A, milk, null, 3).code()).isEqualTo("ITEM_ID_REUSED");
        // after the result, a resend returns the finished result
        ack(shini.cashierToken(), id, item(1), "ADDED");
        JsonNode r = send(phone, id, item(1), CART_A, milk, null, 1).body();
        assertThat(r.get("outcome").asText()).isEqualTo("ADDED");
        assertThat(poll(shini.cashierToken(), id, CART_A, true).body().get("items")).isEmpty();
    }

    @Test
    void aLostAcknowledgementIsRedeliveredWithTheSameIdAndReportedUnconfirmedMeanwhile() throws Exception {
        String id = linked();
        send(phone, id, item(1), CART_A, milk, null, 1);
        JsonNode first = poll(shini.cashierToken(), id, CART_A, true).body().get("items");
        // the desktop added it but the ack was lost: the next poll delivers the SAME client id again
        JsonNode second = poll(shini.cashierToken(), id, CART_A, true).body().get("items");
        assertThat(second).hasSize(1);
        assertThat(second.get(0).get("clientItemId").asText()).isEqualTo(first.get(0).get("clientItemId").asText());
        clock.advance(Duration.ofSeconds(31));
        poll(shini.cashierToken(), id, CART_A, true);
        assertThat(status(phone, id, item(1)).body().get("status").asText()).isEqualTo("UNCONFIRMED");
        // the late acknowledgement still settles it
        ack(shini.cashierToken(), id, item(1), "ADDED");
        assertThat(status(phone, id, item(1)).body().get("outcome").asText()).isEqualTo("ADDED");
    }

    @Test
    void anItemForAnotherInvoiceIsRefusedNeverRedirected() throws Exception {
        String id = linked();
        Res r = send(phone, id, item(1), CART_B, milk, null, 1);
        assertThat(r.status()).isEqualTo(409);
        assertThat(r.code()).isEqualTo("STALE_CART");
        assertThat(poll(shini.cashierToken(), id, CART_A, true).body().get("items")).isEmpty();
    }

    @Test
    void anItemQueuedBeforeTheInvoiceChangedIsRefusedAsStale() throws Exception {
        String id = linked();
        send(phone, id, item(1), CART_A, milk, null, 1);
        // the desktop completed / cancelled / suspended the invoice: a new invoice id
        Res p = poll(shini.cashierToken(), id, CART_B, true);
        assertThat(p.body().get("items")).isEmpty();
        JsonNode s = status(phone, id, item(1)).body();
        assertThat(s.get("status").asText()).isEqualTo("DONE");
        assertThat(s.get("outcome").asText()).isEqualTo("STALE_CART");
        // and the new invoice is not touched later either
        assertThat(poll(shini.cashierToken(), id, CART_B, true).body().get("items")).isEmpty();
    }

    @Test
    void anItemDeliveredBeforeTheInvoiceChangedIsNeverReportedStaleOrRedelivered() throws Exception {
        String id = linked();
        send(phone, id, item(1), CART_A, milk, null, 1);
        assertThat(poll(shini.cashierToken(), id, CART_A, true).body().get("items")).hasSize(1);
        // the desktop added it, its ack is not through yet, and the sale was completed (new invoice)
        assertThat(poll(shini.cashierToken(), id, CART_B, true).body().get("items")).isEmpty();
        assertThat(status(phone, id, item(1)).body().get("status").asText()).isEqualTo("DELIVERING");
        // the desktop's retried acknowledgement settles it with the real outcome
        ack(shini.cashierToken(), id, item(1), "ADDED");
        assertThat(status(phone, id, item(1)).body().get("outcome").asText()).isEqualTo("ADDED");
    }

    @Test
    void nothingIsAcceptedWhileTheDesktopTakesAPayment() throws Exception {
        String id = linked();
        send(phone, id, item(1), CART_A, milk, null, 1);
        // payment started before the desktop fetched the item
        Res p = poll(shini.cashierToken(), id, CART_A, false);
        assertThat(p.body().get("items")).isEmpty();
        assertThat(status(phone, id, item(1)).body().get("outcome").asText()).isEqualTo("CART_BUSY");
        Res r = send(phone, id, item(2), CART_A, milk, null, 1);
        assertThat(r.code()).isEqualTo("CART_BUSY");
        assertThat(phoneState(phone, id).body().get("accepting").asBoolean()).isFalse();
    }

    @Test
    void invalidQuantitiesAndForeignProductsAreRefused() throws Exception {
        String id = linked();
        assertThat(send(phone, id, item(1), CART_A, milk, null, 0).status()).isEqualTo(400);
        assertThat(send(phone, id, item(2), CART_A, milk, null, -1).status()).isEqualTo(400);
        assertThat(send(phone, id, item(3), CART_A, milk, null, 100).status()).isEqualTo(400);
        assertThat(send(phone, id, "bad id!", CART_A, milk, null, 1).status()).isEqualTo(400);
        long foreign = createProduct(neshan.adminToken(), "Neshan Bread", "4006381333948", 3.0, 4);
        Res r = send(phone, id, item(4), CART_A, foreign, null, 1);
        assertThat(r.status()).isEqualTo(404);
        assertThat(r.code()).isEqualTo("PRODUCT_NOT_FOUND");
        long empty = createProduct(shini.adminToken(), "Empty Shelf", "4006381333955", 3.0, 0);
        assertThat(send(phone, id, item(5), CART_A, empty, null, 1).code()).isEqualTo("OUT_OF_STOCK");
        assertThat(poll(shini.cashierToken(), id, CART_A, true).body().get("items")).isEmpty();
    }

    @Test
    void aPackageMustBeAnActivePackageOfThatProduct() throws Exception {
        String id = linked();
        long bread = createProduct(shini.adminToken(), "Bread", "4006381333962", 4.0, 50);
        Res pk = call(shini.adminToken(), post("/api/products/" + milk + "/packages"),
                "{\"name\":\"Pack 6\",\"unitsPerPackage\":6,\"price\":30}");
        long pack = pk.body().get("packageId").asLong();
        assertThat(send(phone, id, item(1), CART_A, bread, pack, 1).code()).isEqualTo("PACKAGE_INVALID");
        Res ok = send(phone, id, item(2), CART_A, milk, pack, 1);
        assertThat(ok.status()).isEqualTo(200);
        JsonNode delivered = poll(shini.cashierToken(), id, CART_A, true).body().get("items");
        assertThat(delivered.get(0).get("packageId").asLong()).isEqualTo(pack);
    }

    @Test
    void aSilentDesktopIsReportedOfflineAndRefusesItems() throws Exception {
        String id = linked();
        clock.advance(Duration.ofSeconds(25));
        assertThat(phoneState(phone, id).body().get("desktopOnline").asBoolean()).isFalse();
        assertThat(send(phone, id, item(1), CART_A, milk, null, 1).code()).isEqualTo("DESKTOP_OFFLINE");
        clock.advance(Duration.ofMinutes(6));
        assertThat(phoneState(phone, id).code()).isEqualTo("LINK_CLOSED");
    }

    @Test
    void theQueueOfOneLinkIsBounded() throws Exception {
        String id = linked();
        for (int i = 0; i < PosLinkService.MAX_PENDING_PER_LINK; i++) {
            assertThat(send(phone, id, item(i), CART_A, milk, null, 1).status()).isEqualTo(200);
        }
        assertThat(send(phone, id, item(99), CART_A, milk, null, 1).code()).isEqualTo("QUEUE_FULL");
    }

    @Test
    void openLinksPerAccountAreBoundedAndMemoryIsCleanedUp() throws Exception {
        for (int i = 0; i < PosLinkService.MAX_OPEN_PER_USER; i++) {
            create(login(shini.cashierUsername(), CASHIER_PASSWORD));
        }
        Res r = call(login(shini.cashierUsername(), CASHIER_PASSWORD), post("/api/pos-link/pairings"), null);
        assertThat(r.code()).isEqualTo("TOO_MANY_LINKS");
        assertThat(service.size()).isEqualTo(PosLinkService.MAX_OPEN_PER_USER);
        clock.advance(PosLinkService.PAIRING_TTL.plus(PosLinkService.KEEP_CLOSED).plusSeconds(2));
        service.cleanupNow();
        assertThat(service.size()).isZero();
    }

    @Test
    void concurrentResendsOfOneItemGiveExactlyOneQueuedItem() throws Exception {
        String id = linked();
        ExecutorService pool = Executors.newFixedThreadPool(8);
        try {
            List<Callable<Integer>> jobs = new ArrayList<>();
            for (int i = 0; i < 16; i++) jobs.add(() -> send(phone, id, item(7), CART_A, milk, null, 1).status());
            for (Future<Integer> f : pool.invokeAll(jobs)) assertThat(f.get()).isEqualTo(200);
        } finally {
            pool.shutdown();
        }
        assertThat(poll(shini.cashierToken(), id, CART_A, true).body().get("items")).hasSize(1);
    }

    @Test
    void concurrentPollsAndAcksSettleEachItemOnce() throws Exception {
        String id = linked();
        for (int i = 0; i < 5; i++) send(phone, id, item(i), CART_A, milk, null, 1);
        ExecutorService pool = Executors.newFixedThreadPool(6);
        try {
            List<Callable<Integer>> jobs = new ArrayList<>();
            for (int i = 0; i < 6; i++) jobs.add(() -> poll(shini.cashierToken(), id, CART_A, true).status());
            for (int i = 0; i < 5; i++) {
                int n = i;
                jobs.add(() -> ack(shini.cashierToken(), id, item(n), "ADDED").status());
            }
            for (Future<Integer> f : pool.invokeAll(jobs)) assertThat(f.get()).isIn(200, 204);
        } finally {
            pool.shutdown();
        }
        // Items acked before they were ever delivered are ignored (not settled) and delivered later.
        poll(shini.cashierToken(), id, CART_A, true);
        for (int i = 0; i < 5; i++) ack(shini.cashierToken(), id, item(i), "ADDED");
        for (int i = 0; i < 5; i++) {
            assertThat(status(phone, id, item(i)).body().get("outcome").asText()).isEqualTo("ADDED");
        }
        assertThat(poll(shini.cashierToken(), id, CART_A, true).body().get("items")).isEmpty();
    }

    @Test
    void afterARestartTheLinkIsGoneAndThePhoneMustPairAgain() throws Exception {
        String id = linked();
        service.clearForTests(); // what a backend restart does to the in-memory links
        assertThat(phoneState(phone, id).code()).isEqualTo("PAIRING_NOT_FOUND");
        assertThat(send(phone, id, item(1), CART_A, milk, null, 1).code()).isEqualTo("PAIRING_NOT_FOUND");
        assertThat(poll(shini.cashierToken(), id, CART_A, true).code()).isEqualTo("PAIRING_NOT_FOUND");
    }

    @Test
    void theCostPriceAndLoginTokensNeverAppearInLinkAnswers() throws Exception {
        String id = linked();
        Res s = send(phone, id, item(1), CART_A, milk, null, 1);
        Res p = poll(shini.cashierToken(), id, CART_A, true);
        Res st = phoneState(phone, id);
        for (Res r : List.of(s, p, st)) {
            assertThat(r.body().toString()).doesNotContain("cost").doesNotContain(phone)
                    .doesNotContain(shini.cashierToken());
        }
    }

    /** A clock the tests move forward. */

    // ── disabled accounts and invalid sessions (graduation Android finalization) ──

    @Test
    void aDisabledCashierCanNeitherPairNorUseAnExistingLinkAndItsCartIsNotTouched() throws Exception {
        String id = linked();
        long cashierId = db.queryForObject("select user_id from users where username = ?", Long.class,
                shini.cashierUsername());
        Res off = call(shini.adminToken(), put("/api/store/cashiers/" + cashierId + "/status"), "{\"status\":\"INACTIVE\"}");
        assertThat(off.status()).isEqualTo(200);
        // both sessions of the disabled cashier are refused at authentication
        assertThat(send(phone, id, item(1), CART_A, milk, null, 1).status()).isEqualTo(401);
        assertThat(phoneState(phone, id).status()).isEqualTo(401);
        assertThat(poll(shini.cashierToken(), id, CART_A, true).status()).isEqualTo(401);
        assertThat(call(phone, post("/api/pos-link/pairings"), null).status()).isEqualTo(401);
    }

    @Test
    void aMissingOrForgedTokenIsRefusedOnEveryLinkEndpoint() throws Exception {
        String id = linked();
        for (String token : new String[]{null, "not-a-real-token", phone + "x"}) {
            assertThat(send(token, id, item(1), CART_A, milk, null, 1).status()).isIn(401, 403);
            assertThat(phoneState(token, id).status()).isIn(401, 403);
            assertThat(poll(token, id, CART_A, true).status()).isIn(401, 403);
            assertThat(pair(token, "CLIXSELL-PAIR:1:" + id + ":xxxxxxxxxxxxxxxxxxxxxx").status()).isIn(401, 403);
        }
        // the real link is unaffected
        assertThat(phoneState(phone, id).status()).isEqualTo(200);
    }

    @Test
    void aStoreAdminCanPairWithTheirOwnDesktopButNotWithTheCashiers() throws Exception {
        JsonNode c = create(shini.adminToken());
        String adminPhone = login(shini.adminUsername(), STORE_ADMIN_PASSWORD);
        poll(shini.adminToken(), c.get("pairingId").asText(), CART_A, true);
        assertThat(pair(adminPhone, c.get("qrCode").asText()).status()).isEqualTo(200);
        JsonNode cashierQr = create(shini.cashierToken());
        assertThat(pair(adminPhone, cashierQr.get("qrCode").asText()).code()).isEqualTo("DIFFERENT_ACCOUNT");
    }

    static final class MutableClock extends Clock {
        private Instant now = Instant.now();

        void advance(Duration d) {
            now = now.plus(d);
        }

        @Override
        public ZoneId getZone() {
            return ZoneId.of("UTC");
        }

        @Override
        public Clock withZone(ZoneId zone) {
            return this;
        }

        @Override
        public Instant instant() {
            return now;
        }
    }
}
