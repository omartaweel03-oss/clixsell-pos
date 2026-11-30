package com.clixsell.pos.fx;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * MC3–MC5: foreign cash at checkout (the approved example: 200.00 ILS invoice, 100.00 USD at the TEST rate 3.20 =
 * 320.00 ILS, change 120.00 ILS), every refusal before anything is written, M1 idempotent replay with the locked rate,
 * per-currency drawer and shift (mid-shift initialization, closing all currencies at once), cash out per currency, ILS
 * refund of a foreign-cash sale, store isolation. 3.20 is a test fixture, not a market rate.
 */
class FxCheckoutApiTest extends ApiTestBase {

    private StoreSetup shop;
    private StoreSetup other;
    private long product; // 200.00 ILS, tax 0
    private long drawer;

    @BeforeEach
    void setUp() throws Exception {
        shop = setupStore("FX Checkout Store", "fxc");
        other = setupStore("Other Checkout Store", "fxcother");
        as(shop.adminToken(), put("/api/store/settings"), "{\"taxRate\":0}").andExpect(status().isOk());
        product = createProduct(shop.adminToken(), "Kettle", "4006381333931", 200.00, 50);
        drawer = jsonLong(as(shop.adminToken(), post("/api/drawers"), "{\"name\":\"Till 1\"}").andExpect(status().isCreated())
                .andReturn(), "drawerId");
    }

    private ResultActions as(String token, MockHttpServletRequestBuilder r, String body) throws Exception {
        if (body != null) r = r.contentType(MediaType.APPLICATION_JSON).content(body);
        return mvc.perform(r.header("Authorization", bearer(token)));
    }

    /** USD accepted, MANUAL_DAILY, today's manual rate 3.20 by the Store Admin; returns its applied rate id. */
    private long usdRate(String rate) throws Exception {
        as(shop.adminToken(), put("/api/fx/policies/USD"), "{\"acceptCash\":true,\"mode\":\"MANUAL_DAILY\"}").andExpect(status().isOk());
        return jsonLong(as(shop.adminToken(), post("/api/fx/rates/manual"),
                "{\"currency\":\"USD\",\"rate\":\"" + rate + "\",\"reason\":\"Test fixture rate\"}").andExpect(status().isOk()).andReturn(),
                "appliedRateId");
    }

    private long openShift(String opening, String foreign) throws Exception {
        return jsonLong(as(shop.cashierToken(), post("/api/shifts"), "{\"drawerId\":" + drawer + ",\"openingCash\":" + opening
                + (foreign == null ? "" : ",\"foreignOpening\":" + foreign) + "}").andExpect(status().isCreated()).andReturn(), "shiftId");
    }

