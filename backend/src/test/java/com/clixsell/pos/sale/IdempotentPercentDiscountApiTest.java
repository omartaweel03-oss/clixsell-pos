package com.clixsell.pos.sale;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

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
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * BUG-1 and BUG-2 regression through the API. A retried checkout with a percentage discount whose exact
 * amount has more than 2 decimals (2% of 12.34 = 0.2468, recorded 0.25) returns the SAME sale — no second
 * invoice, payment, stock deduction, drawer movement or sync event — while the same id with other sale data
 * is still refused. A percentage equal to the store maximum completes; one above it is refused.
 */
class IdempotentPercentDiscountApiTest extends ApiTestBase {

    private StoreSetup shop;
    private long edge;   // 12.34
    private long edge2;  // 12.35
    private long cheap;  //  1.99

    @BeforeEach
    void setUp() throws Exception {
        shop = setupStore("Pct Store", "pct");   // default tax 16%, maximum discount 10%
        edge = createProduct(shop.adminToken(), "Edge 12.34", "4006381333955", 12.34, 500);
        edge2 = createProduct(shop.adminToken(), "Edge 12.35", "4006381333962", 12.35, 500);
        cheap = createProduct(shop.adminToken(), "Cheap 1.99", "4006381333979", 1.99, 500);
    }

    private ResultActions as(String token, MockHttpServletRequestBuilder r, String body) throws Exception {
        if (body != null) r = r.contentType(MediaType.APPLICATION_JSON).content(body);
        return mvc.perform(r.header("Authorization", bearer(token)));
    }

    private ResultActions sell(String body) throws Exception {
        return as(shop.cashierToken(), post("/api/sales"), body);
    }

    private static String sale(String key, long product, int qty, String method, String discountType, double value,
                               String extra) {
        return "{\"items\":[{\"productId\":" + product + ",\"quantity\":" + qty + "}],\"paymentMethod\":\"" + method + "\""
                + ",\"clientRequestId\":\"" + key + "\""
                + (discountType == null ? "" : ",\"discountType\":\"" + discountType + "\",\"discountValue\":" + value)
                + (extra == null ? "" : "," + extra) + "}";
    }

    private long n(String sql, Object... args) {
        return db.queryForObject(sql, Long.class, args);
    }

    private int stock(long productId) {
        return db.queryForObject("SELECT quantity FROM products WHERE product_id = ?", Integer.class, productId);
    }

    /** Every table a checkout writes, including the sync outbox. */
    private List<Long> footprint() {
        List<Long> f = new ArrayList<>();
        for (String t : List.of("sales", "sale_items", "payments", "receipts", "cheques", "cash_movements",
                "activity_log", "sync_outbox")) {
            f.add(n("SELECT COUNT(*) FROM " + t));
        }
        return f;
    }

    @Test
    void percentRetry_withAFractionalExactDiscount_returnsTheSameSale_andWritesNothingTwice() throws Exception {
        openCashShifts(shop);
        Object[][] cases = {
                // product, quantity, percent, method, recorded discount
                {edge, 1, 2.0, "CASH", 0.25},   // 0.2468
                {edge2, 1, 2.0, "CARD", 0.25},  // 0.247
                {cheap, 3, 2.0, "CASH", 0.12},  // 5.97 × 2% = 0.1194
                {edge, 3, 7.5, "CARD", 2.78},   // 37.02 × 7.5% = 2.7765
                {edge, 1, 10.0, "CASH", 1.23},  // the maximum: 1.234
        };
        int k = 0;
        for (Object[] c : cases) {
            long product = (Long) c[0];
            int qty = (Integer) c[1];
            String key = "pct-retry-" + (k++) + "-x";
            String extra = "CASH".equals(c[3]) ? "\"cashReceived\":100" : null;
            String body = sale(key, product, qty, (String) c[3], "PERCENT", (Double) c[2], extra);
            MvcResult first = sell(body).andExpect(status().isCreated())
                    .andExpect(jsonPath("$.discount").value((Double) c[4])).andReturn();
            long id = jsonLong(first, "saleId");
            double total = com.jayway.jsonpath.JsonPath.<Number>read(first.getResponse().getContentAsString(), "$.total").doubleValue();
            List<Long> after = footprint();
            int left = stock(product);
            String drawer = as(shop.cashierToken(), get("/api/shifts/current"), null).andReturn()
                    .getResponse().getContentAsString();
            for (int i = 0; i < 3; i++) {
                sell(body).andExpect(status().isOk())
                        .andExpect(header().string("Idempotent-Replay", "true"))
                        .andExpect(jsonPath("$.saleId").value(id))
                        .andExpect(jsonPath("$.discount").value((Double) c[4]))
                        .andExpect(jsonPath("$.total").value(total));
            }
            assertThat(footprint()).as("case %s: no new sale, payment, receipt, drawer movement, log or sync event", k)
                    .isEqualTo(after);
            assertThat(stock(product)).isEqualTo(left);
            assertThat(as(shop.cashierToken(), get("/api/shifts/current"), null).andReturn()
                    .getResponse().getContentAsString()).as("drawer unchanged").isEqualTo(drawer);
            assertThat(n("SELECT COUNT(*) FROM sales WHERE client_request_id = ?", key)).isEqualTo(1);
        }
    }

