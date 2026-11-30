package db.migration;

import org.flywaydb.core.api.migration.BaseJavaMigration;
import org.flywaydb.core.api.migration.Context;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.security.SecureRandom;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeSet;
import java.util.function.IntConsumer;
import java.util.zip.CRC32;

import static db.migration.V7__store_operations.columns;
import static db.migration.V7__store_operations.count;
import static db.migration.V7__store_operations.counts;
import static db.migration.V7__store_operations.exec;
import static db.migration.V7__store_operations.hashes;
import static db.migration.V7__store_operations.objects;
import static db.migration.V7__store_operations.one;
import static db.migration.V7__store_operations.tables;

/**
 * V8 — Offline & Sync: the durable local outbox (SYNC_QUEUE of ERD 3.13) and its initial baseline.
 *
 * <ul>
 *   <li>New tables only: sync_installation (one row), sync_outbox, sync_state (one row), sync_baseline,
 *       sync_attempt_log. No existing table, row, column or trigger is changed (verified by hashes).</li>
 *   <li>Baseline in the migration: ONE transaction inserts a BASELINE event for every existing record, then creates
 *       the live AFTER triggers. Nothing else can write in between (Flyway runs before the app serves; SQLite holds
 *       the write lock), so every record before V8 is a BASELINE event exactly once and every change after it is a
 *       LIVE event: no gap, no overlap.</li>
 *   <li>One installation-wide stream: outbox_id (AUTOINCREMENT, never reused, rows never deleted) with
 *       prev_outbox_id chaining; store_id is kept on every event and never used for ordering.</li>
 *   <li>Payloads are written once: mutable records are snapshotted by the trigger (json_object), immutable
 *       financial aggregates (completed sale + lines + payment + receipt) are sealed after commit by the
 *       application; payload, payload_hash and sealed_at can never change once set.</li>
 *   <li>A partial unique index forbids a second event for the same one-time transition of the same record
 *       (completed sale, return, cash movement, shift opened / closed, cheque recorded / status event, cheque
 *       refund created / decided, purchase-order event, stock adjustment).</li>
 *   <li>Users, password hashes and sessions are never put in the outbox (A1-c).</li>
 * </ul>
 * Same safety procedure as V7: pre-flight, checked VACUUM INTO backup, one transaction, verifyAfter, recovery of a
 * failed attempt (FailedV7AttemptRecovery handles version 8 too). Applied only to disposable databases until merged.
 */
public class V8__sync_outbox extends BaseJavaMigration {

    private static final Logger log = LoggerFactory.getLogger(V8__sync_outbox.class);

    public static final String BACKUP_PREFIX = "clixsell-backup-before-v8-";
    public static final List<String> NEW_TABLES = List.of("sync_installation", "sync_outbox", "sync_state",
            "sync_baseline", "sync_attempt_log");
    static final String NOW = "strftime('%Y-%m-%dT%H:%M:%SZ', 'now')";

    // ── columns put in snapshots (never images, passwords, request keys or idempotency hashes) ─────────
    static final Map<String, List<String>> SNAP = new LinkedHashMap<>();
    static {
        SNAP.put("stores", List.of("store_id", "name", "address", "phone", "status", "tax_rate", "max_discount_percent",
                "guardian_enabled", "require_cash_shift", "cash_rounding_minor", "created_at"));
        SNAP.put("suppliers", List.of("supplier_id", "store_id", "name", "phone", "whatsapp_number", "address", "active"));
        SNAP.put("products", List.of("product_id", "store_id", "supplier_id", "name", "barcode", "category", "selling_price",
                "quantity", "min_stock", "image_name", "created_at", "updated_at", "cost_price"));
        SNAP.put("product_packages", List.of("package_id", "store_id", "product_id", "name", "units_per_package",
                "price_minor", "barcode", "active", "created_at", "updated_at", "version"));
        SNAP.put("cash_drawers", List.of("drawer_id", "store_id", "name", "active", "created_at"));
        SNAP.put("cash_shifts", List.of("shift_id", "store_id", "drawer_id", "cashier_id", "status", "opened_at",
                "opening_cash_minor", "closed_at", "closed_by", "close_kind", "close_reason", "expected_cash_minor",
                "counted_cash_minor", "difference_minor", "closing_note", "version"));
        SNAP.put("sales", List.of("sale_id", "store_id", "cashier_id", "invoice_number", "status", "subtotal", "discount",
                "tax_rate", "tax", "total", "created_at", "updated_at", "completed_at", "shift_id", "rounding_minor"));
        SNAP.put("returns", List.of("return_id", "store_id", "sale_id", "sale_item_id", "product_id", "cashier_id",
                "quantity", "reason", "refund_amount", "refund_method", "return_date", "shift_id", "refund_minor",
                "rounding_minor"));
        SNAP.put("cash_movements", List.of("movement_id", "store_id", "shift_id", "type", "amount_minor", "reason",
                "cheque_refund_id", "created_by", "created_at"));
        SNAP.put("cheques", List.of("cheque_id", "store_id", "sale_id", "payment_id", "cheque_number", "bank_name",
                "amount_minor", "due_date", "notes", "status", "created_by", "created_at", "updated_at", "version"));
        SNAP.put("cheque_events", List.of("event_id", "cheque_id", "store_id", "from_status", "to_status", "to_version",
                "user_id", "created_at", "note"));
        SNAP.put("cheque_refunds", List.of("cheque_refund_id", "store_id", "sale_id", "return_id", "cheque_id",
                "amount_minor", "status", "paid_method", "payout_movement_id", "decided_by", "decided_at", "reason",
                "created_at", "version"));
        SNAP.put("purchase_orders", List.of("order_id", "store_id", "order_number", "supplier_id", "supplier_name", "status",
                "source", "note", "created_by", "created_at", "approved_by", "approved_at", "rejected_by", "rejected_at",
                "rejection_reason", "canceled_by", "canceled_at", "cancel_reason", "canceled_after_contact",
                "message_language", "message_generated_by", "message_generated_at", "sent_marked_by", "sent_marked_at",
                "confirmation_recorded_by", "confirmation_recorded_at", "confirmation_note", "closed_by", "closed_at",
                "version"));
        SNAP.put("purchase_order_items", List.of("item_id", "order_id", "store_id", "product_id", "product_name", "barcode",
                "quantity", "suggested_quantity", "basis", "expected_unit_cost"));
        SNAP.put("purchase_order_events", List.of("event_id", "order_id", "store_id", "user_id", "event_type",
                "from_status", "to_status", "details", "created_at"));
        SNAP.put("activity_log", List.of("log_id", "store_id", "user_id", "event_type", "entity_type", "entity_id",
                "entity_name", "details", "created_at"));
    }