    private ResultActions sellUsd(String tendered, long rateId, String key) throws Exception {
        return as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],"
                + "\"paymentMethod\":\"CASH\",\"cashCurrency\":\"USD\",\"cashReceivedForeign\":\"" + tendered + "\",\"appliedRateId\":" + rateId
                + (key == null ? "" : ",\"clientRequestId\":\"" + key + "\"") + "}");
    }

    private int sales() {
        return db.queryForObject("SELECT COUNT(*) FROM sales WHERE status = 'COMPLETED'", Integer.class);
    }

    private long stock() {
        return db.queryForObject("SELECT quantity FROM products WHERE product_id = ?", Long.class, product);
    }

    private Map<String, Object> shiftView(long shiftId) throws Exception {
        String body = as(shop.adminToken(), get("/api/shifts/" + shiftId), null).andExpect(status().isOk()).andReturn().getResponse()
                .getContentAsString();
        return new tools.jackson.databind.ObjectMapper().readValue(body, Map.class);
    }

    private long expected(long shiftId, String currency) {
        return db.queryForObject("SELECT expected_minor FROM v_shift_cash_expected WHERE shift_id = ? AND currency = ?", Long.class,
                shiftId, currency);
    }

    @Test
    void approvedExampleIsExactLockedAndReplayedWithoutASecondSale() throws Exception {
        long rate = usdRate("3.20");
        long shift = openShift("500.00", "{\"USD\":0}");
        MvcResult r = sellUsd("100.00", rate, "fx-example-0001").andExpect(status().isCreated())
                .andExpect(jsonPath("$.paymentMethod").value("CASH"))
                .andExpect(jsonPath("$.total").value(200.00))
                .andExpect(jsonPath("$.fx.currency").value("USD"))
                .andExpect(jsonPath("$.fx.tendered").value("100.00"))
                .andExpect(jsonPath("$.fx.rate").value("3.20"))
                .andExpect(jsonPath("$.fx.basis").value("MANUAL"))
                .andExpect(jsonPath("$.fx.converted").value("320.00"))
                .andExpect(jsonPath("$.fx.payable").value("200.00"))
                .andExpect(jsonPath("$.fx.change").value("120.00"))
                .andExpect(jsonPath("$.cashReceived").doesNotExist())
                .andReturn();
        long saleId = jsonLong(r, "saleId");
        // the payment is the amount due (revenue 200.00 ILS); tendered / change are recorded in ILS value
        assertThat(db.queryForMap("SELECT amount, tendered_minor, change_minor FROM payments WHERE sale_id = ?", saleId))
                .containsEntry("amount", 200.0).containsEntry("tendered_minor", 32000).containsEntry("change_minor", 12000);
        assertThat(db.queryForMap("SELECT cash_currency FROM sales WHERE sale_id = ?", saleId)).containsEntry("cash_currency", "USD");
        // drawer: ILS 500.00 − 120.00 change; USD 0 + 100.00
        assertThat(expected(shift, "ILS")).isEqualTo(38000);
        assertThat(expected(shift, "USD")).isEqualTo(10000);
        Map<String, Object> v = shiftView(shift);
        @SuppressWarnings("unchecked") Map<String, Object> sv = (Map<String, Object>) v.get("shift");
        assertThat(sv.get("expectedCash")).isEqualTo(380.0);
        assertThat(sv.get("foreignChangePaid")).isEqualTo(120.0);
        assertThat(sv.get("cashSales")).isEqualTo(0.0); // ILS cash sales only
        assertThat(sv.get("currencies").toString()).contains("currency=USD").contains("expectedMinor=10000").contains("tenderedMinor=10000");
        // the rate changes afterwards; a retry with the same id returns the SAME sale with the locked rate (200, replay)
        long newRate = jsonLong(as(shop.adminToken(), post("/api/fx/rates/manual"),
                "{\"currency\":\"USD\",\"rate\":\"3.30\",\"reason\":\"New counter rate\"}").andExpect(status().isOk()).andReturn(), "appliedRateId");
        int before = sales();
        long stockBefore = stock();
        sellUsd("100.00", rate, "fx-example-0001").andExpect(status().isOk()).andExpect(header().string("Idempotent-Replay", "true"))
                .andExpect(jsonPath("$.saleId").value(saleId)).andExpect(jsonPath("$.fx.rate").value("3.20"))
                .andExpect(jsonPath("$.fx.change").value("120.00"));
        // the same id with another amount or currency is a different sale: refused
        sellUsd("150.00", newRate, "fx-example-0001").andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("REQUEST_KEY_USED"));
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],\"paymentMethod\":\"CASH\","
                + "\"clientRequestId\":\"fx-example-0001\"}").andExpect(status().isConflict());
        assertThat(sales()).isEqualTo(before);
        assertThat(stock()).isEqualTo(stockBefore);
        assertThat(expected(shift, "ILS")).isEqualTo(38000);
        // the sale shown later (receipt / returns lookup) carries its locked conversion
        as(shop.cashierToken(), get("/api/sales/" + saleId), null).andExpect(jsonPath("$.fx.rate").value("3.20"))
                .andExpect(jsonPath("$.fx.appliedRateId").value(rate));
        // a new sale must use the new rate: the old id is refused as RATE_CHANGED, nothing written
        sellUsd("100.00", rate, null).andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("RATE_CHANGED"));
        assertThat(sales()).isEqualTo(before);
        sellUsd("100.00", newRate, null).andExpect(status().isCreated()).andExpect(jsonPath("$.fx.change").value("130.00"));
    }

    @Test
    void everyRefusalHappensBeforeAnythingIsWritten() throws Exception {
        long rate = usdRate("3.20");
        int before = sales();
        long stockBefore = stock();
        // no shift (the store does not require shifts for ILS, but foreign cash always does)
        sellUsd("100.00", rate, null).andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("SHIFT_REQUIRED"));
        // an ILS sale still works without a shift and without any rate
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],\"paymentMethod\":\"CASH\","
                + "\"cashReceived\":250}").andExpect(status().isCreated()).andExpect(jsonPath("$.changeDue").value(50.0))
                .andExpect(jsonPath("$.fx").doesNotExist());
        before++;
        stockBefore--;
        long shift = openShift("100.00", null);
        // USD not counted in the shift yet
        sellUsd("100.00", rate, null).andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("SHIFT_CURRENCY_NOT_INITIALIZED"));
        // mid-shift initialization (approved policy): the shift's cashier, before any USD activity, audited
        as(shop.cashierToken(), post("/api/shifts/" + shift + "/currencies"), "{\"currency\":\"USD\",\"openingAmount\":20.00}")
                .andExpect(status().isCreated());
        as(shop.cashierToken(), post("/api/shifts/" + shift + "/currencies"), "{\"currency\":\"USD\",\"openingAmount\":0}")
                .andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("SHIFT_CURRENCY_EXISTS"));
        as(other.adminToken(), post("/api/shifts/" + shift + "/currencies"), "{\"currency\":\"EUR\",\"openingAmount\":0}")
                .andExpect(status().isNotFound());
        assertThat(db.queryForObject("SELECT COUNT(*) FROM fx_audit WHERE action = 'SHIFT_CURRENCY_INITIALIZED'", Integer.class))
                .isEqualTo(1);
        // underpaid: 50.00 USD = 160.00 ILS < 200.00
        sellUsd("50.00", rate, null).andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.fieldErrors.cashReceivedForeign").value("50.00 USD = 160.00 ILS at 3.20; still to pay: 40.00 ILS"));
        // the drawer holds 100.00 ILS: change 120.00 cannot be given
        sellUsd("100.00", rate, null).andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("CHANGE_UNAVAILABLE"));
        // invalid amounts and combinations
        sellUsd("100.001", rate, null).andExpect(status().isBadRequest());
        sellUsd("-5", rate, null).andExpect(status().isBadRequest());
        sellUsd("1000000000", rate, null).andExpect(status().isBadRequest());
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],\"paymentMethod\":\"CARD\","
                + "\"cashCurrency\":\"USD\",\"cashReceivedForeign\":\"100\",\"appliedRateId\":" + rate + "}").andExpect(status().isBadRequest());
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],\"paymentMethod\":\"CASH\","
                + "\"cashCurrency\":\"USD\",\"cashReceived\":100,\"cashReceivedForeign\":\"100\",\"appliedRateId\":" + rate + "}")
                .andExpect(status().isBadRequest());
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],\"paymentMethod\":\"CASH\","
                + "\"cashCurrency\":\"GBP\",\"cashReceivedForeign\":\"100\",\"appliedRateId\":" + rate + "}").andExpect(status().isBadRequest());
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],\"paymentMethod\":\"CASH\","
                + "\"cashReceivedForeign\":\"100\"}").andExpect(status().isBadRequest());
        // EUR is not accepted by this store
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],\"paymentMethod\":\"CASH\","
                + "\"cashCurrency\":\"EUR\",\"cashReceivedForeign\":\"100\",\"appliedRateId\":" + rate + "}")
                .andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("RATE_UNAVAILABLE"));
        // another store's rate id is not this store's rate
        assertThat(sales()).isEqualTo(before);
        assertThat(stock()).isEqualTo(stockBefore);
        assertThat(db.queryForObject("SELECT COUNT(*) FROM payment_fx", Integer.class)).isZero();
        // exact payment works and gives no change
        sellUsd("62.50", rate, null).andExpect(status().isCreated()).andExpect(jsonPath("$.fx.change").value("0.00"));
        assertThat(expected(shift, "USD")).isEqualTo(2000 + 6250);
        assertThat(expected(shift, "ILS")).isEqualTo(10000);
    }

    @Test
    void changeThatCoinsCannotPayIsRefusedNotRounded() throws Exception {
        long rate = usdRate("3.2345"); // test fixture: 100.00 USD = 323.45 ILS, change 123.45
        openShift("500.00", "{\"USD\":0}");
        sellUsd("100.00", rate, null).andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("CHANGE_NOT_PAYABLE"));
        assertThat(db.queryForObject("SELECT COUNT(*) FROM payment_fx", Integer.class)).isZero();
        // an amount whose change is payable in 10-agorot coins: 80.00 USD = 258.76 → change 58.76, still not payable
        sellUsd("80.00", rate, null).andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("CHANGE_NOT_PAYABLE"));
        // the Store Admin may set the smallest ILS unit to 1 agora (all change payable exactly)
        as(shop.adminToken(), put("/api/fx/settings"), "{\"ilsChangeUnitMinor\":1}").andExpect(status().isOk());
        sellUsd("100.00", rate, null).andExpect(status().isCreated()).andExpect(jsonPath("$.fx.converted").value("323.45"))
                .andExpect(jsonPath("$.fx.change").value("123.45"));
    }

    @Test
    void cashRoundingOfTheStoreStillAppliesToTheAmountDue() throws Exception {
        as(shop.adminToken(), put("/api/store/settings"), "{\"cashRoundingMinor\":10}").andExpect(status().isOk());
        long odd = createProduct(shop.adminToken(), "Cup", "5901234123457", 199.97, 10);
        long rate = usdRate("3.20");
        openShift("500.00", "{\"USD\":0}");
        MvcResult r = as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + odd + ",\"quantity\":1}],"
                + "\"paymentMethod\":\"CASH\",\"cashCurrency\":\"USD\",\"cashReceivedForeign\":\"100\",\"appliedRateId\":" + rate + "}")
                .andExpect(status().isCreated()).andReturn();
        double due = Double.parseDouble(r.getResponse().getContentAsString().replaceAll("(?s).*\"amountDue\":([0-9.]+).*", "$1"));
        String payable = jsonString(r, "payable");
        assertThat(Double.parseDouble(payable)).isEqualTo(due);
        assertThat(due).isEqualTo(200.00); // 199.97 rounded to the store's 0.10 step
        assertThat(jsonString(r, "change")).isEqualTo("120.00");
    }

    @Test
    void shiftClosesOnlyWithEveryCurrencyCountedAndRefundsAreIlsAtTheInvoiceValue() throws Exception {
        long rate = usdRate("3.20");
        long shift = openShift("500.00", "{\"USD\":10.00}");
        long saleId = jsonLong(sellUsd("100.00", rate, null).andExpect(status().isCreated()).andReturn(), "saleId");
        long line = db.queryForObject("SELECT sale_item_id FROM sale_items WHERE sale_id = ?", Long.class, saleId);
        // refund of a USD sale: ILS cash at the invoice value (200.00), from the ILS drawer; the USD stays
        as(shop.cashierToken(), post("/api/returns"), "{\"saleId\":" + saleId + ",\"saleItemId\":" + line
                + ",\"quantity\":1,\"reason\":\"Faulty\"}").andExpect(status().isCreated());
        assertThat(expected(shift, "ILS")).isEqualTo(50000 - 12000 - 20000);
        assertThat(expected(shift, "USD")).isEqualTo(11000);
        // cash out per currency (Store Admin): never more than the currency holds
        as(shop.adminToken(), post("/api/shifts/" + shift + "/movements"), "{\"type\":\"CASH_OUT\",\"amount\":110.01,\"reason\":\"Bank\","
                + "\"requestKey\":\"usd-out-00001\",\"currency\":\"USD\"}").andExpect(status().isConflict())
                .andExpect(jsonPath("$.code").value("CASH_OUT_TOO_LARGE"));
        as(shop.adminToken(), post("/api/shifts/" + shift + "/movements"), "{\"type\":\"CASH_OUT\",\"amount\":40,\"reason\":\"Bank\","
                + "\"requestKey\":\"usd-out-00002\",\"currency\":\"USD\"}").andExpect(status().isCreated())
                .andExpect(jsonPath("$.currency").value("USD"));
        as(shop.adminToken(), post("/api/shifts/" + shift + "/movements"), "{\"type\":\"CASH_IN\",\"amount\":5,\"reason\":\"Float\","
                + "\"requestKey\":\"eur-in-000001\",\"currency\":\"EUR\"}").andExpect(status().isConflict())
                .andExpect(jsonPath("$.code").value("SHIFT_CURRENCY_NOT_INITIALIZED"));
        assertThat(expected(shift, "USD")).isEqualTo(7000);
        assertThat(expected(shift, "ILS")).isEqualTo(18000); // ILS movements unaffected by the USD cash out
        // closing: the USD count is required; a USD difference needs its own note; nothing is closed half-way
        as(shop.cashierToken(), post("/api/shifts/" + shift + "/close"), "{\"countedCash\":180.00}")
                .andExpect(status().isBadRequest()).andExpect(jsonPath("$.fieldErrors['foreignCounts.USD']").exists());
        as(shop.cashierToken(), post("/api/shifts/" + shift + "/close"), "{\"countedCash\":180.00,\"foreignCounts\":{\"USD\":{\"counted\":69}}}")
                .andExpect(status().isBadRequest()).andExpect(jsonPath("$.fieldErrors['foreignCounts.USD.note']").exists());
        as(shop.cashierToken(), post("/api/shifts/" + shift + "/close"), "{\"countedCash\":180.00,\"foreignCounts\":{\"EUR\":{\"counted\":0},"
                + "\"USD\":{\"counted\":70}}}").andExpect(status().isBadRequest());
        assertThat(db.queryForObject("SELECT status FROM cash_shifts WHERE shift_id = ?", String.class, shift)).isEqualTo("OPEN");
        assertThat(db.queryForObject("SELECT counted_minor FROM shift_currency_cash WHERE shift_id = ?", Long.class, shift)).isNull();
        as(shop.cashierToken(), post("/api/shifts/" + shift + "/close"), "{\"countedCash\":180.00,\"foreignCounts\":{\"USD\":"
                + "{\"counted\":69,\"note\":\"One dollar missing\"}}}").andExpect(status().isOk())
                .andExpect(jsonPath("$.status").value("CLOSED")).andExpect(jsonPath("$.expectedCash").value(180.0))
                .andExpect(jsonPath("$.currencies[0].currency").value("USD"))
                .andExpect(jsonPath("$.currencies[0].expectedMinor").value(7000))
                .andExpect(jsonPath("$.currencies[0].countedMinor").value(6900))
                .andExpect(jsonPath("$.currencies[0].differenceMinor").value(-100));
        // the closed shift is frozen in every currency
        as(shop.adminToken(), post("/api/shifts/" + shift + "/movements"), "{\"type\":\"CASH_IN\",\"amount\":5,\"reason\":\"Late\","
                + "\"requestKey\":\"usd-in-000003\",\"currency\":\"USD\"}").andExpect(status().isConflict());
        as(shop.cashierToken(), post("/api/shifts/" + shift + "/currencies"), "{\"currency\":\"EUR\",\"openingAmount\":0}")
                .andExpect(status().isConflict());
        // the SHIFT_CLOSED sync event carries every currency
        String payload = db.queryForObject("SELECT payload FROM sync_outbox WHERE event_type = 'SHIFT_CLOSED' ORDER BY outbox_id DESC "
                + "LIMIT 1", String.class);
        assertThat(payload).contains("\"currencies\"").contains("\"currency\":\"USD\"").contains("\"counted_minor\":6900");
    }

    @Test
    void jodHasThreeDecimalsAndStoresAreIsolated() throws Exception {
        as(shop.adminToken(), put("/api/fx/policies/JOD"), "{\"acceptCash\":true,\"mode\":\"MANUAL_DAILY\"}").andExpect(status().isOk());
        long jod = jsonLong(as(shop.adminToken(), post("/api/fx/rates/manual"),
                "{\"currency\":\"JOD\",\"rate\":\"5.00\",\"reason\":\"Test fixture rate\"}").andExpect(status().isOk()).andReturn(), "appliedRateId");
        openShift("500.00", "{\"JOD\":0.500}");
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],\"paymentMethod\":\"CASH\","
                + "\"cashCurrency\":\"JOD\",\"cashReceivedForeign\":\"40.0001\",\"appliedRateId\":" + jod + "}").andExpect(status().isBadRequest());
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product + ",\"quantity\":1}],\"paymentMethod\":\"CASH\","
                + "\"cashCurrency\":\"JOD\",\"cashReceivedForeign\":\"40.020\",\"appliedRateId\":" + jod + "}").andExpect(status().isCreated())
                .andExpect(jsonPath("$.fx.tendered").value("40.020")).andExpect(jsonPath("$.fx.converted").value("200.10"))
                .andExpect(jsonPath("$.fx.change").value("0.10"));
        assertThat(db.queryForObject("SELECT expected_minor FROM v_shift_cash_expected WHERE currency = 'JOD'", Long.class)).isEqualTo(40520);
        // the other store: its cashier cannot use this store's rate (not its rate), nor see this store's shift
        long otherProduct = createProduct(other.adminToken(), "Kettle", "4006381333931", 200.00, 5);
        as(other.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + otherProduct + ",\"quantity\":1}],\"paymentMethod\":\"CASH\","
                + "\"cashCurrency\":\"JOD\",\"cashReceivedForeign\":\"50\",\"appliedRateId\":" + jod + "}").andExpect(status().isConflict())
                .andExpect(jsonPath("$.code").value("RATE_UNAVAILABLE"));
        as(other.cashierToken(), get("/api/fx/rates"), null).andExpect(jsonPath("$.rates.length()").value(0));
    }

    @org.springframework.beans.factory.annotation.Autowired
    com.clixsell.pos.sync.PayloadSealer sealer;

    @Test
    void syncPayloadCarriesTheLockedConversionAndTheReportSumsItPerCurrency() throws Exception {
        long rate = usdRate("3.20");
        openShift("500.00", "{\"USD\":0}");
        long fxSale = jsonLong(sellUsd("100.00", rate, null).andExpect(status().isCreated()).andReturn(), "saleId");
        long ilsSale = jsonLong(as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + product
                + ",\"quantity\":1}],\"paymentMethod\":\"CASH\"}").andExpect(status().isCreated()).andReturn(), "saleId");
        String fx = sealer.build("SALE_COMPLETED", fxSale);
        assertThat(fx).startsWith("{\"schema\":2,").contains("\"cash_currency\":\"USD\"")
                .contains("\"tendered_foreign_minor\":10000").contains("\"ils_per_unit_ppm\":3200000")
                .contains("\"converted_ils_minor\":32000").contains("\"change_ils_minor\":12000")
                .contains("\"tendered_minor\":32000").contains("\"change_minor\":12000");
        assertThat(sealer.build("SALE_COMPLETED", fxSale)).isEqualTo(fx); // deterministic
        String ils = sealer.build("SALE_COMPLETED", ilsSale);
        assertThat(ils).startsWith("{\"schema\":1,").doesNotContain("cash_currency").doesNotContain("\"fx\"");
        // report (Store Admin only): revenue in ILS = amount due; tendered USD; ILS change
        String today = db.queryForObject("SELECT substr(completed_at, 1, 10) FROM sales WHERE sale_id = ?", String.class, fxSale);
        as(shop.cashierToken(), get("/api/reports/fx?from=" + today + "&to=" + today), null).andExpect(status().isForbidden());
        as(shop.adminToken(), get("/api/reports/fx?from=" + today + "&to=" + today), null).andExpect(status().isOk())
                .andExpect(jsonPath("$.currencies.length()").value(1))
                .andExpect(jsonPath("$.currencies[0].currency").value("USD"))
                .andExpect(jsonPath("$.currencies[0].sales").value(1))
                .andExpect(jsonPath("$.currencies[0].tendered").value("100.00"))
                .andExpect(jsonPath("$.currencies[0].convertedIls").value("320.00"))
                .andExpect(jsonPath("$.currencies[0].revenueIls").value("200.00"))
                .andExpect(jsonPath("$.currencies[0].changeIls").value("120.00"))
                .andExpect(jsonPath("$.currencies[0].manualRateSales").value(1))
                .andExpect(jsonPath("$.totalRevenueIls").value("200.00"));
        as(other.adminToken(), get("/api/reports/fx?from=" + today + "&to=" + today), null)
                .andExpect(jsonPath("$.currencies.length()").value(0));
        as(shop.adminToken(), get("/api/reports/fx?from=" + today + "&to=2000-01-01"), null).andExpect(status().isBadRequest());
    }
}
