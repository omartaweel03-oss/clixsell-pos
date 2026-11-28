package com.clixsell.pos.sale;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Offline & Sync M1: a checkout completes at most once per clientRequestId. A retry of an uncertain
 * checkout (the response was lost after the sale was committed) gets the SAME sale back — no second
 * invoice, payment, receipt, cheque, stock deduction or drawer cash — and the id with other sale data
 * is refused. Without an id the API behaves exactly as before.
 */
class IdempotentCheckoutApiTest extends ApiTestBase {

    private StoreSetup shop;
    private StoreSetup other;
    private long water; // 10.00, tax 0
    private long oil;   // 19.97

    @BeforeEach
    void setUp() throws Exception {
        shop = setupStore("Idem Store", "idem");
        other = setupStore("Idem Other", "idemother");
        as(shop.adminToken(), put("/api/store/settings"), "{\"taxRate\":0}").andExpect(status().isOk());
        as(other.adminToken(), put("/api/store/settings"), "{\"taxRate\":0}").andExpect(status().isOk());
        water = createProduct(shop.adminToken(), "Water", "4006381333931", 10.00, 200);
        oil = createProduct(shop.adminToken(), "Olive Oil", "4006381333948", 19.97, 50);
    }

    private ResultActions as(String token, MockHttpServletRequestBuilder r, String body) throws Exception {
        if (body != null) r = r.contentType(MediaType.APPLICATION_JSON).content(body);
        return mvc.perform(r.header("Authorization", bearer(token)));
    }

    private static String sale(String key, String lines, String method, String extra) {
        return "{\"items\":[" + lines + "],\"paymentMethod\":\"" + method + "\""
                + (key == null ? "" : ",\"clientRequestId\":\"" + key + "\"") + (extra == null ? "" : "," + extra) + "}";
    }

    private static String line(long productId, int qty) {
        return "{\"productId\":" + productId + ",\"quantity\":" + qty + "}";
    }

    private ResultActions sell(String token, String body) throws Exception {
        return as(token, post("/api/sales"), body);
    }

    private long n(String sql, Object... args) {
        return db.queryForObject(sql, Long.class, args);
    }

    private int stock(long productId) {
        return db.queryForObject("SELECT quantity FROM products WHERE product_id = ?", Integer.class, productId);
    }

    /** sales, sale_items, payments, receipts, cheques, cash_movements, activity_log of the whole database. */
    private List<Long> footprint() {
        List<Long> f = new ArrayList<>();
        for (String t : List.of("sales", "sale_items", "payments", "receipts", "cheques", "cash_movements", "activity_log")) {
            f.add(n("SELECT COUNT(*) FROM " + t));
        }
        return f;
    }

    @Test
    void identicalRetry_returnsTheSameSale_200_andNothingIsSoldPaidOrDeductedTwice() throws Exception {
        String body = sale("chk-0001-retry", line(water, 2) + "," + line(oil, 1), "CASH",
                "\"cashReceived\":50,\"discountType\":\"AMOUNT\",\"discountValue\":1.97");
        MvcResult first = sell(shop.cashierToken(), body).andExpect(status().isCreated())
                .andExpect(header().doesNotExist("Idempotent-Replay"))
                .andExpect(jsonPath("$.total").value(38.0)).andExpect(jsonPath("$.changeDue").value(12.0)).andReturn();
        long id = jsonLong(first, "saleId");
        String invoice = jsonString(first, "invoiceNumber");
        List<Long> after = footprint();
        int w = stock(water), o = stock(oil);

        for (int i = 0; i < 3; i++) {
            sell(shop.cashierToken(), body).andExpect(status().isOk())
                    .andExpect(header().string("Idempotent-Replay", "true"))
                    .andExpect(jsonPath("$.saleId").value(id))
                    .andExpect(jsonPath("$.invoiceNumber").value(invoice))
                    .andExpect(jsonPath("$.total").value(38.0))
                    .andExpect(jsonPath("$.cashReceived").value(50.0))
                    .andExpect(jsonPath("$.changeDue").value(12.0));
        }
        assertThat(footprint()).as("no new sale, line, payment, receipt or activity record").isEqualTo(after);
        assertThat(stock(water)).isEqualTo(w).isEqualTo(198);
        assertThat(stock(oil)).isEqualTo(o).isEqualTo(49);
        assertThat(n("SELECT COUNT(*) FROM sales WHERE client_request_id = 'chk-0001-retry'")).isEqualTo(1);
        // the same lines in another order, or split, are the same sale
        sell(shop.cashierToken(), sale("chk-0001-retry", line(oil, 1) + "," + line(water, 1) + "," + line(water, 1), "CASH",
                "\"discountType\":\"AMOUNT\",\"discountValue\":1.97")).andExpect(status().isOk())
                .andExpect(jsonPath("$.saleId").value(id));
    }