    /** json_object('col', alias.col, ...) for a table's snapshot columns. */
    static String snap(String table, String alias) {
        StringBuilder b = new StringBuilder("json_object(");
        List<String> cols = SNAP.get(table);
        for (int i = 0; i < cols.size(); i++) {
            if (i > 0) b.append(", ");
            b.append('\'').append(cols.get(i)).append("', ").append(alias).append('.').append(cols.get(i));
        }
        return b.append(')').toString();
    }

    static String favorites(String storeExpr) {
        return "json_object('store_id', " + storeExpr + ", 'product_ids', json((SELECT coalesce(json_group_array(product_id), '[]') "
                + "FROM (SELECT product_id FROM product_favorites WHERE store_id = " + storeExpr + " ORDER BY position))))";
    }

    static String purchaseOrderEvent(String e) {
        return "json_object('event', " + snap("purchase_order_events", e) + ", 'order', (SELECT " + snap("purchase_orders", "o")
                + " FROM purchase_orders o WHERE o.order_id = " + e + ".order_id), 'items', json((SELECT coalesce(json_group_array("
                + snap("purchase_order_items", "i") + "), '[]') FROM (SELECT * FROM purchase_order_items WHERE order_id = "
                + e + ".order_id ORDER BY item_id) i)))";
    }

    static final List<String> ENTITY_TYPES = List.of("STORE", "SUPPLIER", "PRODUCT", "PACKAGE", "FAVORITES", "DRAWER",
            "SHIFT", "SALE", "RETURN", "MOVEMENT", "CHEQUE", "CHEQUE_EVENT", "CHEQUE_REFUND", "PURCHASE_ORDER",
            "PO_EVENT", "STOCK_ADJUSTMENT");
    static final List<String> EVENT_TYPES = List.of("STORE_SETTINGS", "SUPPLIER_UPSERT", "PRODUCT_UPSERT", "PRODUCT_DELETED",
            "PACKAGE_UPSERT", "FAVORITES_CHANGED", "DRAWER_UPSERT", "SHIFT_OPENED", "SHIFT_CLOSED", "SALE_COMPLETED",
            "SALE_SUSPENDED", "SALE_CANCELED", "RETURN_RECORDED", "MOVEMENT_RECORDED", "CHEQUE_RECORDED", "CHEQUE_STATUS",
            "CHEQUE_REFUND_CREATED", "CHEQUE_REFUND_DECIDED", "PO_SNAPSHOT", "PO_EVENT", "STOCK_ADJUSTED");
    /** One-time transitions: never two events for the same record. */
    public static final List<String> ONCE = List.of("SALE_COMPLETED", "SALE_CANCELED", "RETURN_RECORDED",
            "MOVEMENT_RECORDED", "SHIFT_OPENED", "SHIFT_CLOSED", "CHEQUE_RECORDED", "CHEQUE_STATUS",
            "CHEQUE_REFUND_CREATED", "CHEQUE_REFUND_DECIDED", "PO_EVENT", "STOCK_ADJUSTED");
    /** Immutable financial aggregates whose payload the application seals after commit (lines exist by then). */
    public static final List<String> SEALED_LATER = List.of("SALE_COMPLETED");

    static String list(List<String> v) {
        StringBuilder b = new StringBuilder();
        for (String s : v) b.append(b.length() == 0 ? "" : ", ").append('\'').append(s).append('\'');
        return b.toString();
    }

