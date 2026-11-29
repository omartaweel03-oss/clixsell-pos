package com.clixsell.pos.v8;

import com.clixsell.pos.config.FailedV7AttemptRecovery;
import db.migration.V7__store_operations;
import db.migration.V8__sync_outbox;
import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.stream.Stream;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * V8 (Offline & Sync outbox) on disposable V7 databases with representative history: baseline completeness (one
 * BASELINE event per record, no gap, contiguous chain), untouched history (hashes), verified backup, live events
 * after V8 (LIVE, chained, atomic with their transaction), one-time transitions, immutable sealed payloads, status
 * rules, pre-flight refusal (F1), in-transaction failure + recovery (F2), and the Flyway path (runs once).
 */
public class V8MigrationValidationTest {

    @TempDir
    Path dir;
    private Path db;

    @BeforeEach
    void newV7Database() throws Exception {
        db = dir.resolve("clixsell.db");
        Flyway.configure().dataSource(url(), null, null).locations("classpath:db/migration")
                .baselineOnMigrate(true).baselineVersion("1").target("6").load().migrate();
    }

    private String url() {
        return "jdbc:sqlite:" + db + "?foreign_keys=on";
    }

    private Connection open() throws SQLException {
        return DriverManager.getConnection(url());
    }

    private static void sql(Connection c, String... statements) throws SQLException {
        try (Statement s = c.createStatement()) {
            for (String q : statements) s.execute(q);
        }
    }

