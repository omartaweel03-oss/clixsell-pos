package com.clixsell.pos.sync;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import java.time.LocalDate;
import java.util.List;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Phase 2 (V8) through the real API: events are written atomically with their business transaction; one event per
 * logical transition of a record (a transaction may legitimately write several events when it changes several
 * entities, e.g. a sale and the stock of its products); refused, rolled-back and replayed operations write nothing;
 * every event keeps its real store in one installation-wide chain; sealed payloads are deterministic.
 */
class OutboxEventsApiTest extends ApiTestBase {

    @Autowired
    PayloadSealer sealer;

    private StoreSetup shop;
    private StoreSetup other;
    private long water;

    @BeforeEach
    void setUp() throws Exception {
        shop = setupStore("Sync Store", "sync");
        other = setupStore("Sync Other", "syncother");
        as(shop.adminToken(), put("/api/store/settings"), "{\"taxRate\":0}").andExpect(status().isOk());
        water = createProduct(shop.adminToken(), "Water", "4006381333931", 10.0, 100);
    }

    private ResultActions as(String token, MockHttpServletRequestBuilder r, String body) throws Exception {
        if (body != null) r = r.contentType(MediaType.APPLICATION_JSON).content(body);
        return mvc.perform(r.header("Authorization", bearer(token)));
    }

    private long n(String sql, Object... a) {
        return db.queryForObject(sql, Long.class, a);
    }

    private long events(String type) {
        return n("SELECT COUNT(*) FROM sync_outbox WHERE event_type = ?", type);
    }

    private String sale(String key, int qty, String method, String extra) {
        return "{\"items\":[{\"productId\":" + water + ",\"quantity\":" + qty + "}],\"paymentMethod\":\"" + method + "\""
                + (key == null ? "" : ",\"clientRequestId\":\"" + key + "\"") + (extra == null ? "" : "," + extra) + "}";
    }

    @Test
    void aCompletedSale_oneSaleEvent_plusTheStockSnapshot_replayAndRefusalWriteNothing() throws Exception {
        long before = n("SELECT COUNT(*) FROM sync_outbox");
        long saleId = jsonLong(as(shop.cashierToken(), post("/api/sales"), sale("sync-sale-0001", 2, "CARD", null))
                .andExpect(status().isCreated()).andReturn(), "saleId");
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'SALE_COMPLETED' AND entity_id = ?", saleId)).isEqualTo(1);
        // the same transaction also changed the product's stock: a second, distinct event (allowed, not a duplicate)
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE outbox_id > ? AND event_type = 'PRODUCT_UPSERT' AND entity_id = ?", before, water))
                .isEqualTo(1);
        long afterSale = n("SELECT COUNT(*) FROM sync_outbox");
        // M1 replay: no new event at all
        as(shop.cashierToken(), post("/api/sales"), sale("sync-sale-0001", 2, "CARD", null)).andExpect(status().isOk());
        // a refused checkout (not enough cash): nothing
        as(shop.cashierToken(), post("/api/sales"), sale(null, 1, "CASH", "\"cashReceived\":1")).andExpect(status().isBadRequest());
        assertThat(n("SELECT COUNT(*) FROM sync_outbox")).isEqualTo(afterSale);
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE prev_outbox_id <> outbox_id - 1")).isZero();
    }