    // ── tables and outbox protections ──────────────────────────────────────────────────────────────
    static final List<String> TABLES = List.of(
            """
            CREATE TABLE sync_installation (
                id                       INTEGER PRIMARY KEY CHECK (id = 1),
                installation_id          TEXT    NOT NULL UNIQUE CHECK (length(installation_id) = 32),
                epoch                    INTEGER NOT NULL DEFAULT 1 CHECK (epoch >= 1),
                created_at               TEXT    NOT NULL,
                enabled                  INTEGER NOT NULL DEFAULT 0 CHECK (enabled IN (0, 1)),
                central_url              TEXT    CHECK (central_url IS NULL OR length(central_url) BETWEEN 8 AND 300),
                active_key_id            TEXT    CHECK (active_key_id IS NULL OR length(active_key_id) BETWEEN 8 AND 64),
                baseline_at              TEXT,
                baseline_last_outbox_id  INTEGER NOT NULL DEFAULT 0
            )""",
            "CREATE TRIGGER trg_sync_installation_identity BEFORE UPDATE ON sync_installation "
                    + "WHEN NEW.installation_id IS NOT OLD.installation_id OR NEW.created_at IS NOT OLD.created_at "
                    + "OR NEW.baseline_at IS NOT OLD.baseline_at OR NEW.baseline_last_outbox_id IS NOT OLD.baseline_last_outbox_id "
                    + "OR NEW.epoch < OLD.epoch "
                    + "BEGIN SELECT RAISE(ABORT, 'SYNC_INSTALLATION_IDENTITY'); END",
            "CREATE TRIGGER trg_sync_installation_no_delete BEFORE DELETE ON sync_installation "
                    + "BEGIN SELECT RAISE(ABORT, 'SYNC_INSTALLATION_IDENTITY'); END",
            """
            CREATE TABLE sync_outbox (
                outbox_id       INTEGER PRIMARY KEY AUTOINCREMENT,
                prev_outbox_id  INTEGER NOT NULL CHECK (prev_outbox_id >= 0),
                event_id        TEXT    NOT NULL UNIQUE CHECK (length(event_id) = 32),
                store_id        INTEGER NOT NULL REFERENCES stores (store_id),
                entity_type     TEXT    NOT NULL CHECK (entity_type IN (%s)),
                entity_id       INTEGER NOT NULL,
                event_type      TEXT    NOT NULL CHECK (event_type IN (%s)),
                origin          TEXT    NOT NULL CHECK (origin IN ('BASELINE', 'LIVE')),
                payload         TEXT    CHECK (payload IS NULL OR json_valid(payload)),
                payload_hash    TEXT    CHECK (payload_hash IS NULL OR length(payload_hash) = 64),
                sealed_at       TEXT,
                status          TEXT    NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'SENT', 'ACKED', 'QUARANTINED')),
                attempts        INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
                last_error      TEXT    CHECK (last_error IS NULL OR length(last_error) <= 500),
                next_attempt_at TEXT,
                sent_at         TEXT,
                acked_at        TEXT,
                created_at      TEXT    NOT NULL,
                CHECK ((payload_hash IS NULL) = (sealed_at IS NULL)),
                CHECK (payload_hash IS NULL OR payload IS NOT NULL),
                CHECK (status NOT IN ('ACKED', 'QUARANTINED') OR payload_hash IS NOT NULL)
            )""".formatted(list(ENTITY_TYPES), list(EVENT_TYPES)),
            "CREATE INDEX ix_sync_outbox_status ON sync_outbox (status, outbox_id)",
            "CREATE INDEX ix_sync_outbox_store ON sync_outbox (store_id, status)",
            "CREATE UNIQUE INDEX ux_sync_outbox_once ON sync_outbox (entity_type, entity_id, event_type) WHERE event_type IN ("
                    + list(ONCE) + ")",
            "CREATE TRIGGER trg_sync_outbox_insert BEFORE INSERT ON sync_outbox "
                    + "WHEN NEW.status IS NOT 'PENDING' OR NEW.attempts IS NOT 0 OR NEW.sent_at IS NOT NULL OR NEW.acked_at IS NOT NULL "
                    + "OR (NEW.payload_hash IS NOT NULL) "
                    + "OR (NEW.origin = 'LIVE' AND NEW.prev_outbox_id IS NOT (SELECT coalesce(max(outbox_id), 0) FROM sync_outbox)) "
                    + "BEGIN SELECT RAISE(ABORT, 'SYNC_OUTBOX_BAD_INSERT'); END",
            // status: PENDING -> SENT -> ACKED; SENT -> PENDING (restart / failure); PENDING|SENT -> QUARANTINED|ACKED
            "CREATE TRIGGER trg_sync_outbox_status BEFORE UPDATE OF status ON sync_outbox "
                    + "WHEN NEW.status IS NOT OLD.status AND NOT ("
                    + "(OLD.status = 'PENDING' AND NEW.status IN ('SENT', 'ACKED', 'QUARANTINED')) "
                    + "OR (OLD.status = 'SENT' AND NEW.status IN ('PENDING', 'ACKED', 'QUARANTINED'))) "
                    + "BEGIN SELECT RAISE(ABORT, 'SYNC_STATUS_NOT_ALLOWED'); END",
            "CREATE TRIGGER trg_sync_outbox_no_delete BEFORE DELETE ON sync_outbox "
                    + "BEGIN SELECT RAISE(ABORT, 'SYNC_OUTBOX_NO_DELETE'); END",
            """
            CREATE TABLE sync_state (
                id                     INTEGER PRIMARY KEY CHECK (id = 1),
                last_acked_outbox_id   INTEGER NOT NULL DEFAULT 0 CHECK (last_acked_outbox_id >= 0),
                last_success_at        TEXT,
                last_attempt_at        TEXT,
                last_error_code        TEXT,
                last_error             TEXT    CHECK (last_error IS NULL OR length(last_error) <= 500),
                consecutive_failures   INTEGER NOT NULL DEFAULT 0 CHECK (consecutive_failures >= 0),
                blocked_outbox_id      INTEGER
            )""",
            "CREATE TRIGGER trg_sync_state_ack_forward BEFORE UPDATE OF last_acked_outbox_id ON sync_state "
                    + "WHEN NEW.last_acked_outbox_id < OLD.last_acked_outbox_id "
                    + "BEGIN SELECT RAISE(ABORT, 'SYNC_ACK_BACKWARDS'); END",
            """
            CREATE TABLE sync_baseline (
                epoch         INTEGER NOT NULL,
                store_id      INTEGER NOT NULL REFERENCES stores (store_id),
                entity_type   TEXT    NOT NULL,
                event_type    TEXT    NOT NULL,
                record_count  INTEGER NOT NULL CHECK (record_count >= 0),
                PRIMARY KEY (epoch, store_id, entity_type, event_type)
            )""",
            """
            CREATE TABLE sync_attempt_log (
                attempt_id      INTEGER PRIMARY KEY AUTOINCREMENT,
                started_at      TEXT    NOT NULL,
                finished_at     TEXT,
                from_outbox_id  INTEGER,
                to_outbox_id    INTEGER,
                http_status     INTEGER,
                result          TEXT    NOT NULL CHECK (result IN ('OK', 'PARTIAL', 'BLOCKED', 'QUARANTINE', 'NETWORK', 'REFUSED', 'ERROR')),
                error_code      TEXT,
                acked_up_to     INTEGER
            )""",
            "CREATE TRIGGER trg_sync_attempt_append_only BEFORE UPDATE OF attempt_id, started_at ON sync_attempt_log "
                    + "BEGIN SELECT RAISE(ABORT, 'SYNC_ATTEMPT_APPEND_ONLY'); END",
            "CREATE TRIGGER trg_sync_attempt_no_delete BEFORE DELETE ON sync_attempt_log "
                    + "BEGIN SELECT RAISE(ABORT, 'SYNC_ATTEMPT_APPEND_ONLY'); END");


