package com.clixsell.pos.product;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * M5.1: the stock history of one product — manual adjustments (with the optional reason), sales (cartons count all
 * their pieces) and returns, newest first, from the existing records; own store only.
 */
class StockHistoryApiTest extends ApiTestBase {

    private StoreSetup shop;
    private StoreSetup other;
    private long water;

    @BeforeEach
    void setUp() throws Exception {
        shop = setupStore("History Store", "hist");
        other = setupStore("History Other", "histother");
        as(shop.adminToken(), put("/api/store/settings"), "{\"taxRate\":0}").andExpect(status().isOk());
        water = createProduct(shop.adminToken(), "Water", "4006381333931", 2.0, 100);
    }

    private ResultActions as(String token, MockHttpServletRequestBuilder r, String body) throws Exception {
        if (body != null) r = r.contentType(MediaType.APPLICATION_JSON).content(body);
        return mvc.perform(r.header("Authorization", bearer(token)));
    }

    private ResultActions setStock(int qty, String reason) throws Exception {
        String body = productJson("Water", "4006381333931", 2.0, qty, 5, "Supplier");
        if (reason != null) body = body.strip().replaceFirst("}$", ",\"stockReason\":\"" + reason + "\"}");
        return as(shop.adminToken(), put("/api/products/" + water), body);
    }

    @Test
    void adjustmentsSalesCartonsAndReturns_newestFirst_inPieces_withTheReason() throws Exception {
        setStock(90, "Broken bottles").andExpect(status().isOk());
        long carton = jsonLong(as(shop.adminToken(), post("/api/products/" + water + "/packages"),
                "{\"name\":\"Carton 12\",\"unitsPerPackage\":12,\"price\":20,\"barcode\":\"7290000000121\"}")
                .andExpect(status().isCreated()).andReturn(), "packageId");
        long sale = jsonLong(as(shop.cashierToken(), post("/api/sales"),
                "{\"items\":[{\"productId\":" + water + ",\"quantity\":3},{\"productId\":" + water + ",\"quantity\":1,\"packageId\":"
                        + carton + "}],\"paymentMethod\":\"CARD\"}").andExpect(status().isCreated()).andReturn(), "saleId");
        long line = db.queryForObject("SELECT sale_item_id FROM sale_items WHERE sale_id = ? AND package_id IS NULL", Long.class, sale);
        as(shop.cashierToken(), post("/api/returns"), "{\"saleId\":" + sale + ",\"saleItemId\":" + line
                + ",\"quantity\":1,\"reason\":\"Leaking\"}").andExpect(status().isCreated());

        as(shop.adminToken(), get("/api/products/" + water + "/stock-history"), null).andExpect(status().isOk())
                .andExpect(jsonPath("$.currentQuantity").value(90 - 3 - 12 + 1))
                .andExpect(jsonPath("$.entries.length()").value(4))
                .andExpect(jsonPath("$.entries[0].kind").value("RETURNED"))
                .andExpect(jsonPath("$.entries[0].change").value(1))
                .andExpect(jsonPath("$.entries[0].reason").value("Leaking"))
                .andExpect(jsonPath("$.entries[3].kind").value("ADJUSTED"))
                .andExpect(jsonPath("$.entries[3].change").value(-10))
                .andExpect(jsonPath("$.entries[3].quantityAfter").value(90))
                .andExpect(jsonPath("$.entries[3].reason").value("Broken bottles"))
                .andExpect(jsonPath("$.truncated").value(false));
        // the two sale lines: 3 pieces and one carton of 12 pieces
        String json = as(shop.adminToken(), get("/api/products/" + water + "/stock-history"), null)
                .andReturn().getResponse().getContentAsString();
        assertThat(json).contains("\"change\":-3").contains("\"change\":-12");
    }

    @Test
    void aManualChangeWithoutReason_isStillListed_andABadReasonIsRefused() throws Exception {
        setStock(95, null).andExpect(status().isOk());
        setStock(80, "x").andExpect(status().isBadRequest()).andExpect(jsonPath("$.fieldErrors.stockReason").exists());
        setStock(80, "y".repeat(201)).andExpect(status().isBadRequest());
        assertThat(db.queryForObject("SELECT quantity FROM products WHERE product_id = ?", Integer.class, water)).isEqualTo(95);
        as(shop.cashierToken(), get("/api/products/" + water + "/stock-history"), null).andExpect(status().isOk())
                .andExpect(jsonPath("$.entries.length()").value(1))
                .andExpect(jsonPath("$.entries[0].reason").doesNotExist());
    }

    @Test
    void anotherStoreCannotSeeIt_andNoLoginIsRefused() throws Exception {
        as(other.adminToken(), get("/api/products/" + water + "/stock-history"), null).andExpect(status().isNotFound());
        mvc.perform(get("/api/products/" + water + "/stock-history")).andExpect(status().isUnauthorized());
    }
}