    @Test
    void returnsMovementsAndShifts_oneEventEach_idempotentRepeatsWriteNothing() throws Exception {
        openCashShifts(shop);
        long shift = n("SELECT shift_id FROM cash_shifts WHERE cashier_id = (SELECT user_id FROM users WHERE username = ?)",
                shop.adminUsername());
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'SHIFT_OPENED'")).isEqualTo(2);
        String mv = "{\"type\":\"CASH_IN\",\"amount\":20,\"reason\":\"From the safe\",\"requestKey\":\"sync-mv-000001\"}";
        as(shop.adminToken(), post("/api/shifts/" + shift + "/movements"), mv).andExpect(status().isCreated());
        as(shop.adminToken(), post("/api/shifts/" + shift + "/movements"), mv);
        assertThat(events("MOVEMENT_RECORDED")).isEqualTo(1);
        long saleId = jsonLong(as(shop.cashierToken(), post("/api/sales"), sale(null, 3, "CASH", null))
                .andExpect(status().isCreated()).andReturn(), "saleId");
        long item = n("SELECT sale_item_id FROM sale_items WHERE sale_id = ?", saleId);
        String ret = "{\"saleId\":" + saleId + ",\"saleItemId\":" + item + ",\"quantity\":1,\"reason\":\"Leaking\",\"requestKey\":\"sync-ret-000001\"}";
        as(shop.cashierToken(), post("/api/returns"), ret).andExpect(status().isCreated());
        as(shop.cashierToken(), post("/api/returns"), ret);
        assertThat(events("RETURN_RECORDED")).isEqualTo(1);
    }

    @Test
    void chequeLifecycle_recordedStatusEventsRefundCreatedAndDecided_eachOnce() throws Exception {
        String chq = "\"cheque\":{\"number\":\"SYNC-1\",\"bank\":\"Test Bank\",\"dueDate\":\"" + LocalDate.now().plusDays(3) + "\"}";
        long saleId = jsonLong(as(shop.cashierToken(), post("/api/sales"), sale(null, 2, "CHEQUE", chq))
                .andExpect(status().isCreated()).andReturn(), "saleId");
        long chequeId = n("SELECT cheque_id FROM cheques WHERE sale_id = ?", saleId);
        assertThat(events("CHEQUE_RECORDED")).isEqualTo(1);
        assertThat(events("CHEQUE_STATUS")).isEqualTo(1); // RECEIVED
        as(shop.adminToken(), post("/api/cheques/" + chequeId + "/status"), "{\"toStatus\":\"DEPOSITED\"}").andExpect(status().isOk());
        as(shop.adminToken(), post("/api/cheques/" + chequeId + "/status"), "{\"toStatus\":\"CLEARED\"}").andExpect(status().isOk());
        assertThat(events("CHEQUE_STATUS")).isEqualTo(3);
        long item = n("SELECT sale_item_id FROM sale_items WHERE sale_id = ?", saleId);
        as(shop.adminToken(), post("/api/returns"), "{\"saleId\":" + saleId + ",\"saleItemId\":" + item + ",\"quantity\":1,\"reason\":\"Broken\"}")
                .andExpect(status().isCreated());
        long refund = n("SELECT cheque_refund_id FROM cheque_refunds WHERE sale_id = ?", saleId);
        assertThat(events("CHEQUE_REFUND_CREATED")).isEqualTo(1);
        as(shop.adminToken(), post("/api/cheque-refunds/" + refund + "/pay"), "{\"method\":\"BANK_TRANSFER\"}").andExpect(status().isOk());
        as(shop.adminToken(), post("/api/cheque-refunds/" + refund + "/pay"), "{\"method\":\"BANK_TRANSFER\"}").andExpect(status().isConflict());
        assertThat(events("CHEQUE_REFUND_DECIDED")).isEqualTo(1);
    }