    /** Created after the baseline (its prev_outbox_id pass): identity and sealed payload never change. */
    static final List<String> PROTECT = List.of(
            "CREATE TRIGGER trg_sync_outbox_immutable BEFORE UPDATE ON sync_outbox "
                    + "WHEN NEW.outbox_id IS NOT OLD.outbox_id OR NEW.prev_outbox_id IS NOT OLD.prev_outbox_id "
                    + "OR NEW.event_id IS NOT OLD.event_id OR NEW.store_id IS NOT OLD.store_id "
                    + "OR NEW.entity_type IS NOT OLD.entity_type OR NEW.entity_id IS NOT OLD.entity_id "
                    + "OR NEW.event_type IS NOT OLD.event_type OR NEW.origin IS NOT OLD.origin OR NEW.created_at IS NOT OLD.created_at "
                    + "OR (OLD.payload IS NOT NULL AND NEW.payload IS NOT OLD.payload) "
                    + "OR (OLD.payload_hash IS NOT NULL AND NEW.payload_hash IS NOT OLD.payload_hash) "
                    + "OR (OLD.sealed_at IS NOT NULL AND NEW.sealed_at IS NOT OLD.sealed_at) "
                    + "BEGIN SELECT RAISE(ABORT, 'SYNC_PAYLOAD_SEALED'); END");

    // ── live events: AFTER triggers writing ONLY to sync_outbox ────────────────────────────────────
    static String live(String name, String timing, String table, String when, String storeExpr, String entityType,
                       String idExpr, String eventType, String payload) {
        return "CREATE TRIGGER trg_sync_" + name + " AFTER " + timing + " ON " + table + (when == null ? "" : " WHEN " + when)
                + " BEGIN INSERT INTO sync_outbox (prev_outbox_id, event_id, store_id, entity_type, entity_id, event_type, origin, "
                + "payload, created_at) VALUES ((SELECT coalesce(max(outbox_id), 0) FROM sync_outbox), lower(hex(randomblob(16))), "
                + storeExpr + ", '" + entityType + "', " + idExpr + ", '" + eventType + "', 'LIVE', " + payload + ", " + NOW + "); END";
    }

    static String changed(String table, List<String> cols) {
        StringBuilder b = new StringBuilder("(");
        for (int i = 0; i < cols.size(); i++) {
            if (i > 0) b.append(" OR ");
            b.append("NEW.").append(cols.get(i)).append(" IS NOT OLD.").append(cols.get(i));
        }
        return b.append(')').toString();
    }

    static final List<String> STORE_SETTINGS = List.of("name", "address", "phone", "status", "tax_rate",
            "max_discount_percent", "guardian_enabled", "require_cash_shift", "cash_rounding_minor");
    static final List<String> PRODUCT_COLS = List.of("supplier_id", "name", "barcode", "category", "selling_price",
            "quantity", "min_stock", "image_name", "cost_price");