    @Test
    void theSameIdWithOtherSaleData_isRefused_409_andChangesNothing() throws Exception {
        String key = "chk-0002-other";
        long id = jsonLong(sell(shop.cashierToken(), sale(key, line(water, 2), "CASH", null))
                .andExpect(status().isCreated()).andReturn(), "saleId");
        List<Long> after = footprint();
        int w = stock(water);
        for (String different : List.of(
                sale(key, line(water, 3), "CASH", null),                                  // quantity
                sale(key, line(oil, 2), "CASH", null),                                    // product
                sale(key, line(water, 2), "CARD", null),                                  // payment method
                sale(key, line(water, 2), "CASH", "\"discountType\":\"PERCENT\",\"discountValue\":10"), // discount
                sale(key, line(water, 2), "CASH", "\"saleId\":" + (id + 1000)))) {        // another invoice
            sell(shop.cashierToken(), different).andExpect(status().isConflict())
                    .andExpect(jsonPath("$.code").value("REQUEST_KEY_USED"));
        }
        assertThat(footprint()).isEqualTo(after);
        assertThat(stock(water)).isEqualTo(w);
    }

    @Test
    void withoutAnId_theBehaviourIsUnchanged_twoRequestsAreTwoSales() throws Exception {
        sell(shop.cashierToken(), sale(null, line(water, 1), "CASH", null)).andExpect(status().isCreated());
        sell(shop.cashierToken(), sale(null, line(water, 1), "CASH", null)).andExpect(status().isCreated());
        assertThat(n("SELECT COUNT(*) FROM sales WHERE status = 'COMPLETED'")).isEqualTo(2);
        assertThat(n("SELECT COUNT(*) FROM sales WHERE client_request_id IS NOT NULL")).isZero();
        assertThat(stock(water)).isEqualTo(198);
    }

    @Test
    void aBadId_isRefused_beforeAnythingChanges() throws Exception {
        List<Long> before = footprint();
        for (String bad : List.of("short", "has space 123", "x".repeat(101), "semi;colon12")) {
            sell(shop.cashierToken(), sale(bad, line(water, 1), "CASH", null)).andExpect(status().isBadRequest())
                    .andExpect(jsonPath("$.fieldErrors.clientRequestId").exists());
        }
        assertThat(footprint()).isEqualTo(before);
    }

    @Test
    void simultaneousRequestsWithOneId_completeExactlyOneSale() throws Exception {
        String body = sale("chk-0003-race", line(water, 1), "CASH", null);
        ExecutorService pool = Executors.newFixedThreadPool(8);
        CountDownLatch start = new CountDownLatch(1);
        List<Future<MvcResult>> fs = new ArrayList<>();
        try {
            for (int i = 0; i < 8; i++) {
                fs.add(pool.submit((Callable<MvcResult>) () -> {
                    start.await();
                    return sell(shop.cashierToken(), body).andReturn();
                }));
            }
            start.countDown();
            List<Integer> codes = new ArrayList<>();
            List<Long> ids = new ArrayList<>();
            for (Future<MvcResult> f : fs) {
                MvcResult r = f.get();
                codes.add(r.getResponse().getStatus());
                ids.add(jsonLong(r, "saleId"));
            }
            assertThat(codes).containsOnly(200, 201);
            assertThat(codes.stream().filter(c -> c == 201).count()).as("exactly one request completed the sale").isEqualTo(1);
            assertThat(ids.stream().distinct().count()).as("everyone got the same sale").isEqualTo(1);
        } finally {
            pool.shutdownNow();
        }
        assertThat(n("SELECT COUNT(*) FROM sales WHERE status = 'COMPLETED'")).isEqualTo(1);
        assertThat(n("SELECT COUNT(*) FROM payments")).isEqualTo(1);
        assertThat(stock(water)).isEqualTo(199);
    }

