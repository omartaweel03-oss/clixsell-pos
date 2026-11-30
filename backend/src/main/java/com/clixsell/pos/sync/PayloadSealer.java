package com.clixsell.pos.sync;

import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.SerializationFeature;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Phase 2 (V8): seals outbox events — once. A sealed event has its payload, its SHA-256 payload_hash and sealed_at;
 * the database (trg_sync_outbox_immutable) refuses any later change, so every retry sends the same bytes.
 * <ul>
 *   <li>Snapshot events: the trigger already wrote the payload at the change; only the hash is added.</li>
 *   <li>SALE_COMPLETED: built after commit from the completed sale, its lines (by id), payment and receipt —
 *       records that no longer change (V7). Excluded: sale_items.returned_quantity (returns are events of their
 *       own). Money as exact decimal strings, fixed key order: the result does not depend on when it is sealed.</li>
 * </ul>
 */
@Service
public class PayloadSealer {

    private final JdbcTemplate db;
    private final JsonMapper json;

    public PayloadSealer(JdbcTemplate db) {
        this.db = db;
        this.json = JsonMapper.builder().disable(SerializationFeature.ORDER_MAP_ENTRIES_BY_KEYS).build();
    }

    /** Seals up to {@code limit} unsealed events in outbox order; returns how many were sealed. */
    @Transactional
    public int sealPending(int limit) {
        List<Map<String, Object>> rows = db.queryForList("SELECT outbox_id, event_type, entity_id, payload FROM sync_outbox "
                + "WHERE payload_hash IS NULL ORDER BY outbox_id LIMIT ?", limit);
        int n = 0;
        for (Map<String, Object> r : rows) {
            long id = ((Number) r.get("outbox_id")).longValue();
            String payload = (String) r.get("payload");
            if (payload == null) payload = build((String) r.get("event_type"), ((Number) r.get("entity_id")).longValue());
            n += db.update("UPDATE sync_outbox SET payload = coalesce(payload, ?), payload_hash = ?, sealed_at = ? "
                    + "WHERE outbox_id = ? AND payload_hash IS NULL", payload, sha256(payload),
                    Instant.now().truncatedTo(ChronoUnit.SECONDS).toString(), id);
        }
        return n;
    }

    /** The payload of an event sealed after commit (only SALE_COMPLETED today). */
    public String build(String eventType, long entityId) {
        if (!"SALE_COMPLETED".equals(eventType)) {
            throw new IllegalStateException("No payload builder for " + eventType + " (its trigger writes the snapshot)");
        }
        Map<String, Object> sale = one("SELECT sale_id, store_id, cashier_id, invoice_number, status, subtotal, discount, tax_rate, "
                + "tax, total, created_at, updated_at, completed_at, shift_id, rounding_minor FROM sales WHERE sale_id = ?", entityId);
        if (sale == null || !"COMPLETED".equals(sale.get("status"))) {
            throw new IllegalStateException("Sale " + entityId + " is not a completed sale; its event cannot be sealed");
        }
        // V10: an ILS sale keeps schema 1, byte for byte as before; a foreign-cash sale is schema 2 with its currency
        // and the locked conversion (payment_fx), which the central service validates (C2)
        String currency = db.queryForObject("SELECT cash_currency FROM sales WHERE sale_id = ?", String.class, entityId);
        boolean foreign = !"ILS".equals(currency);
        if (foreign) sale.put("cash_currency", currency);
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("schema", foreign ? 2 : 1);
        out.put("sale", exact(sale));
        List<Map<String, Object>> items = new ArrayList<>();
        for (Map<String, Object> i : db.queryForList("SELECT sale_item_id, product_id, product_name, barcode, quantity, unit_price, "
                + "line_total, unit_cost, package_id, package_name, units_per_package, unit_price_minor FROM sale_items "
                + "WHERE sale_id = ? ORDER BY sale_item_id", entityId)) {
            items.add(exact(i));
        }
        out.put("items", items);
        out.put("payment", exact(one("SELECT payment_id, payment_method, amount, payment_status, paid_at, tendered_minor, change_minor "
                + "FROM payments WHERE sale_id = ?", entityId)));
        out.put("receipt", exact(one("SELECT receipt_id, qr_code_value, issued_at FROM receipts WHERE sale_id = ?", entityId)));
        if (foreign) {
            Map<String, Object> fx = one("SELECT sale_id, store_id, shift_id, currency, tendered_foreign_minor, applied_rate_id, "
                    + "ils_per_unit_ppm, rate_basis, rate_business_date, rate_source_text, published_rate_id, converted_ils_minor, "
                    + "payable_ils_minor, change_ils_minor, created_at FROM payment_fx WHERE sale_id = ?", entityId);
            if (fx == null) throw new IllegalStateException("Foreign-cash sale " + entityId + " has no locked conversion");
            out.put("fx", exact(fx));
        }
        try {
            return json.writeValueAsString(out);
        } catch (Exception e) {
            throw new IllegalStateException("Payload of sale " + entityId + " could not be written", e);
        }
    }

    private Map<String, Object> one(String sql, Object... args) {
        List<Map<String, Object>> r = db.queryForList(sql, args);
        return r.isEmpty() ? null : r.get(0);
    }

    /** Same keys in the same order; REAL values as exact decimal strings (deterministic). */
    private static Map<String, Object> exact(Map<String, Object> row) {
        if (row == null) return null;
        Map<String, Object> m = new LinkedHashMap<>();
        for (Map.Entry<String, Object> e : row.entrySet()) {
            Object v = e.getValue();
            if (v instanceof Double || v instanceof Float) v = BigDecimal.valueOf(((Number) v).doubleValue()).stripTrailingZeros().toPlainString();
            m.put(e.getKey(), v);
        }
        return m;
    }

    public static String sha256(String payload) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(payload.getBytes(StandardCharsets.UTF_8)));
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }
}
