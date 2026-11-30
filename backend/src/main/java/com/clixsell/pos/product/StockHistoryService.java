package com.clixsell.pos.product;

import com.clixsell.pos.common.NotFoundException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.util.List;

/**
 * M5.1: the stock movements of ONE product of the user's store, newest first, built from the records that already
 * exist (no table of its own): manual adjustments (activity_log STOCK_ADJUSTED, with the optional reason), completed
 * sales and returns. Quantities are in pieces: a carton line counts all its pieces. Read only. Times are stored to the
 * second: within one second a return is listed after its sale; other same-second order across sources is approximate.
 */
@Service
@Transactional(readOnly = true)
public class StockHistoryService {

    /** One movement. change: pieces (+ in, − out); quantityAfter only where the record holds it (manual changes). */
    public record Entry(String kind, String at, long change, Long quantityAfter, String user, String reason, String reference) {
    }

    public record History(long productId, String name, int currentQuantity, List<Entry> entries, boolean truncated) {
    }

    static final int LIMIT = 200;

    private final JdbcTemplate db;

    public StockHistoryService(JdbcTemplate db) {
        this.db = db;
    }

    public History of(long storeId, long productId) {
        List<Object[]> p = db.query("SELECT name, quantity FROM products WHERE product_id = ? AND store_id = ?",
                (rs, i) -> new Object[] {rs.getString(1), rs.getInt(2)}, productId, storeId);
        if (p.isEmpty()) throw new NotFoundException("PRODUCT_NOT_FOUND", "Product " + productId + " was not found in this store");
        List<Entry> entries = db.query("""
                SELECT kind, at, change, after, who, reason, ref FROM (
                  SELECT 'ADJUSTED' AS kind, replace(a.created_at, ' ', 'T') AS at,
                         CAST(json_extract(a.details, '$.change') AS INTEGER) AS change,
                         CAST(json_extract(a.details, '$.new') AS INTEGER) AS after,
                         u.full_name AS who, json_extract(a.details, '$.reason') AS reason, NULL AS ref, a.log_id AS k
                    FROM activity_log a JOIN users u ON u.user_id = a.user_id
                   WHERE a.store_id = ? AND a.event_type = 'STOCK_ADJUSTED' AND a.entity_type = 'PRODUCT' AND a.entity_id = ?
                  UNION ALL
                  SELECT 'SOLD', replace(s.completed_at, ' ', 'T'), -(si.quantity * si.units_per_package), NULL,
                         u.full_name, NULL, s.invoice_number, si.sale_item_id
                    FROM sale_items si JOIN sales s ON s.sale_id = si.sale_id JOIN users u ON u.user_id = s.cashier_id
                   WHERE s.store_id = ? AND s.status = 'COMPLETED' AND si.product_id = ?
                  UNION ALL
                  SELECT 'RETURNED', replace(r.return_date, ' ', 'T'), r.quantity * si.units_per_package, NULL,
                         u.full_name, r.reason, s.invoice_number, r.return_id
                    FROM returns r JOIN sale_items si ON si.sale_item_id = r.sale_item_id
                         JOIN sales s ON s.sale_id = r.sale_id JOIN users u ON u.user_id = r.cashier_id
                   WHERE r.store_id = ? AND r.product_id = ?
                ) ORDER BY at DESC,
                  CASE kind WHEN 'RETURNED' THEN 3 WHEN 'SOLD' THEN 2 ELSE 1 END DESC, k DESC LIMIT ?""",
                (rs, i) -> new Entry(rs.getString(1), rs.getString(2), rs.getLong(3),
                        rs.getObject(4) == null ? null : rs.getLong(4), rs.getString(5), rs.getString(6), rs.getString(7)),
                storeId, productId, storeId, productId, storeId, productId, LIMIT + 1);
        boolean more = entries.size() > LIMIT;
        return new History(productId, (String) p.get(0)[0], (Integer) p.get(0)[1],
                more ? entries.subList(0, LIMIT) : entries, more);
    }
}