    static List<String> liveTriggers() {
        List<String> t = new ArrayList<>();
        t.add(live("store_settings", "UPDATE", "stores", changed("stores", STORE_SETTINGS), "NEW.store_id", "STORE",
                "NEW.store_id", "STORE_SETTINGS", snap("stores", "NEW")));
        t.add(live("supplier_insert", "INSERT", "suppliers", null, "NEW.store_id", "SUPPLIER", "NEW.supplier_id",
                "SUPPLIER_UPSERT", snap("suppliers", "NEW")));
        t.add(live("supplier_update", "UPDATE", "suppliers", changed("suppliers", List.of("name", "phone", "whatsapp_number",
                "address", "active")), "NEW.store_id", "SUPPLIER", "NEW.supplier_id", "SUPPLIER_UPSERT", snap("suppliers", "NEW")));
        t.add(live("product_insert", "INSERT", "products", null, "NEW.store_id", "PRODUCT", "NEW.product_id",
                "PRODUCT_UPSERT", snap("products", "NEW")));
        t.add(live("product_update", "UPDATE", "products", changed("products", PRODUCT_COLS), "NEW.store_id", "PRODUCT",
                "NEW.product_id", "PRODUCT_UPSERT", snap("products", "NEW")));
        t.add(live("product_delete", "DELETE", "products", null, "OLD.store_id", "PRODUCT", "OLD.product_id",
                "PRODUCT_DELETED", "json_object('product_id', OLD.product_id, 'store_id', OLD.store_id, 'name', OLD.name, "
                        + "'barcode', OLD.barcode)"));
        t.add(live("package_insert", "INSERT", "product_packages", null, "NEW.store_id", "PACKAGE", "NEW.package_id",
                "PACKAGE_UPSERT", snap("product_packages", "NEW")));
        t.add(live("package_update", "UPDATE", "product_packages", changed("product_packages", List.of("name",
                "units_per_package", "price_minor", "barcode", "active", "version")), "NEW.store_id", "PACKAGE",
                "NEW.package_id", "PACKAGE_UPSERT", snap("product_packages", "NEW")));
        t.add(live("favorites_insert", "INSERT", "product_favorites", null, "NEW.store_id", "FAVORITES", "NEW.store_id",
                "FAVORITES_CHANGED", favorites("NEW.store_id")));
        t.add(live("favorites_update", "UPDATE", "product_favorites", null, "NEW.store_id", "FAVORITES", "NEW.store_id",
                "FAVORITES_CHANGED", favorites("NEW.store_id")));
        t.add(live("favorites_delete", "DELETE", "product_favorites", null, "OLD.store_id", "FAVORITES", "OLD.store_id",
                "FAVORITES_CHANGED", favorites("OLD.store_id")));
        t.add(live("drawer_insert", "INSERT", "cash_drawers", null, "NEW.store_id", "DRAWER", "NEW.drawer_id",
                "DRAWER_UPSERT", snap("cash_drawers", "NEW")));
        t.add(live("drawer_update", "UPDATE", "cash_drawers", changed("cash_drawers", List.of("name", "active")),
                "NEW.store_id", "DRAWER", "NEW.drawer_id", "DRAWER_UPSERT", snap("cash_drawers", "NEW")));
        t.add(live("shift_opened", "INSERT", "cash_shifts", null, "NEW.store_id", "SHIFT", "NEW.shift_id",
                "SHIFT_OPENED", snap("cash_shifts", "NEW")));
        t.add(live("shift_closed", "UPDATE OF status", "cash_shifts", "NEW.status = 'CLOSED' AND OLD.status IS NOT 'CLOSED'",
                "NEW.store_id", "SHIFT", "NEW.shift_id", "SHIFT_CLOSED", snap("cash_shifts", "NEW")));
        // completed sales: sealed by the application after commit (lines, payment and receipt exist by then)
        t.add(live("sale_completed_insert", "INSERT", "sales", "NEW.status = 'COMPLETED'", "NEW.store_id", "SALE",
                "NEW.sale_id", "SALE_COMPLETED", "NULL"));
        t.add(live("sale_completed_update", "UPDATE OF status", "sales", "NEW.status = 'COMPLETED' AND OLD.status IS NOT 'COMPLETED'",
                "NEW.store_id", "SALE", "NEW.sale_id", "SALE_COMPLETED", "NULL"));
        // A1-b: suspended / canceled invoices (header only: a suspended invoice's lines may still change)
        t.add(live("sale_suspended_insert", "INSERT", "sales", "NEW.status = 'SUSPENDED'", "NEW.store_id", "SALE",
                "NEW.sale_id", "SALE_SUSPENDED", snap("sales", "NEW")));
        t.add(live("sale_suspended_update", "UPDATE", "sales", "NEW.status = 'SUSPENDED' AND (OLD.status IS NOT 'SUSPENDED' "
                + "OR NEW.total IS NOT OLD.total OR NEW.updated_at IS NOT OLD.updated_at)", "NEW.store_id", "SALE",
                "NEW.sale_id", "SALE_SUSPENDED", snap("sales", "NEW")));
        t.add(live("sale_canceled", "UPDATE OF status", "sales", "NEW.status = 'CANCELED' AND OLD.status IS NOT 'CANCELED'",
                "NEW.store_id", "SALE", "NEW.sale_id", "SALE_CANCELED", snap("sales", "NEW")));
        t.add(live("return_recorded", "INSERT", "returns", null, "NEW.store_id", "RETURN", "NEW.return_id",
                "RETURN_RECORDED", snap("returns", "NEW")));
        t.add(live("movement_recorded", "INSERT", "cash_movements", null, "NEW.store_id", "MOVEMENT", "NEW.movement_id",
                "MOVEMENT_RECORDED", snap("cash_movements", "NEW")));
        t.add(live("cheque_recorded", "INSERT", "cheques", null, "NEW.store_id", "CHEQUE", "NEW.cheque_id",
                "CHEQUE_RECORDED", snap("cheques", "NEW")));
        t.add(live("cheque_status", "INSERT", "cheque_events", null, "NEW.store_id", "CHEQUE_EVENT", "NEW.event_id",
                "CHEQUE_STATUS", snap("cheque_events", "NEW")));
        t.add(live("cheque_refund_created", "INSERT", "cheque_refunds", null, "NEW.store_id", "CHEQUE_REFUND",
                "NEW.cheque_refund_id", "CHEQUE_REFUND_CREATED", snap("cheque_refunds", "NEW")));
        t.add(live("cheque_refund_decided", "UPDATE OF status", "cheque_refunds", "NEW.status IS NOT OLD.status",
                "NEW.store_id", "CHEQUE_REFUND", "NEW.cheque_refund_id", "CHEQUE_REFUND_DECIDED", snap("cheque_refunds", "NEW")));
        t.add(live("po_event", "INSERT", "purchase_order_events", null, "NEW.store_id", "PO_EVENT", "NEW.event_id",
                "PO_EVENT", purchaseOrderEvent("NEW")));
        // A1-d: stock adjustments from the activity log
        t.add(live("stock_adjusted", "INSERT", "activity_log", "NEW.event_type = 'STOCK_ADJUSTED'", "NEW.store_id",
                "STOCK_ADJUSTMENT", "NEW.log_id", "STOCK_ADJUSTED", snap("activity_log", "NEW")));
        return t;
    }