    private static long n(Connection c, String q) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(q)) {
            r.next();
            return r.getLong(1);
        }
    }

    private static String one(Connection c, String q) throws SQLException {
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(q)) {
            return r.next() ? r.getString(1) : null;
        }
    }

    /** Two stores, users of every role, suppliers, products, sales of every status and method, returns, logs, a PO. */
    private void fillV6() throws SQLException {
        try (Connection c = open()) {
            sql(c,
                "INSERT INTO stores (store_id, name, status, created_at, guardian_enabled, next_invoice_number) VALUES "
                        + "(1, 'Shini', 'ACTIVE', '2026-11-01T09:00:00', 1, 7), (2, 'Neshan', 'ACTIVE', '2026-11-01T09:00:00', 0, 2)",
                "INSERT INTO users (user_id, store_id, username, full_name, password_hash, role, status, created_at) VALUES "
                        + "(1, NULL, 'sysadmin', 'System', 'x', 'SYSTEM_ADMIN', 'ACTIVE', '2026-11-01T09:00:00'),"
                        + "(4, 1, 'shini.admin', 'Ahmad', 'x', 'STORE_ADMIN', 'ACTIVE', '2026-11-01T09:00:00'),"
                        + "(5, 1, 'shini.cashier', 'Lina', 'x', 'CASHIER', 'ACTIVE', '2026-11-01T09:00:00'),"
                        + "(7, 1, 'shini.cashier2', 'Sami', 'x', 'CASHIER', 'ACTIVE', '2026-11-01T09:00:00'),"
                        + "(8, 2, 'neshan.admin', 'Huda', 'x', 'STORE_ADMIN', 'ACTIVE', '2026-11-01T09:00:00'),"
                        + "(6, 2, 'neshan.cashier', 'Rana', 'x', 'CASHIER', 'ACTIVE', '2026-11-01T09:00:00')",
                "INSERT INTO user_sessions (user_id, token_hash, created_at, expires_at) VALUES "
                        + "(4, 'h1', '2026-11-20T09:00:00', '2026-11-30T09:00:00')",
                "INSERT INTO suppliers (supplier_id, store_id, name, phone, whatsapp_number, address) VALUES "
                        + "(1, 1, 'Dairy Co', '02-1234567', '970599000001', 'Nablus'), (2, 2, 'Juice Co', NULL, NULL, NULL)",
                """
                INSERT INTO products (product_id, store_id, supplier_id, name, barcode, category, selling_price,
                                      quantity, min_stock, created_at, updated_at, cost_price) VALUES
                  (1, 1, 1, 'Water 1.5L', '11111111', 'beverages', 2, 240, 24, '2026-11-01T09:00:00', '2026-11-01T09:00:00', 1.1),
                  (2, 1, 1, 'Milk', '22222222', 'dairy', 5, 20, 5, '2026-11-01T09:00:00', '2026-11-01T09:00:00', 3.2),
                  (3, 2, 2, 'Juice', '33333333', 'beverages', 8, 9, 2, '2026-11-01T09:00:00', '2026-11-01T09:00:00', 5)""",
                """
                INSERT INTO sales (sale_id, store_id, cashier_id, invoice_number, status, subtotal, discount, tax_rate,
                                   tax, total, created_at, updated_at, completed_at) VALUES
                  (1, 1, 5, 'INV-000001', 'COMPLETED', 12, 1, 16, 1.76, 12.76, '2026-11-02T10:00:00', '2026-11-02T10:00:00', '2026-11-02T10:00:00'),
                  (2, 1, 5, 'INV-000002', 'COMPLETED', 10, 0, 16, 1.6, 11.6, '2026-11-02T11:00:00', '2026-11-02T11:00:00', '2026-11-02T11:00:00'),
                  (3, 1, 7, 'INV-000003', 'COMPLETED', 5, 0, 16, 0.8, 5.8, '2026-11-02T12:00:00', '2026-11-02T12:00:00', '2026-11-02T12:00:00'),
                  (4, 1, 7, 'INV-000004', 'COMPLETED', 2, 0, 16, 0.32, 2.32, '2026-11-02T13:00:00', '2026-11-02T13:00:00', '2026-11-02T13:00:00'),
                  (5, 1, 5, 'INV-000005', 'SUSPENDED', 5, 0, 16, 0.8, 5.8, '2026-11-03T10:00:00', '2026-11-03T10:00:00', NULL),
                  (6, 1, 5, 'INV-000006', 'CANCELED', 2, 0, 16, 0.32, 2.32, '2026-11-03T11:00:00', '2026-11-03T11:00:00', NULL),
                  (7, 2, 6, 'INV-000001', 'COMPLETED', 8, 0, 16, 1.28, 9.28, '2026-11-02T12:00:00', '2026-11-02T12:00:00', '2026-11-02T12:00:00')""",
                """
                INSERT INTO sale_items (sale_item_id, sale_id, product_id, product_name, barcode, quantity, unit_price,
                                        line_total, returned_quantity, unit_cost) VALUES
                  (1, 1, 2, 'Milk', '22222222', 2, 5, 10, 1, 3.2),
                  (2, 1, NULL, 'Deleted Labneh', '99999999', 1, 2, 2, 0, NULL),
                  (3, 2, 2, 'Milk', '22222222', 2, 5, 10, 0, 3.2),
                  (4, 3, 2, 'Milk', '22222222', 1, 5, 5, 0, 3.2),
                  (5, 4, 1, 'Water 1.5L', '11111111', 1, 2, 2, 0, 1.1),
                  (6, 5, 2, 'Milk', '22222222', 1, 5, 5, 0, NULL),
                  (7, 6, 1, 'Water 1.5L', '11111111', 1, 2, 2, 0, NULL),
                  (8, 7, 3, 'Juice', '33333333', 1, 8, 8, 0, 5)""",
                // a deleted payment row earlier: AUTOINCREMENT high-water mark (12) above the max id (11)
                "INSERT INTO payments (payment_id, sale_id, payment_method, amount, payment_status, paid_at) VALUES "
                        + "(8, 1, 'CASH', 12.76, 'PAID', '2026-11-02T10:00:00'), (9, 2, 'CARD', 11.6, 'PAID', '2026-11-02T11:00:00'),"
                        + "(10, 3, 'WALLET', 5.8, 'PAID', '2026-11-02T12:00:00'), (11, 4, 'BANK_TRANSFER', 2.32, 'PAID', '2026-11-02T13:00:00'),"
                        + "(12, 7, 'CARD', 9.28, 'PAID', '2026-11-02T12:00:00')",
                "UPDATE sqlite_sequence SET seq = 20 WHERE name = 'payments'",
                "INSERT INTO receipts (sale_id, qr_code_value, issued_at) VALUES (1, 'CLIXSELL-0001', '2026-11-02T10:00:00'),"
                        + "(2, 'CLIXSELL-0002', '2026-11-02T11:00:00'), (7, 'CLIXSELL-0003', '2026-11-02T12:00:00')",
                "INSERT INTO returns (store_id, sale_id, sale_item_id, product_id, cashier_id, quantity, reason, "
                        + "refund_amount, refund_method, return_date) VALUES (1, 1, 1, 2, 5, 1, 'Damaged', 5.32, 'CASH', '2026-11-04T09:00:00')",
                "INSERT INTO activity_log (store_id, user_id, event_type, entity_type, entity_id, entity_name, details, created_at) "
                        + "VALUES (1, 4, 'GUARDIAN_ENABLED', 'STORE', 1, 'Shini', NULL, '2026-11-05T10:01:00')",
                "INSERT INTO purchase_orders (store_id, order_number, supplier_id, supplier_name, status, source, created_by, "
                        + "created_at, client_request_id, request_hash) VALUES (1, 'PO-000001', 1, 'Dairy Co', 'PENDING_APPROVAL', "
                        + "'MANUAL', 4, '2026-11-06T09:00:00', '00000000-0000-4000-8000-000000000001', '" + "a".repeat(64) + "')"
            );
        }
    }


    private static final String SALE = "INSERT INTO sales (sale_id, store_id, cashier_id, invoice_number, status, subtotal, "
            + "discount, tax_rate, tax, total, created_at, updated_at, completed_at, shift_id, rounding_minor) VALUES ";

    private static String cheque(long paymentId, long saleId, String number, String bank, long amountMinor, String status) {
        return "INSERT INTO cheques (store_id, sale_id, payment_id, cheque_number, bank_name, amount_minor, due_date, status, "
                + "created_by, created_at, updated_at) VALUES (1, " + saleId + ", " + paymentId + ", '" + number + "', '" + bank
                + "', " + amountMinor + ", '2026-12-31', '" + status + "', 5, '2026-11-28T09:00:00', '2026-11-28T09:00:00')";
    }

    /** A status change of a cheque: ONLY by recording its event (the database applies it). */
    private static String event(long chequeId, String from, String to, int toVersion, int userId, String at, String note) {
        return "INSERT INTO cheque_events (cheque_id, store_id, from_status, to_status, to_version, user_id, created_at, note) "
                + "VALUES (" + chequeId + ", 1, " + (from == null ? "NULL" : "'" + from + "'") + ", '" + to + "', " + toVersion
                + ", " + userId + ", '" + at + "', " + (note == null ? "NULL" : "'" + note + "'") + ")";
    }

    /** A completed store-1 sale of 2 × Milk paid by CHEQUE for totalMinor; returns the cheque id. */
    private static long chequeSale(Connection c, int saleId, long totalMinor, String number) throws SQLException {
        double total = totalMinor / 100.0;
        sql(c, SALE + "(" + saleId + ", 1, 5, 'INV-0000" + saleId + "', 'COMPLETED', " + total + ", 0, 0, 0, " + total
                        + ", 'a', 'a', 'a', NULL, 0)",
                "INSERT INTO sale_items (sale_item_id, sale_id, product_id, product_name, barcode, quantity, unit_price, line_total) "
                        + "VALUES (" + saleId + ", " + saleId + ", 2, 'Milk', '22222222', 2, " + (total / 2) + ", " + total + ")",
                "INSERT INTO payments (sale_id, payment_method, amount, payment_status, paid_at) VALUES (" + saleId
                        + ", 'CHEQUE', " + total + ", 'PAID', 'a')");
        long pay = n(c, "SELECT payment_id FROM payments WHERE sale_id = " + saleId);
        sql(c, cheque(pay, saleId, number, "Arab Bank", totalMinor, "RECEIVED"));
        return n(c, "SELECT cheque_id FROM cheques WHERE sale_id = " + saleId);
    }

    /** A Store Admin return of 1 unit of a cheque sale (refund owed, no cash now); returns the return id. */
    private static long chequeReturn(Connection c, int saleId, long refundMinor) throws SQLException {
        sql(c, "INSERT INTO returns (store_id, sale_id, sale_item_id, product_id, cashier_id, quantity, reason, refund_amount, "
                + "refund_method, return_date, refund_minor) VALUES (1, " + saleId + ", " + saleId + ", 2, 4, 1, 'Damaged', "
                + (refundMinor / 100.0) + ", 'CHEQUE', 'a', " + refundMinor + ")");
        return n(c, "SELECT max(return_id) FROM returns");
    }

    private static void clear(Connection c, long chq) throws SQLException {
        sql(c, event(chq, "RECEIVED", "DEPOSITED", 1, 4, "2026-11-28T10:00", null),
                event(chq, "DEPOSITED", "CLEARED", 2, 4, "2026-11-29T10:00", null));
    }

    private static void openShift(Connection c) throws SQLException {
        sql(c, "INSERT INTO cash_drawers (store_id, name, created_at) VALUES (1, 'Main', 'a')",
                "INSERT INTO cash_shifts (store_id, drawer_id, cashier_id, status, opened_at, opening_cash_minor) "
                        + "VALUES (1, 1, 5, 'OPEN', 'a', 50000)");
    }


    /** A populated V7 database: V6 history, V7 migration, then V7-era records (drawer, shift, movement, package,
     *  favorites, a cleared cheque with a cheque return). */
    private void populatedV7() throws Exception {
        fillV6();
        V7__store_operations.migrate(db, null, null);
        try (Connection c = open()) {
            // V7 applied directly: recorded in the schema history as Flyway would
            sql(c, "INSERT INTO flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, "
                    + "execution_time, success) VALUES ((SELECT max(installed_rank) + 1 FROM flyway_schema_history), '7', 'store operations', "
                    + "'JDBC', 'db.migration.V7__store_operations', NULL, 'test', 0, 1)");
            openShift(c);
            sql(c, "INSERT INTO cash_movements (store_id, shift_id, type, amount_minor, reason, created_by, created_at, request_key) "
                            + "VALUES (1, 1, 'CASH_IN', 2000, 'Change from the safe', 4, 'a', 'mv-key-000001')",
                    "INSERT INTO product_packages (store_id, product_id, name, units_per_package, price_minor, created_at, updated_at) "
                            + "VALUES (1, 1, 'Carton 12', 12, 2000, 'a', 'a')",
                    "INSERT INTO product_favorites (store_id, product_id, position, created_by, created_at) VALUES "
                            + "(1, 2, 1, 4, 'a'), (1, 1, 2, 4, 'a')");
            long chq = chequeSale(c, 40, 1000, "CHQ-40");
            clear(c, chq);
            chequeReturn(c, 40, 500);
        }
    }

    private Map<String, String> snapshotHashes() throws Exception {
        try (Connection c = open()) {
            Map<String, List<String>> cols = new LinkedHashMap<>();
            for (String t : V7__store_operations.tables(c)) cols.put(t, V7__store_operations.columns(c, t));
            return V7__store_operations.hashes(c, cols);
        }
    }

    private long backups() throws Exception {
        try (Stream<Path> s = Files.list(dir)) {
            return s.filter(p -> p.getFileName().toString().startsWith(V8__sync_outbox.BACKUP_PREFIX)).count();
        }
    }

    @Test
    void baseline_everyRecordExactlyOnce_contiguousChain_historyUntouched_verifiedBackup() throws Exception {
        populatedV7();
        Map<String, String> before = snapshotHashes();
        V8__sync_outbox.Outcome o = V8__sync_outbox.migrate(db, null, null);
        assertThat(o.backup()).isNotNull();
        assertThat(backups()).isEqualTo(1);
        // the backup is the database before V8
        Map<String, List<String>> cols = new LinkedHashMap<>();
        try (Connection b = DriverManager.getConnection("jdbc:sqlite:" + o.backup())) {
            for (String t : V7__store_operations.tables(b)) cols.put(t, V7__store_operations.columns(b, t));
            assertThat(V7__store_operations.hashes(b, cols)).isEqualTo(before);
        }
        try (Connection c = open()) {
            // every pre-existing table byte-identical
            Map<String, List<String>> now = new LinkedHashMap<>();
            for (String t : before.keySet()) now.put(t, V7__store_operations.columns(c, t));
            assertThat(V7__store_operations.hashes(c, now)).isEqualTo(before);
            // one BASELINE event per record
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'SALE_COMPLETED'"))
                    .isEqualTo(n(c, "SELECT COUNT(*) FROM sales WHERE status = 'COMPLETED'"));
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'SALE_SUSPENDED'")).isEqualTo(1);
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'SALE_CANCELED'")).isEqualTo(1);
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'RETURN_RECORDED'"))
                    .isEqualTo(n(c, "SELECT COUNT(*) FROM returns"));
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'PRODUCT_UPSERT'"))
                    .isEqualTo(n(c, "SELECT COUNT(*) FROM products"));
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'MOVEMENT_RECORDED'")).isEqualTo(1);
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'SHIFT_OPENED'")).isEqualTo(1);
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'CHEQUE_STATUS'"))
                    .isEqualTo(n(c, "SELECT COUNT(*) FROM cheque_events"));
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'FAVORITES_CHANGED'")).isEqualTo(1);
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'PO_SNAPSHOT'")).isEqualTo(1);
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox")).isEqualTo(o.baselineEvents());
            // contiguous chain 1..N, all BASELINE, PENDING, unsealed; snapshots present except sealed-later sales
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE prev_outbox_id <> outbox_id - 1 OR origin <> 'BASELINE' "
                    + "OR status <> 'PENDING' OR payload_hash IS NOT NULL")).isZero();
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE payload IS NULL AND event_type <> 'SALE_COMPLETED'")).isZero();
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE payload IS NOT NULL AND event_type = 'SALE_COMPLETED'")).isZero();
            // no users, sessions or password data in any payload (A1-c)
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE payload LIKE '%password%' OR payload LIKE '%token_hash%'")).isZero();
            // installation + baseline metadata
            assertThat(n(c, "SELECT COUNT(*) FROM sync_installation")).isEqualTo(1);
            assertThat(n(c, "SELECT baseline_last_outbox_id FROM sync_installation")).isEqualTo(o.baselineEvents());
            assertThat(n(c, "SELECT SUM(record_count) FROM sync_baseline")).isEqualTo(o.baselineEvents());
            // two stores: every event keeps its real store
            assertThat(n(c, "SELECT COUNT(DISTINCT store_id) FROM sync_outbox")).isEqualTo(2);
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox o JOIN sales s ON s.sale_id = o.entity_id "
                    + "WHERE o.entity_type = 'SALE' AND s.store_id <> o.store_id")).isZero();
            assertThat(one(c, "PRAGMA integrity_check")).isEqualTo("ok");
            assertThat(n(c, "SELECT COUNT(*) FROM pragma_foreign_key_check")).isZero();
        }
    }

    @Test
    void liveEvents_afterTheBaseline_chained_atomic_onlyRealChanges() throws Exception {
        populatedV7();
        long last = V8__sync_outbox.migrate(db, null, null).baselineEvents();
        try (Connection c = open()) {
            // a completed sale: one LIVE SALE_COMPLETED right after the baseline
            sql(c, SALE + "(50, 1, 5, 'INV-000050', 'COMPLETED', 2, 0, 0, 0, 2, 'a', 'a', 'a', NULL, 0)",
                    "INSERT INTO sale_items (sale_item_id, sale_id, product_id, product_name, barcode, quantity, unit_price, line_total) "
                            + "VALUES (50, 50, 1, 'Water 1.5L', '11111111', 1, 2, 2)",
                    "INSERT INTO payments (sale_id, payment_method, amount, payment_status, paid_at) VALUES (50, 'CARD', 2, 'PAID', 'a')");
            assertThat(n(c, "SELECT outbox_id FROM sync_outbox WHERE entity_type = 'SALE' AND entity_id = 50")).isEqualTo(last + 1);
            assertThat(n(c, "SELECT prev_outbox_id FROM sync_outbox WHERE outbox_id = " + (last + 1))).isEqualTo(last);
            assertThat(one(c, "SELECT origin FROM sync_outbox WHERE outbox_id = " + (last + 1))).isEqualTo("LIVE");
            // stock change of a product: one PRODUCT_UPSERT with the new quantity; an image-only change: none
            sql(c, "UPDATE products SET quantity = quantity - 1 WHERE product_id = 1");
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE origin = 'LIVE' AND event_type = 'PRODUCT_UPSERT'")).isEqualTo(1);
            assertThat(n(c, "SELECT json_extract(payload, '$.quantity') FROM sync_outbox WHERE origin = 'LIVE' AND event_type = 'PRODUCT_UPSERT'"))
                    .isEqualTo(n(c, "SELECT quantity FROM products WHERE product_id = 1"));
            sql(c, "UPDATE products SET image = x'00' WHERE product_id = 1");
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE origin = 'LIVE' AND event_type = 'PRODUCT_UPSERT'")).isEqualTo(1);
            // a rolled-back transaction leaves no event
            long events = n(c, "SELECT COUNT(*) FROM sync_outbox");
            c.setAutoCommit(false);
            sql(c, "INSERT INTO cash_movements (store_id, shift_id, type, amount_minor, reason, created_by, created_at, request_key) "
                    + "VALUES (1, 1, 'CASH_IN', 100, 'rolled back', 4, 'a', 'mv-key-000099')");
            c.rollback();
            c.setAutoCommit(true);
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox")).isEqualTo(events);
            // the chain stays gap-free and ordered
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox WHERE prev_outbox_id <> outbox_id - 1")).isZero();
        }
    }

    @Test
    void oneTimeTransitions_cannotGetASecondEvent_immutablePayload_statusRules_noDelete() throws Exception {
        populatedV7();
        V8__sync_outbox.migrate(db, null, null);
        try (Connection c = open()) {
            long sale = n(c, "SELECT outbox_id FROM sync_outbox WHERE event_type = 'SALE_COMPLETED' ORDER BY outbox_id LIMIT 1");
            long saleId = n(c, "SELECT entity_id FROM sync_outbox WHERE outbox_id = " + sale);
            // a second SALE_COMPLETED for the same sale is impossible
            assertThatThrownBy(() -> sql(c, "INSERT INTO sync_outbox (prev_outbox_id, event_id, store_id, entity_type, entity_id, "
                    + "event_type, origin, payload, created_at) VALUES ((SELECT max(outbox_id) FROM sync_outbox), lower(hex(randomblob(16))), "
                    + "1, 'SALE', " + saleId + ", 'SALE_COMPLETED', 'LIVE', NULL, 'a')")).hasMessageContaining("UNIQUE");
            // sealing: payload + hash once, then frozen
            sql(c, "UPDATE sync_outbox SET payload = '{\"a\":1}', payload_hash = '" + "b".repeat(64) + "', sealed_at = 'a' WHERE outbox_id = " + sale);
            assertThatThrownBy(() -> sql(c, "UPDATE sync_outbox SET payload = '{\"a\":2}' WHERE outbox_id = " + sale))
                    .hasMessageContaining("SYNC_PAYLOAD_SEALED");
            assertThatThrownBy(() -> sql(c, "UPDATE sync_outbox SET payload_hash = '" + "c".repeat(64) + "' WHERE outbox_id = " + sale))
                    .hasMessageContaining("SYNC_PAYLOAD_SEALED");
            assertThatThrownBy(() -> sql(c, "UPDATE sync_outbox SET event_id = '" + "d".repeat(32) + "' WHERE outbox_id = " + sale))
                    .hasMessageContaining("SYNC_PAYLOAD_SEALED");
            // a snapshot event's payload (written by its trigger) is frozen too
            long snapshot = n(c, "SELECT outbox_id FROM sync_outbox WHERE event_type = 'PRODUCT_UPSERT' LIMIT 1");
            assertThatThrownBy(() -> sql(c, "UPDATE sync_outbox SET payload = '{}' WHERE outbox_id = " + snapshot))
                    .hasMessageContaining("SYNC_PAYLOAD_SEALED");
            // status rules: ACKED needs a hash; ACKED is final; no deletes
            assertThatThrownBy(() -> sql(c, "UPDATE sync_outbox SET status = 'ACKED' WHERE outbox_id = " + snapshot))
                    .hasMessageContaining("CHECK");
            sql(c, "UPDATE sync_outbox SET status = 'SENT' WHERE outbox_id = " + sale, "UPDATE sync_outbox SET status = 'ACKED' WHERE outbox_id = " + sale);
            assertThatThrownBy(() -> sql(c, "UPDATE sync_outbox SET status = 'PENDING' WHERE outbox_id = " + sale))
                    .hasMessageContaining("SYNC_STATUS_NOT_ALLOWED");
            assertThatThrownBy(() -> sql(c, "DELETE FROM sync_outbox WHERE outbox_id = " + sale)).hasMessageContaining("SYNC_OUTBOX_NO_DELETE");
            // a LIVE insert must chain to the current last event
            assertThatThrownBy(() -> sql(c, "INSERT INTO sync_outbox (prev_outbox_id, event_id, store_id, entity_type, entity_id, "
                    + "event_type, origin, payload, created_at) VALUES (0, lower(hex(randomblob(16))), 1, 'PRODUCT', 1, 'PRODUCT_UPSERT', "
                    + "'LIVE', '{}', 'a')")).hasMessageContaining("SYNC_OUTBOX_BAD_INSERT");
            // the acknowledgement checkpoint never moves backwards
            sql(c, "UPDATE sync_state SET last_acked_outbox_id = 5");
            assertThatThrownBy(() -> sql(c, "UPDATE sync_state SET last_acked_outbox_id = 4")).hasMessageContaining("SYNC_ACK_BACKWARDS");
        }
    }

    @Test
    void F1_preflightRefusal_beforeAnyBackupOrChange() throws Exception {
        populatedV7();
        try (Connection c = open()) { sql(c, "CREATE TABLE sync_outbox (x INTEGER)"); }
        Map<String, String> before = snapshotHashes();
        assertThatThrownBy(() -> V8__sync_outbox.migrate(db, null, null)).hasMessageContaining("already exists");
        assertThat(snapshotHashes()).isEqualTo(before);
        assertThat(backups()).isZero();
    }

    @Test
    void F1_notAV7Database_refused() throws Exception {
        fillV6(); // still V6
        assertThatThrownBy(() -> V8__sync_outbox.migrate(db, null, null)).hasMessageContaining("not 7");
        assertThat(backups()).isZero();
    }

    @Test
    void F2_failureInsideTheTransaction_rollsBackEverything_backupKept() throws Exception {
        populatedV7();
        Map<String, String> before = snapshotHashes();
        assertThatThrownBy(() -> V8__sync_outbox.migrate(db, step -> { if (step == 20) throw new IllegalStateException("boom"); }, null))
                .hasMessageContaining("boom");
        assertThat(snapshotHashes()).isEqualTo(before);
        try (Connection c = open()) {
            assertThat(n(c, "SELECT COUNT(*) FROM sqlite_master WHERE name LIKE 'sync_%' OR name LIKE 'trg_sync_%'")).isZero();
        }
        assertThat(backups()).isEqualTo(1);
    }

    private Flyway flyway() {
        return Flyway.configure().dataSource(url(), null, null).locations("classpath:db/migration")
                .baselineOnMigrate(true).baselineVersion("1").target("8").load();
    }

    @Test
    void flyway_populatedV7_toV8_once_andAFailedAttemptRecovers() throws Exception {
        populatedV7();
        try (Connection c = open()) {
            // a late V8 object name already taken: V8 fails INSIDE its transaction, after the backup
            sql(c, "CREATE INDEX ix_sync_outbox_status ON products (name)");
        }
        Map<String, String> before = snapshotHashes();
        assertThatThrownBy(() -> flyway().migrate()).hasStackTraceContaining("ix_sync_outbox_status");
        assertThat(snapshotHashes()).isEqualTo(before);
        try (Connection c = open()) { sql(c, "DROP INDEX ix_sync_outbox_status"); }
        Flyway f = flyway();
        assertThat(FailedV7AttemptRecovery.clearRolledBackV8Attempt(f)).isTrue();
        f.migrate();
        try (Connection c = open()) {
            assertThat(one(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1")).isEqualTo("8");
            assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE success = 0")).isZero();
        }
        assertThat(backups()).isEqualTo(2);
        // a second start applies nothing and writes no backup
        flyway().migrate();
        assertThat(backups()).isEqualTo(2);
        assertThat(FailedV7AttemptRecovery.clearRolledBackV8Attempt(flyway())).isFalse();
    }
}