    @Test
    void twoStoresInterleaved_oneChain_everyEventKeepsItsRealStore() throws Exception {
        long otherWater = createProduct(other.adminToken(), "Water", "4006381333931", 10.0, 50);
        long base = n("SELECT coalesce(max(outbox_id), 0) FROM sync_outbox");
        as(shop.cashierToken(), post("/api/sales"), sale(null, 1, "CARD", null)).andExpect(status().isCreated());
        as(other.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + otherWater + ",\"quantity\":1}],\"paymentMethod\":\"CARD\"}")
                .andExpect(status().isCreated());
        as(shop.cashierToken(), post("/api/sales"), sale(null, 1, "CARD", null)).andExpect(status().isCreated());
        List<Long> stores = db.queryForList("SELECT store_id FROM sync_outbox WHERE outbox_id > ? AND event_type = 'SALE_COMPLETED' "
                + "ORDER BY outbox_id", Long.class, base);
        assertThat(stores).containsExactly(shop.storeId(), other.storeId(), shop.storeId());
        assertThat(n("SELECT COUNT(*) FROM sync_outbox o JOIN sales s ON s.sale_id = o.entity_id "
                + "WHERE o.event_type = 'SALE_COMPLETED' AND s.store_id <> o.store_id")).isZero();
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE prev_outbox_id <> outbox_id - 1")).isZero();
    }

    @Test
    void sealing_isDeterministic_andALaterReturnDoesNotChangeTheSealedSale() throws Exception {
        long saleId = jsonLong(as(shop.cashierToken(), post("/api/sales"), sale(null, 3, "CARD", null))
                .andExpect(status().isCreated()).andReturn(), "saleId");
        String first = sealer.build("SALE_COMPLETED", saleId);
        assertThat(sealer.build("SALE_COMPLETED", saleId)).isEqualTo(first);
        sealer.sealPending(10_000);
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE payload_hash IS NULL")).isZero();
        String sealed = db.queryForObject("SELECT payload FROM sync_outbox WHERE event_type = 'SALE_COMPLETED' AND entity_id = ?",
                String.class, saleId);
        assertThat(sealed).isEqualTo(first).doesNotContain("returned_quantity");
        assertThat(db.queryForObject("SELECT payload_hash FROM sync_outbox WHERE event_type = 'SALE_COMPLETED' AND entity_id = ?",
                String.class, saleId)).isEqualTo(PayloadSealer.sha256(first));
        long item = n("SELECT sale_item_id FROM sale_items WHERE sale_id = ?", saleId);
        as(shop.cashierToken(), post("/api/returns"), "{\"saleId\":" + saleId + ",\"saleItemId\":" + item + ",\"quantity\":1,\"reason\":\"Later\"}")
                .andExpect(status().isCreated());
        assertThat(sealer.build("SALE_COMPLETED", saleId)).isEqualTo(first);
        // sealed is sealed: the database refuses any change
        assertThatThrownBy(() -> db.update("UPDATE sync_outbox SET payload = '{}' WHERE event_type = 'SALE_COMPLETED' AND entity_id = ?", saleId))
                .hasMessageContaining("SYNC_PAYLOAD_SEALED");
    }

    @Test
    void syncStatus_storeAdminSeesOwnStore_systemAdminAll_cashierRefused_neverSyncedWithoutCentral() throws Exception {
        as(shop.cashierToken(), post("/api/sales"), sale(null, 1, "CARD", null)).andExpect(status().isCreated());
        as(shop.adminToken(), get("/api/sync/status"), null).andExpect(status().isOk())
                .andExpect(jsonPath("$.configured").value(false))
                .andExpect(jsonPath("$.synced").value(false))
                .andExpect(jsonPath("$.events.pending").value(n("SELECT COUNT(*) FROM sync_outbox WHERE store_id = ? AND status = 'PENDING'",
                        shop.storeId())));
        as(other.adminToken(), get("/api/sync/status"), null).andExpect(status().isOk())
                .andExpect(jsonPath("$.events.pending").value(n("SELECT COUNT(*) FROM sync_outbox WHERE store_id = ? AND status = 'PENDING'",
                        other.storeId())));
        as(sysadminToken(), get("/api/sync/status"), null).andExpect(status().isOk())
                .andExpect(jsonPath("$.events.pending").value(n("SELECT COUNT(*) FROM sync_outbox WHERE status = 'PENDING'")));
        as(shop.cashierToken(), get("/api/sync/status"), null).andExpect(status().isForbidden());
    }
}