    // ── baseline: one BASELINE event per existing record, in a fixed order ────────────────────────
    record Base(String entityType, String eventType, String table, String idCol, String storeExpr, String payload,
                String where, String order) {
    }

    static List<Base> baseline() {
        List<Base> b = new ArrayList<>();
        b.add(new Base("STORE", "STORE_SETTINGS", "stores x", "x.store_id", "x.store_id", snap("stores", "x"), null, "x.store_id"));
        b.add(new Base("SUPPLIER", "SUPPLIER_UPSERT", "suppliers x", "x.supplier_id", "x.store_id", snap("suppliers", "x"), null, "x.supplier_id"));
        b.add(new Base("PRODUCT", "PRODUCT_UPSERT", "products x", "x.product_id", "x.store_id", snap("products", "x"), null, "x.product_id"));
        b.add(new Base("PACKAGE", "PACKAGE_UPSERT", "product_packages x", "x.package_id", "x.store_id", snap("product_packages", "x"), null, "x.package_id"));
        b.add(new Base("FAVORITES", "FAVORITES_CHANGED", "stores x", "x.store_id", "x.store_id", favorites("x.store_id"),
                "EXISTS (SELECT 1 FROM product_favorites f WHERE f.store_id = x.store_id)", "x.store_id"));
        b.add(new Base("DRAWER", "DRAWER_UPSERT", "cash_drawers x", "x.drawer_id", "x.store_id", snap("cash_drawers", "x"), null, "x.drawer_id"));
        b.add(new Base("SHIFT", "SHIFT_CLOSED", "cash_shifts x", "x.shift_id", "x.store_id", snap("cash_shifts", "x"), "x.status = 'CLOSED'", "x.shift_id"));
        b.add(new Base("SHIFT", "SHIFT_OPENED", "cash_shifts x", "x.shift_id", "x.store_id", snap("cash_shifts", "x"), "x.status = 'OPEN'", "x.shift_id"));
        b.add(new Base("SALE", "SALE_COMPLETED", "sales x", "x.sale_id", "x.store_id", "NULL", "x.status = 'COMPLETED'", "x.sale_id"));
        b.add(new Base("SALE", "SALE_SUSPENDED", "sales x", "x.sale_id", "x.store_id", snap("sales", "x"), "x.status = 'SUSPENDED'", "x.sale_id"));
        b.add(new Base("SALE", "SALE_CANCELED", "sales x", "x.sale_id", "x.store_id", snap("sales", "x"), "x.status = 'CANCELED'", "x.sale_id"));
        b.add(new Base("RETURN", "RETURN_RECORDED", "returns x", "x.return_id", "x.store_id", snap("returns", "x"), null, "x.return_id"));
        b.add(new Base("MOVEMENT", "MOVEMENT_RECORDED", "cash_movements x", "x.movement_id", "x.store_id", snap("cash_movements", "x"), null, "x.movement_id"));
        b.add(new Base("CHEQUE", "CHEQUE_RECORDED", "cheques x", "x.cheque_id", "x.store_id", snap("cheques", "x"), null, "x.cheque_id"));
        b.add(new Base("CHEQUE_EVENT", "CHEQUE_STATUS", "cheque_events x", "x.event_id", "x.store_id", snap("cheque_events", "x"), null, "x.event_id"));
        b.add(new Base("CHEQUE_REFUND", "CHEQUE_REFUND_CREATED", "cheque_refunds x", "x.cheque_refund_id", "x.store_id", snap("cheque_refunds", "x"), null, "x.cheque_refund_id"));
        b.add(new Base("CHEQUE_REFUND", "CHEQUE_REFUND_DECIDED", "cheque_refunds x", "x.cheque_refund_id", "x.store_id", snap("cheque_refunds", "x"), "x.status <> 'PENDING'", "x.cheque_refund_id"));
        b.add(new Base("PURCHASE_ORDER", "PO_SNAPSHOT", "purchase_orders x", "x.order_id", "x.store_id",
                "json_object('order', " + snap("purchase_orders", "x") + ", 'items', json((SELECT coalesce(json_group_array("
                        + snap("purchase_order_items", "i") + "), '[]') FROM (SELECT * FROM purchase_order_items WHERE order_id = x.order_id "
                        + "ORDER BY item_id) i)))", null, "x.order_id"));
        b.add(new Base("PO_EVENT", "PO_EVENT", "purchase_order_events x", "x.event_id", "x.store_id",
                "json_object('event', " + snap("purchase_order_events", "x") + ")", null, "x.event_id"));
        b.add(new Base("STOCK_ADJUSTMENT", "STOCK_ADJUSTED", "activity_log x", "x.log_id", "x.store_id", snap("activity_log", "x"),
                "x.event_type = 'STOCK_ADJUSTED'", "x.log_id"));
        return b;
    }