    @Test
    void twoStoresMayUseTheSameId_eachGetsItsOwnSale_neverTheOtherStores() throws Exception {
        long otherWater = createProduct(other.adminToken(), "Water", "4006381333931", 10.00, 20);
        String key = "chk-0004-shared";
        long a = jsonLong(sell(shop.cashierToken(), sale(key, line(water, 1), "CASH", null))
                .andExpect(status().isCreated()).andReturn(), "saleId");
        // the other store: its own first sale with this id (201), not store A's sale
        long b = jsonLong(sell(other.cashierToken(), sale(key, line(otherWater, 1), "CASH", null))
                .andExpect(status().isCreated()).andReturn(), "saleId");
        assertThat(b).isNotEqualTo(a);
        sell(other.cashierToken(), sale(key, line(otherWater, 1), "CASH", null)).andExpect(status().isOk())
                .andExpect(jsonPath("$.saleId").value(b));
        // store A's lines sent by store B are store B's id with other data: refused, nothing of A is shown
        sell(other.cashierToken(), sale(key, line(water, 1), "CASH", null)).andExpect(status().isConflict())
                .andExpect(jsonPath("$.code").value("REQUEST_KEY_USED"));
        assertThat(n("SELECT store_id FROM sales WHERE sale_id = ?", a)).isEqualTo(shop.storeId());
        assertThat(n("SELECT store_id FROM sales WHERE sale_id = ?", b)).isEqualTo(other.storeId());
        assertThat(stock(water)).isEqualTo(199);
        assertThat(stock(otherWater)).isEqualTo(19);
    }