    @Test
    void theSameIdWithAGenuinelyDifferentDiscount_isStillRefused() throws Exception {
        String key = "pct-other-0001";
        sell(sale(key, edge, 1, "CARD", "PERCENT", 2.0, null)).andExpect(status().isCreated())
                .andExpect(jsonPath("$.discount").value(0.25));
        List<Long> after = footprint();
        int left = stock(edge);
        for (String different : List.of(
                sale(key, edge, 1, "CARD", "PERCENT", 3.0, null),   // 0.37
                sale(key, edge, 1, "CARD", "PERCENT", 1.0, null),   // 0.12
                sale(key, edge, 1, "CARD", "AMOUNT", 0.26, null),
                sale(key, edge, 1, "CARD", "AMOUNT", 0.24, null),
                sale(key, edge, 1, "CARD", null, 0, null),           // no discount
                sale(key, edge, 2, "CARD", "PERCENT", 2.0, null),   // quantity
                sale(key, edge2, 1, "CARD", "PERCENT", 2.0, null),  // product
                sale(key, edge, 1, "CASH", "PERCENT", 2.0, null))) { // payment method
            sell(different).andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("REQUEST_KEY_USED"));
        }
        assertThat(footprint()).isEqualTo(after);
        assertThat(stock(edge)).isEqualTo(left);
    }

    @Test
    void simultaneousRetriesWithAPercentDiscount_completeExactlyOneSale() throws Exception {
        String body = sale("pct-race-0001", edge, 1, "CARD", "PERCENT", 2.0, null);
        int before = stock(edge);
        ExecutorService pool = Executors.newFixedThreadPool(8);
        CountDownLatch start = new CountDownLatch(1);
        List<Future<MvcResult>> fs = new ArrayList<>();
        try {
            for (int i = 0; i < 8; i++) {
                fs.add(pool.submit((Callable<MvcResult>) () -> {
                    start.await();
                    return sell(body).andReturn();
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
            assertThat(codes.stream().filter(c -> c == 201).count()).isEqualTo(1);
            assertThat(ids.stream().distinct().count()).isEqualTo(1);
        } finally {
            pool.shutdownNow();
        }
        assertThat(n("SELECT COUNT(*) FROM sales WHERE client_request_id = 'pct-race-0001'")).isEqualTo(1);
        assertThat(n("SELECT COUNT(*) FROM payments")).isEqualTo(1);
        assertThat(stock(edge)).isEqualTo(before - 1);
    }

    @Test
    void theMaximumPercentCompletes_aboveItIsRefused_andNothingIsWritten() throws Exception {
        sell(sale("pct-max-0001", edge, 1, "CARD", "PERCENT", 10.0, null)).andExpect(status().isCreated())
                .andExpect(jsonPath("$.discount").value(1.23))
                .andExpect(jsonPath("$.tax").value(1.78))
                .andExpect(jsonPath("$.total").value(12.89));
        List<Long> after = footprint();
        for (double above : new double[]{10.001, 10.01, 11}) {
            sell(sale("pct-max-0002", edge, 1, "CARD", "PERCENT", above, null))
                    .andExpect(status().isBadRequest())
                    .andExpect(jsonPath("$.fieldErrors.discountValue").exists());
        }
        sell(sale("pct-max-0003", edge, 1, "CARD", "AMOUNT", 1.24, null)).andExpect(status().isBadRequest());
        assertThat(footprint()).isEqualTo(after);
        // the refused id was never used: a corrected request with it completes once
        sell(sale("pct-max-0002", edge, 1, "CARD", "PERCENT", 10.0, null)).andExpect(status().isCreated());
    }
}