    static String baselineInsert(Base b) {
        return "INSERT INTO sync_outbox (prev_outbox_id, event_id, store_id, entity_type, entity_id, event_type, origin, payload, created_at) "
                + "SELECT 0, lower(hex(randomblob(16))), " + b.storeExpr() + ", '" + b.entityType() + "', " + b.idCol() + ", '"
                + b.eventType() + "', 'BASELINE', " + b.payload() + ", " + NOW + " FROM " + b.table()
                + (b.where() == null ? "" : " WHERE " + b.where()) + " ORDER BY " + b.order();
    }

    static String baselineCount(Base b) {
        return "SELECT COUNT(*) FROM " + b.table() + (b.where() == null ? "" : " WHERE " + b.where());
    }

    /** Fixed checksum of the whole definition: any edit after release is caught by Flyway validation. */
    @Override
    public Integer getChecksum() {
        CRC32 crc = new CRC32();
        List<String> all = new ArrayList<>(TABLES);
        all.addAll(PROTECT);
        all.addAll(liveTriggers());
        for (Base b : baseline()) all.add(baselineInsert(b));
        for (String s : all) crc.update(s.getBytes(StandardCharsets.UTF_8));
        return (int) crc.getValue();
    }

    @Override
    public boolean canExecuteInTransaction() {
        return false; // VACUUM INTO (the backup) cannot run inside a transaction
    }

    public record Outcome(Path backup, long baselineEvents, long millis) {
    }

    public static final class BackupFailed extends IllegalStateException {
        BackupFailed(String m, Throwable cause) { super(m, cause); }
    }

    @Override
    public void migrate(Context context) throws Exception {
        Connection c = context.getConnection();
        String file = one(c, "SELECT file FROM pragma_database_list WHERE name = 'main'");
        Path dbFile = file == null || file.isBlank() ? null : Path.of(file);
        Outcome o = apply(c, dbFile, null, null);
        if (o.backup() != null) log.info("Database backup written and checked: {}", o.backup());
        log.info("V8 sync outbox added: {} baseline events in {} ms; existing rows kept unchanged", o.baselineEvents(), o.millis());
    }