    @Test
    void chequeSaleRetry_oneCheque_onePayment_otherChequeNumberRefused() throws Exception {
        String chq = "\"cheque\":{\"number\":\"CHQ-777\",\"bank\":\"Test Bank\",\"dueDate\":\"" + LocalDate.now().plusDays(5) + "\"}";
        String body = sale("chk-0005-cheque", line(water, 3), "CHEQUE", chq);
        long id = jsonLong(sell(shop.cashierToken(), body).andExpect(status().isCreated()).andReturn(), "saleId");
        sell(shop.cashierToken(), body).andExpect(status().isOk()).andExpect(jsonPath("$.saleId").value(id));
        assertThat(n("SELECT COUNT(*) FROM cheques")).isEqualTo(1);
        assertThat(n("SELECT COUNT(*) FROM payments WHERE sale_id = ?", id)).isEqualTo(1);
        String otherCheque = chq.replace("CHQ-777", "CHQ-778");
        sell(shop.cashierToken(), sale("chk-0005-cheque", line(water, 3), "CHEQUE", otherCheque))
                .andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("REQUEST_KEY_USED"));
        assertThat(n("SELECT COUNT(*) FROM cheques")).isEqualTo(1);
        assertThat(stock(water)).isEqualTo(197);
    }

    @Test
    void resumedSuspendedInvoice_retryReturnsTheCompletedSale_insteadOfNoLongerSuspended() throws Exception {
        long suspended = jsonLong(as(shop.cashierToken(), post("/api/sales/suspended"),
                "{\"items\":[" + line(oil, 2) + "]}").andExpect(status().isCreated()).andReturn(), "saleId");
        String body = "{\"saleId\":" + suspended + ",\"items\":[" + line(oil, 2) + "],\"paymentMethod\":\"CARD\","
                + "\"clientRequestId\":\"chk-0006-resumed\"}";
        sell(shop.cashierToken(), body).andExpect(status().isCreated()).andExpect(jsonPath("$.saleId").value(suspended));
        sell(shop.cashierToken(), body).andExpect(status().isOk()).andExpect(jsonPath("$.saleId").value(suspended))
                .andExpect(jsonPath("$.status").value("COMPLETED"));
        assertThat(n("SELECT COUNT(*) FROM payments WHERE sale_id = ?", suspended)).isEqualTo(1);
        assertThat(stock(oil)).isEqualTo(48);
    }

    @Test
    void cartonRetry_deductsTheBaseUnitsOnce() throws Exception {
        long carton = jsonLong(as(shop.adminToken(), post("/api/products/" + water + "/packages"),
                "{\"name\":\"Carton 24\",\"unitsPerPackage\":24,\"price\":200,\"barcode\":\"7290000000244\"}")
                .andExpect(status().isCreated()).andReturn(), "packageId");
        String body = sale("chk-0007-carton", "{\"productId\":" + water + ",\"quantity\":1,\"packageId\":" + carton + "}",
                "CARD", null);
        sell(shop.cashierToken(), body).andExpect(status().isCreated());
        sell(shop.cashierToken(), body).andExpect(status().isOk());
        assertThat(stock(water)).isEqualTo(176);
        // pieces instead of the carton are another sale
        sell(shop.cashierToken(), sale("chk-0007-carton", line(water, 1), "CARD", null)).andExpect(status().isConflict());
    }

    @Test
    void cashRoundingAndTheDrawer_countedOnce() throws Exception {
        as(shop.adminToken(), put("/api/store/settings"), "{\"cashRoundingMinor\":10}").andExpect(status().isOk());
        openCashShifts(shop);
        String body = sale("chk-0008-round", line(oil, 1), "CASH", "\"cashReceived\":50");
        sell(shop.cashierToken(), body).andExpect(status().isCreated()).andExpect(jsonPath("$.amountDue").value(20.0))
                .andExpect(jsonPath("$.changeDue").value(30.0));
        sell(shop.cashierToken(), body).andExpect(status().isOk()).andExpect(jsonPath("$.amountDue").value(20.0))
                .andExpect(jsonPath("$.changeDue").value(30.0));
        // the drawer: opening 1000 + one rounded cash sale of 20.00
        as(shop.cashierToken(), get("/api/shifts/current"), null).andExpect(jsonPath("$.shift.expectedCash").value(1020.0));
        assertThat(n("SELECT COUNT(*) FROM sales WHERE status = 'COMPLETED'")).isEqualTo(1);
    }

    @Test
    void aRefusedCheckout_doesNotUseTheId_theCorrectedRetryCompletesOnce() throws Exception {
        String key = "chk-0009-fix";
        sell(shop.cashierToken(), sale(key, line(water, 1), "CASH", "\"cashReceived\":5")).andExpect(status().isBadRequest());
        assertThat(n("SELECT COUNT(*) FROM sales WHERE client_request_id = ?", key)).isZero();
        sell(shop.cashierToken(), sale(key, line(water, 1), "CASH", "\"cashReceived\":20")).andExpect(status().isCreated());
        sell(shop.cashierToken(), sale(key, line(water, 1), "CASH", "\"cashReceived\":20")).andExpect(status().isOk());
        // a replay still checks the amount handed over against what is due
        sell(shop.cashierToken(), sale(key, line(water, 1), "CASH", "\"cashReceived\":5")).andExpect(status().isBadRequest());
        assertThat(stock(water)).isEqualTo(199);
    }

    @Test
    void aReplayNeedsAValidLogin() throws Exception {
        String body = sale("chk-0010-login", line(water, 1), "CASH", null);
        sell(shop.cashierToken(), body).andExpect(status().isCreated());
        mvc.perform(post("/api/sales").contentType(MediaType.APPLICATION_JSON).content(body))
                .andExpect(status().isUnauthorized());
    }

    @Test
    void health_needsNoLogin_andRevealsOnlyTheStatus() throws Exception {
        mvc.perform(get("/api/health")).andExpect(status().isOk())
                .andExpect(jsonPath("$.status").value("UP"))
                .andExpect(jsonPath("$.length()").value(1));
    }

    // ── the cash amount handed over (not stored): a replay applies the first checkout's rules ──

    @Test
    void cashTendered_replayWithAnotherAmount_changeFollowsThatAmount_paymentStockAndDrawerUntouched() throws Exception {
        as(shop.adminToken(), put("/api/store/settings"), "{\"cashRoundingMinor\":10}").andExpect(status().isOk());
        openCashShifts(shop);
        String key = "chk-0011-tender";
        long id = jsonLong(sell(shop.cashierToken(), sale(key, line(oil, 1), "CASH", "\"cashReceived\":50"))
                .andExpect(status().isCreated()).andExpect(jsonPath("$.amountDue").value(20.0))
                .andExpect(jsonPath("$.changeDue").value(30.0)).andReturn(), "saleId");
        List<Long> after = footprint();
        // the store changes its rounding step afterwards: the replay still uses the amount due AS RECORDED
        as(shop.adminToken(), put("/api/store/settings"), "{\"cashRoundingMinor\":50}").andExpect(status().isOk());
        sell(shop.cashierToken(), sale(key, line(oil, 1), "CASH", "\"cashReceived\":100")).andExpect(status().isOk())
                .andExpect(jsonPath("$.saleId").value(id))
                .andExpect(jsonPath("$.amountDue").value(20.0))
                .andExpect(jsonPath("$.cashReceived").value(100.0))
                .andExpect(jsonPath("$.changeDue").value(80.0));
        // without an amount: the sale, without any cash figures
        sell(shop.cashierToken(), sale(key, line(oil, 1), "CASH", null)).andExpect(status().isOk())
                .andExpect(jsonPath("$.cashReceived").doesNotExist()).andExpect(jsonPath("$.changeDue").doesNotExist());
        assertThat(footprint()).isEqualTo(after);
        assertThat(db.queryForList("SELECT amount FROM payments WHERE sale_id = ?", Double.class, id)).containsExactly(20.0);
        assertThat(n("SELECT COUNT(*) FROM cash_movements")).isZero();
        as(shop.cashierToken(), get("/api/shifts/current"), null).andExpect(jsonPath("$.shift.expectedCash").value(1020.0));
        assertThat(stock(oil)).isEqualTo(49);
    }

    @Test
    void cashTendered_replayIsCheckedLikeAFirstCheckout_tooLittle_badAmount_orNotCash_refusedAndNothingChanges() throws Exception {
        String key = "chk-0012-tender-rules";
        sell(shop.cashierToken(), sale(key, line(water, 2), "CASH", "\"cashReceived\":20")).andExpect(status().isCreated());
        List<Long> after = footprint();
        sell(shop.cashierToken(), sale(key, line(water, 2), "CASH", "\"cashReceived\":15")).andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.fieldErrors.cashReceived").value("The amount received is 15.00; still to pay: 5.00"));
        sell(shop.cashierToken(), sale(key, line(water, 2), "CASH", "\"cashReceived\":20.001")).andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.fieldErrors.cashReceived").value("Enter the amount received, with at most 2 decimals"));
        // a CARD sale never has a cash amount, retried or not
        String card = "chk-0013-card-tender";
        sell(shop.cashierToken(), sale(card, line(water, 1), "CARD", null)).andExpect(status().isCreated());
        List<Long> afterCard = footprint();
        sell(shop.cashierToken(), sale(card, line(water, 1), "CARD", "\"cashReceived\":50")).andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.fieldErrors.cashReceived").value("The amount received is only for cash payments"));
        sell(shop.cashierToken(), sale(card, line(water, 1), "CARD", null)).andExpect(status().isOk())
                .andExpect(jsonPath("$.changeDue").doesNotExist());
        assertThat(footprint()).isEqualTo(afterCard);
        assertThat(after.get(0) + 1).isEqualTo(afterCard.get(0));
        assertThat(stock(water)).isEqualTo(197);
    }
}