    /** Tests: run on a disposable database file with its own connection. */
    public static Outcome migrate(Path dbFile, IntConsumer afterStep, String backupName) throws Exception {
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + dbFile + "?foreign_keys=on")) {
            return apply(c, dbFile, afterStep, backupName);
        }
    }

    static Outcome apply(Connection c, Path dbFile, IntConsumer afterStep, String backupName) throws Exception {
        long start = System.nanoTime();
        preflight(c);
        List<String> tables = tables(c);
        Map<String, List<String>> columns = new LinkedHashMap<>();
        for (String t : tables) columns.put(t, columns(c, t));
        Map<String, Long> rows = counts(c, tables);
        Map<String, String> hashes = hashes(c, columns);
        TreeSet<String> objects = objects(c);

        Path backup = null;
        if (rows.values().stream().anyMatch(n -> n > 0)) {
            if (dbFile == null) throw new BackupFailed("The database has data but no file to back up next to; nothing was changed", null);
            backup = dbFile.toAbsolutePath().getParent().resolve(backupName != null ? backupName : backupName());
            try {
                V7__store_operations.writeBackup(c, backup, rows, hashes, columns);
            } catch (Exception e) {
                throw new BackupFailed("Backup failed; the database was not changed: " + e.getMessage(), e);
            }
        }

        boolean autoCommit = c.getAutoCommit();
        c.setAutoCommit(false);
        long events;
        try {
            int step = 0;
            for (String s : TABLES) { exec(c, s); if (afterStep != null) afterStep.accept(step++); }
            exec(c, "INSERT INTO sync_state (id) VALUES (1)");
            // baseline (the table is empty and nothing else writes: ids are 1..N)
            for (Base b : baseline()) {
                exec(c, baselineInsert(b));
                if (afterStep != null) afterStep.accept(step++);
            }
            exec(c, "UPDATE sync_outbox SET prev_outbox_id = outbox_id - 1");
            for (String p : PROTECT) exec(c, p);
            events = count(c, "SELECT COUNT(*) FROM sync_outbox");
            exec(c, "INSERT INTO sync_baseline (epoch, store_id, entity_type, event_type, record_count) "
                    + "SELECT 1, store_id, entity_type, event_type, COUNT(*) FROM sync_outbox GROUP BY store_id, entity_type, event_type");
            byte[] id = new byte[16];
            new SecureRandom().nextBytes(id);
            exec(c, "INSERT INTO sync_installation (id, installation_id, epoch, created_at, baseline_at, baseline_last_outbox_id) "
                    + "VALUES (1, '" + HexFormat.of().formatHex(id) + "', 1, " + NOW + ", " + NOW + ", " + events + ")");
            // live triggers last: from here on every change is a LIVE event
            for (String s : liveTriggers()) { exec(c, s); if (afterStep != null) afterStep.accept(step++); }
            verifyAfter(c, rows, hashes, columns, objects, events);
            c.commit();
        } catch (Exception e) {
            c.rollback();
            throw e;
        } finally {
            c.setAutoCommit(autoCommit);
        }
        return new Outcome(backup, events, (System.nanoTime() - start) / 1_000_000);
    }

    static String backupName() {
        byte[] r = new byte[4];
        new SecureRandom().nextBytes(r);
        return BACKUP_PREFIX + LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss-SSS"))
                + "-" + HexFormat.of().formatHex(r) + ".db";
    }

    /** Stops before ANY change (no backup, no schema) unless this is a sound V7 database. */
    static void preflight(Connection c) throws SQLException {
        if (!"ok".equalsIgnoreCase(one(c, "PRAGMA integrity_check"))) {
            throw new IllegalStateException("Integrity check failed; nothing was changed");
        }
        if (count(c, "SELECT COUNT(*) FROM pragma_foreign_key_check") > 0) {
            throw new IllegalStateException("Broken references in the database; nothing was changed");
        }
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'flyway_schema_history'") > 0) {
            String v = one(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1");
            if (!"7".equals(v)) throw new IllegalStateException("Database schema is at version " + v + ", not 7; nothing was changed");
        }
        for (String t : NEW_TABLES) {
            if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = '" + t + "'") > 0) {
                throw new IllegalStateException("Table " + t + " already exists; nothing was changed");
            }
        }
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'trg_sync_%'") > 0) {
            throw new IllegalStateException("A sync trigger already exists; nothing was changed");
        }
    }

    static void verifyAfter(Connection c, Map<String, Long> rows, Map<String, String> hashes,
                            Map<String, List<String>> columns, TreeSet<String> objectsBefore, long events) throws Exception {
        if (!counts(c, rows.keySet()).equals(rows)) throw new IllegalStateException("Row counts changed; rolled back");
        if (!hashes(c, columns).equals(hashes)) throw new IllegalStateException("Existing data changed; rolled back");
        TreeSet<String> now = objects(c);
        for (String o : objectsBefore) if (!now.contains(o)) throw new IllegalStateException("Lost " + o + "; rolled back");
        // baseline complete: one event per record, per kind
        for (Base b : baseline()) {
            long want = count(c, baselineCount(b));
            long got = count(c, "SELECT COUNT(*) FROM sync_outbox WHERE origin = 'BASELINE' AND entity_type = '" + b.entityType()
                    + "' AND event_type = '" + b.eventType() + "'");
            if (want != got) throw new IllegalStateException("Baseline " + b.eventType() + ": " + got + " events for " + want + " records; rolled back");
        }
        if (events > 0 && (count(c, "SELECT min(outbox_id) FROM sync_outbox") != 1 || count(c, "SELECT max(outbox_id) FROM sync_outbox") != events
                || count(c, "SELECT COUNT(*) FROM sync_outbox WHERE prev_outbox_id <> outbox_id - 1") != 0)) {
            throw new IllegalStateException("Baseline sequence is not contiguous; rolled back");
        }
        if (count(c, "SELECT COUNT(*) FROM sync_outbox WHERE payload IS NULL AND event_type NOT IN (" + list(SEALED_LATER) + ")") != 0) {
            throw new IllegalStateException("A snapshot event has no payload; rolled back");
        }
        if (count(c, "SELECT COUNT(*) FROM sync_outbox WHERE status <> 'PENDING' OR payload_hash IS NOT NULL") != 0) {
            throw new IllegalStateException("Baseline events must start PENDING and unsealed; rolled back");
        }
        if (count(c, "SELECT COUNT(*) FROM pragma_foreign_key_check") > 0) throw new IllegalStateException("Broken references; rolled back");
        if (!"ok".equalsIgnoreCase(one(c, "PRAGMA quick_check"))) throw new IllegalStateException("quick_check failed; rolled back");
    }

    /**
     * True when the schema history holds a FAILED version 8 attempt and none of V8's tables or triggers exist (the V8
     * transaction rolls back completely; Flyway still records the attempt). Only then may that row be removed.
     */
    public static boolean failedAttemptLeftNoChanges(Connection c, String historyTable) throws SQLException {
        String h = '"' + historyTable.replace("\"", "\"\"") + '"';
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = '" + historyTable.replace("'", "''") + "'") == 0) return false;
        if (count(c, "SELECT COUNT(*) FROM " + h + " WHERE version = '8' AND success = 0") == 0) return false;
        if (count(c, "SELECT COUNT(*) FROM " + h + " WHERE success = 1 AND CAST(version AS INTEGER) >= 8") > 0) return false;
        for (String t : NEW_TABLES) if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = '" + t + "'") > 0) return false;
        return count(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'trg_sync_%'") == 0;
    }
}
