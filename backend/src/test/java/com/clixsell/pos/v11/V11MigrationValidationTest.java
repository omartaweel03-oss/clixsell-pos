package com.clixsell.pos.v11;

import com.clixsell.pos.config.FailedV7AttemptRecovery;
import db.migration.V11HaltChild;
import db.migration.V11__product_requests;
import db.migration.V7__store_operations;
import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.List;
import java.util.TreeMap;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * V11 product requests on DISPOSABLE databases only (JUnit temporary folders): a populated version-10 store keeps every
 * row and column byte-identical, the backup is verified, the integrity rules hold in the database itself (direct SQL),
 * existing workflows (product delete, user deactivation, sales) still work, and a failed attempt leaves nothing.
 */
public class V11MigrationValidationTest {

    @TempDir
    Path dir;
    Path db;

    static final String FP = "a".repeat(64);

    String url() {
        return "jdbc:sqlite:" + db + "?foreign_keys=on";
    }

    Flyway flyway(String target) {
        return Flyway.configure().dataSource(url(), null, null).locations("classpath:db/migration")
                .baselineOnMigrate(true).baselineVersion("1").target(target).load();
    }

    static void sql(Connection c, String... s) throws SQLException {
        try (Statement st = c.createStatement()) {
            for (String x : s) st.execute(x);
        }
    }

    static long n(Connection c, String q) throws SQLException {
        try (Statement st = c.createStatement(); ResultSet r = st.executeQuery(q)) {
            r.next();
            return r.getLong(1);
        }
    }

    static TreeMap<String, List<String>> dump(Connection c) throws SQLException {
        TreeMap<String, List<String>> out = new TreeMap<>();
        List<String> tables = new ArrayList<>();
        try (Statement st = c.createStatement(); ResultSet r = st.executeQuery("SELECT name FROM sqlite_master WHERE type = 'table' "
                + "AND name NOT LIKE 'sqlite_%' AND name <> 'flyway_schema_history'")) {
            while (r.next()) tables.add(r.getString(1));
        }
        for (String t : tables) {
            List<String> rows = new ArrayList<>();
            try (Statement st = c.createStatement(); ResultSet r = st.executeQuery("SELECT * FROM \"" + t + "\" ORDER BY rowid")) {
                int cols = r.getMetaData().getColumnCount();
                while (r.next()) {
                    StringBuilder b = new StringBuilder();
                    for (int i = 1; i <= cols; i++) b.append(r.getMetaData().getColumnName(i)).append('=').append(r.getString(i)).append(';');
                    rows.add(b.toString());
                }
            }
            out.put(t, rows);
        }
        return out;
    }

    static String sale(int id, String invoice, String status, int qty, Integer shift) {
        return "INSERT INTO sales (sale_id, store_id, cashier_id, invoice_number, status, subtotal, discount, tax_rate, tax, total, created_at, "
                + "updated_at, completed_at, shift_id) VALUES (" + id + ", 1, 5, '" + invoice + "', '" + status + "', " + (100 * qty) + ", 0, 0, 0, "
                + (100 * qty) + ", 'a', 'a', " + ("COMPLETED".equals(status) ? "'a'" : "NULL") + ", " + shift + ")";
    }

    /** A synthetic version-10 store: two stores, managers and cashiers, products, a closed and an open shift, sales,
     *  a suspended invoice, a return, a cash movement, store settings. Built with V6..V10 through Flyway. */
    @BeforeEach
    void populatedVersion10() throws Exception {
        db = dir.resolve("clixsell.db");
        flyway("6").migrate();
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "INSERT INTO stores (store_id, name, status, created_at, guardian_enabled, next_invoice_number) VALUES "
                            + "(1, 'Shini', 'ACTIVE', '2026-11-01T09:00:00', 0, 1), (2, 'Neshan', 'ACTIVE', '2026-11-01T09:00:00', 0, 1)",
                    "INSERT INTO users (user_id, store_id, username, full_name, password_hash, role, status, created_at) VALUES "
                            + "(4, 1, 'shini.admin', 'Ahmad', 'h', 'STORE_ADMIN', 'ACTIVE', 'a'), (5, 1, 'shini.cashier', 'Lina', 'h', 'CASHIER', 'ACTIVE', 'a'),"
                            + "(7, 1, 'shini.cashier2', 'Sami', 'h', 'CASHIER', 'ACTIVE', 'a'),"
                            + "(8, 2, 'neshan.admin', 'Huda', 'h', 'STORE_ADMIN', 'ACTIVE', 'a'), (6, 2, 'neshan.cashier', 'Rana', 'h', 'CASHIER', 'ACTIVE', 'a')",
                    "INSERT INTO users (user_id, store_id, username, full_name, password_hash, role, status, created_at) VALUES (1, NULL, 'sysadmin', 'S', 'h', 'SYSTEM_ADMIN', 'ACTIVE', 'a')",
                    "INSERT INTO suppliers (supplier_id, store_id, name) VALUES (1, 1, 'Dairy Co'), (2, 2, 'Other Co')",
                    "INSERT INTO products (product_id, store_id, supplier_id, name, barcode, category, selling_price, quantity, min_stock, "
                            + "created_at, updated_at, cost_price) VALUES (1, 1, 1, 'Milk', '22222222', 'dairy', 100, 500, 5, 'a', 'a', 60),"
                            + "(2, 1, 1, 'Pampers Diapers Size 4 x 46', '7290000000040', 'Baby', 45, 6, 2, 'a', 'a', 30),"
                            + "(3, 2, 2, 'Other store product', '7290000000999', 'X', 9, 3, 1, 'a', 'a', 5)");
        }
        flyway("10").migrate();
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "INSERT INTO cash_drawers (drawer_id, store_id, name, created_at) VALUES (1, 1, 'Main', 'a'), (2, 1, 'Second', 'a')",
                    "INSERT INTO cash_shifts (shift_id, store_id, drawer_id, cashier_id, status, opened_at, opening_cash_minor) VALUES (1, 1, 1, 5, 'OPEN', 'a', 50000)",
                    sale(1, "INV-000001", "COMPLETED", 1, 1),
                    "INSERT INTO sale_items (sale_id, product_id, product_name, barcode, quantity, unit_price, line_total, unit_cost) VALUES (1, 1, 'Milk', '22222222', 1, 100, 100, 60)",
                    "INSERT INTO payments (sale_id, payment_method, amount, payment_status, paid_at) VALUES (1, 'CASH', 100, 'PAID', 'a')",
                    "INSERT INTO cash_movements (store_id, shift_id, type, amount_minor, reason, created_by, created_at, request_key) "
                            + "VALUES (1, 1, 'CASH_IN', 2000, 'Change from the safe', 4, 'a', 'mv-key-000001')",
                    "UPDATE cash_shifts SET status = 'CLOSED', closed_at = 'b', closed_by = 5, close_kind = 'CASHIER', expected_cash_minor = 62000, "
                            + "counted_cash_minor = 62000, difference_minor = 0, version = 1 WHERE shift_id = 1",
                    "INSERT INTO cash_shifts (shift_id, store_id, drawer_id, cashier_id, status, opened_at, opening_cash_minor) VALUES (2, 1, 2, 7, 'OPEN', 'c', 10000)",
                    sale(2, "INV-000002", "COMPLETED", 2, 2),
                    "INSERT INTO sale_items (sale_id, product_id, product_name, barcode, quantity, unit_price, line_total, unit_cost) VALUES (2, 1, 'Milk', '22222222', 2, 100, 200, 60)",
                    "INSERT INTO payments (sale_id, payment_method, amount, payment_status, paid_at) VALUES (2, 'CASH', 200, 'PAID', 'a')",
                    "INSERT INTO returns (store_id, sale_id, sale_item_id, product_id, cashier_id, quantity, reason, refund_amount, refund_method, return_date, shift_id, refund_minor) "
                            + "VALUES (1, 2, (SELECT sale_item_id FROM sale_items WHERE sale_id = 2), 1, 7, 1, 'damaged', 100, 'CASH', 'd', 2, 10000)",
                    sale(3, "SUS-000001", "SUSPENDED", 1, null),
                    "INSERT INTO sale_items (sale_id, product_id, product_name, barcode, quantity, unit_price, line_total, unit_cost) VALUES (3, 2, 'Pampers', '7290000000040', 1, 45, 45, 30)",
                    "UPDATE stores SET tax_rate = 16, require_cash_shift = 1 WHERE store_id = 1");
        }
    }

    TreeMap<String, List<String>> snapshot() throws SQLException {
        try (Connection c = DriverManager.getConnection(url())) {
            return dump(c);
        }
    }

    @Test
    void populatedVersion10_everyExistingRowAndColumnKept_newTablesEmpty_verifiedBackupRestorable() throws Exception {
        TreeMap<String, List<String>> before = snapshot();
        assertThat(before.get("sales")).hasSize(3);
        assertThat(before.get("returns")).hasSize(1);
        V11__product_requests.Outcome o = V11__product_requests.migrate(db, null, null);
        assertThat(o.backup().getFileName().toString()).startsWith("clixsell-backup-before-v11-");
        TreeMap<String, List<String>> after = snapshot();
        TreeMap<String, List<String>> existing = new TreeMap<>(after);
        existing.remove("product_requests");
        existing.remove("product_request_events");
        existing.remove("sqlite_sequence");
        TreeMap<String, List<String>> b2 = new TreeMap<>(before);
        b2.remove("sqlite_sequence");
        assertThat(existing).isEqualTo(b2);                         // byte-identical business data, nothing excluded
        assertThat(after.get("product_requests")).isEmpty();
        assertThat(after.get("product_request_events")).isEmpty();
        try (Connection b = DriverManager.getConnection("jdbc:sqlite:" + o.backup())) {
            assertThat(dump(b)).isEqualTo(before);                   // the backup is the exact V10 store
            assertThat(n(b, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'product_requests'")).isZero();
            assertThat(V7__store_operations.one(b, "PRAGMA integrity_check")).isEqualTo("ok");
        }
        // the old binary's view of the data is the backup: restoring it gives back exactly the V10 store
        Path restored = dir.resolve("restored.db");
        Files.copy(o.backup(), restored);
        try (Connection r = DriverManager.getConnection("jdbc:sqlite:" + restored)) {
            assertThat(dump(r)).isEqualTo(before);
        }
    }

    @Test
    void cleanInstallAndRepeatedStartup() throws Exception {
        db = dir.resolve("fresh.db");
        assertThat(flyway("latest").migrate().migrationsExecuted).isGreaterThanOrEqualTo(10);
        assertThat(flyway("latest").migrate().migrationsExecuted).isZero();   // repeated startup: nothing to do
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(n(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1")).isEqualTo(11);
            assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE success = 0")).isZero();
            assertThat(n(c, "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('product_requests', 'product_request_events')")).isEqualTo(2);
            assertThat(V7__store_operations.one(c, "PRAGMA integrity_check")).isEqualTo("ok");
        }
    }

    // ----- integrity rules in the database itself -----

    void migrated() throws Exception {
        V11__product_requests.migrate(db, null, null);
    }

    static String insert(long store, long user, String clientId, String barcode) {
        return "INSERT INTO product_requests (store_id, requested_by, client_request_id, fingerprint, source, suggested_name, barcode, "
                + "business_date, created_at, updated_at) VALUES (" + store + ", " + user + ", '" + clientId + "', '" + FP + "', 'MANUAL', "
                + "'Pampers Size 5', " + (barcode == null ? "NULL" : "'" + barcode + "'") + ", '2026-12-17', '2026-12-17T01:00:00', '2026-12-17T01:00:00')";
    }

    static String submitted(long request, long store, long actor) {
        return "INSERT INTO product_request_events (request_id, store_id, actor_id, action, created_at) VALUES ("
                + request + ", " + store + ", " + actor + ", 'SUBMITTED', '2026-12-17T01:00:00')";
    }

    @Test
    void oneTransitionOnly_coherentDecisions_sameStoreEverywhere_finalRecordsImmutable() throws Exception {
        migrated();
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, insert(1, 5, "client-req-0001", "7290000000055"), submitted(1, 1, 5));
            // a cashier of ANOTHER store cannot request for this store (composite key users(user_id, store_id))
            assertThatThrownBy(() -> sql(c, insert(1, 6, "client-req-0002", null))).hasMessageContaining("FOREIGN KEY");
            // a system administrator has no store
            assertThatThrownBy(() -> sql(c, insert(1, 1, "client-req-0003", null))).isInstanceOf(SQLException.class);
            // a new request is always PENDING
            assertThatThrownBy(() -> sql(c, insert(1, 5, "client-req-0004", null).replace("business_date,", "status, business_date,")
                    .replace("'2026-12-17', '2026-12-17T01", "'APPROVED', '2026-12-17', '2026-12-17T01"))).isInstanceOf(SQLException.class);
            // idempotency key and one pending request per barcode
            assertThatThrownBy(() -> sql(c, insert(1, 5, "client-req-0001", null))).hasMessageContaining("UNIQUE");
            assertThatThrownBy(() -> sql(c, insert(1, 7, "client-req-0005", "7290000000055"))).hasMessageContaining("UNIQUE");
            // content is immutable, version rises by one
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET suggested_name = 'X', version = 1 WHERE request_id = 1"))
                    .hasMessageContaining("PRODUCT_REQUEST_CONTENT_IMMUTABLE");
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'REJECTED', decided_by = 4, decided_at = '2026-12-17T02:00:00', "
                    + "decision_note = 'dup' WHERE request_id = 1")).hasMessageContaining("PRODUCT_REQUEST_VERSION");
            // a cashier never decides; the decider belongs to the store
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'REJECTED', decided_by = 7, decided_at = '2026-12-17T02:00:00', "
                    + "decision_note = 'no', version = 1 WHERE request_id = 1")).hasMessageContaining("PRODUCT_REQUEST_DECIDER_ROLE");
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'REJECTED', decided_by = 8, decided_at = '2026-12-17T02:00:00', "
                    + "decision_note = 'no', version = 1 WHERE request_id = 1")).hasMessageContaining("FOREIGN KEY");
            // a rejection needs a non-blank reason
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'REJECTED', decided_by = 4, decided_at = '2026-12-17T02:00:00', "
                    + "decision_note = '   ', version = 1 WHERE request_id = 1")).hasMessageContaining("CHECK");
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'REJECTED', decided_by = 4, decided_at = '2026-12-17T02:00:00', "
                    + "version = 1 WHERE request_id = 1")).hasMessageContaining("CHECK");
            // an approval needs a product of the SAME store, and it must exist
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'APPROVED', decided_by = 4, decided_at = '2026-12-17T02:00:00', "
                    + "created_product_id = 3, version = 1 WHERE request_id = 1")).hasMessageContaining("PRODUCT_REQUEST_PRODUCT_STORE");
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'APPROVED', decided_by = 4, decided_at = '2026-12-17T02:00:00', "
                    + "created_product_id = 999, version = 1 WHERE request_id = 1")).hasMessageContaining("PRODUCT_REQUEST_PRODUCT_STORE");
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'APPROVED', decided_by = 4, decided_at = '2026-12-17T02:00:00', "
                    + "version = 1 WHERE request_id = 1")).isInstanceOf(SQLException.class)
                    .satisfies(e -> assertThat(e.getMessage()).containsAnyOf("CHECK", "PRODUCT_REQUEST_PRODUCT_STORE"));
            // only the requester cancels
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'CANCELED', decided_by = 4, decided_at = '2026-12-17T02:00:00', "
                    + "version = 1 WHERE request_id = 1")).hasMessageContaining("CHECK");
            // an event for a decision that did not happen / by the wrong actor
            assertThatThrownBy(() -> sql(c, "INSERT INTO product_request_events (request_id, store_id, actor_id, action, created_at) "
                    + "VALUES (1, 1, 4, 'APPROVED', '2026-12-17T02:00:00')")).hasMessageContaining("PRODUCT_REQUEST_EVENT");
            assertThatThrownBy(() -> sql(c, submitted(1, 1, 5))).hasMessageContaining("UNIQUE");
            assertThatThrownBy(() -> sql(c, "INSERT INTO product_request_events (request_id, store_id, actor_id, action, created_at) "
                    + "VALUES (1, 2, 8, 'SUBMITTED', '2026-12-17T02:00:00')")).isInstanceOf(SQLException.class);

            // the legal approval: product of this store, manager, one event
            sql(c, "INSERT INTO products (product_id, store_id, supplier_id, name, barcode, category, selling_price, quantity, min_stock, "
                            + "created_at, updated_at, cost_price) VALUES (10, 1, 1, 'Pampers Size 5', '7290000000055', 'Baby', 50, 0, 0, 'a', 'a', NULL)",
                    "UPDATE product_requests SET status = 'APPROVED', decided_by = 4, decided_at = '2026-12-17T02:00:00', created_product_id = 10, "
                            + "version = 1, updated_at = '2026-12-17T02:00:00' WHERE request_id = 1",
                    "INSERT INTO product_request_events (request_id, store_id, actor_id, action, created_at) VALUES (1, 1, 4, 'APPROVED', '2026-12-17T02:00:00')");
            // final: never changes again (no second decision, no cancel, no version bump)
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET status = 'REJECTED', created_product_id = NULL, decision_note = 'x', "
                    + "version = 2 WHERE request_id = 1")).hasMessageContaining("PRODUCT_REQUEST_FINAL");
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET decision_note = 'later edit' WHERE request_id = 1"))
                    .hasMessageContaining("PRODUCT_REQUEST_FINAL");
            // nothing is ever deleted; events never change
            assertThatThrownBy(() -> sql(c, "DELETE FROM product_requests WHERE request_id = 1")).hasMessageContaining("PRODUCT_REQUEST_NO_DELETE");
            assertThatThrownBy(() -> sql(c, "UPDATE product_request_events SET details = '{}' WHERE request_id = 1")).hasMessageContaining("IMMUTABLE");
            assertThatThrownBy(() -> sql(c, "DELETE FROM product_request_events")).hasMessageContaining("IMMUTABLE");
            // the barcode is free again for a new pending request once the first one is final
            sql(c, insert(1, 7, "client-req-0006", "7290000000056"));
            assertThat(n(c, "SELECT COUNT(*) FROM pragma_foreign_key_check")).isZero();
        }
    }

    @Test
    void photoExpiryIsTheOnlyChangeAllowedOnAFinalRecord() throws Exception {
        migrated();
        try (Connection c = DriverManager.getConnection(url())) {
            try (PreparedStatement p = c.prepareStatement(insert(1, 5, "client-req-0100", null).replace("barcode, business_date", "barcode, image, image_mime, business_date")
                    .replace("NULL, '2026-12-17',", "NULL, ?, 'image/jpeg', '2026-12-17',"))) {
                p.setBytes(1, new byte[]{(byte) 0xFF, (byte) 0xD8, 1, 2, 3});
                p.executeUpdate();
            }
            // purge refused while pending (the manager still needs it)
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET image = NULL, image_mime = NULL, image_purged_at = '2026-12-18T01:00:00', "
                    + "version = 1 WHERE request_id = 1")).isInstanceOf(SQLException.class);
            sql(c, "UPDATE product_requests SET status = 'CANCELED', decided_by = 5, decided_at = '2026-12-17T03:00:00', version = 1 WHERE request_id = 1");
            // image without mime, or purge without the time: refused
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET image = NULL WHERE request_id = 1")).isInstanceOf(SQLException.class);
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET image = NULL, image_mime = NULL WHERE request_id = 1")).hasMessageContaining("PRODUCT_REQUEST_FINAL");
            sql(c, "UPDATE product_requests SET image = NULL, image_mime = NULL, image_purged_at = '2026-12-18T01:00:00' WHERE request_id = 1",
                    "INSERT INTO product_request_events (request_id, store_id, actor_id, action, created_at) VALUES (1, 1, 4, 'IMAGE_PURGED', '2026-12-18T01:00:00')");
            assertThat(n(c, "SELECT COUNT(*) FROM product_requests WHERE image IS NULL AND status = 'CANCELED' AND decided_by = 5")).isEqualTo(1);
            assertThatThrownBy(() -> sql(c, "UPDATE product_requests SET image_purged_at = '2026-12-19T01:00:00' WHERE request_id = 1"))
                    .hasMessageContaining("PRODUCT_REQUEST_FINAL");
        }
    }

    @Test
    void existingWorkflowsStillWork_productDeleteAfterApproval_userDeactivation_newSale() throws Exception {
        migrated();
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, insert(1, 5, "client-req-0200", null), submitted(1, 1, 5),
                    "INSERT INTO products (product_id, store_id, supplier_id, name, barcode, category, selling_price, quantity, min_stock, "
                            + "created_at, updated_at) VALUES (11, 1, 1, 'Pampers Size 5', '2000000000114', 'Baby', 50, 4, 0, 'a', 'a')",
                    "UPDATE product_requests SET status = 'APPROVED', decided_by = 4, decided_at = '2026-12-17T02:00:00', created_product_id = 11, version = 1 WHERE request_id = 1",
                    // a manager may still DELETE a product (no foreign key blocks the existing workflow); the request keeps the id as history
                    "DELETE FROM products WHERE product_id = 11",
                    // a user with requests may still be deactivated
                    "UPDATE users SET status = 'INACTIVE' WHERE user_id = 5",
                    sale(9, "INV-000009", "COMPLETED", 1, 2),
                    "INSERT INTO sale_items (sale_id, product_id, product_name, barcode, quantity, unit_price, line_total, unit_cost) VALUES (9, 1, 'Milk', '22222222', 1, 100, 100, 60)");
            assertThat(n(c, "SELECT created_product_id FROM product_requests WHERE request_id = 1")).isEqualTo(11);
            assertThat(n(c, "SELECT COUNT(*) FROM pragma_foreign_key_check")).isZero();
        }
    }

    @Test
    void F1_refusedBeforeAnyChange_F2_rolledBackWithBackupKept_thenFlywayRecovery() throws Exception {
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "CREATE TABLE product_requests (x INTEGER)");
        }
        long files;
        try (var l = Files.list(dir)) {
            files = l.count();
        }
        assertThatThrownBy(() -> V11__product_requests.migrate(db, null, null)).hasMessageContaining("already exist");
        try (var l = Files.list(dir)) {
            assertThat(l.count()).as("no backup written when refused").isEqualTo(files);
        }
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "DROP TABLE product_requests");
        }
        TreeMap<String, List<String>> before = snapshot();
        for (int failAt : new int[]{0, 7, V11__product_requests.stepCount() - 1}) {
            assertThatThrownBy(() -> V11__product_requests.migrate(db, step -> { if (step == failAt) throw new IllegalStateException("boom " + failAt); }, null))
                    .hasMessageContaining("boom");
            assertThat(snapshot()).as("interrupted at step " + failAt).isEqualTo(before);
            try (Connection c = DriverManager.getConnection(url())) {
                assertThat(n(c, "SELECT COUNT(*) FROM sqlite_master WHERE name LIKE '%product_request%'")).isZero();
            }
        }
        try (var l = Files.list(dir)) {
            assertThat(l.filter(p -> p.getFileName().toString().startsWith("clixsell-backup-before-v11-")).count()).isEqualTo(3);
        }
        // the Flyway path: a failed attempt (name taken -> refused) is cleared once the cause is gone, never otherwise
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "CREATE TABLE product_request_events (x INTEGER)");
        }
        assertThatThrownBy(() -> flyway("11").migrate()).hasStackTraceContaining("already exist");
        assertThat(FailedV7AttemptRecovery.clearRolledBackV11Attempt(flyway("11"))).as("a V11 object still exists: keep the failure").isFalse();
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE version = '11' AND success = 0")).isEqualTo(1);
            sql(c, "DROP TABLE product_request_events");
        }
        assertThat(FailedV7AttemptRecovery.clearRolledBackV11Attempt(flyway("11"))).isTrue();
        flyway("11").migrate();
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(n(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1")).isEqualTo(11);
            assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE success = 0")).isZero();
        }
        assertThat(flyway("11").migrate().migrationsExecuted).isZero();
    }

    static String sha256(Path f) throws Exception {
        return java.util.HexFormat.of().formatHex(java.security.MessageDigest.getInstance("SHA-256").digest(Files.readAllBytes(f)));
    }

    /** true when the rollback journal next to the database is HOT (header magic written: changed pages may be in the file). */
    static boolean hotJournal(Path db) throws Exception {
        Path j = Path.of(db + "-journal");
        if (!Files.exists(j) || Files.size(j) < 8) return false;
        byte[] h = java.util.Arrays.copyOf(Files.readAllBytes(j), 8);
        return java.util.Arrays.equals(h, new byte[]{(byte) 0xd9, (byte) 0xd5, 0x05, (byte) 0xf9, 0x20, (byte) 0xa1, 0x63, (byte) 0xd7});
    }

    /**
     * ABRUPT process exit (not an exception): a separate JVM runs V11 on this disposable store and is halted with
     * Runtime.halt inside the open migration transaction (after the first, a middle and the last step), once with the
     * default cache (nothing reached the database file) and once with a 10-page cache (changed pages written into the
     * file, HOT journal left). The next opening rolls back: every row and column identical, no V11 object, integrity
     * and foreign keys ok, Flyway at V10 with no failed row; then Flyway applies V11 exactly once.
     */
    @Test
    void abruptProcessExitInsideTheV11Transaction_rolledBackOnNextOpen_thenFlywayAppliesV11Once() throws Exception {
        TreeMap<String, List<String>> before = snapshot();
        String javaBin = Path.of(System.getProperty("java.home"), "bin", "java").toString();
        String cp = System.getProperty("surefire.test.class.path", System.getProperty("java.class.path"));
        int attempts = 0;
        for (String mode : new String[]{"default", "spill"}) {
            for (int haltAt : new int[]{0, 7, V11__product_requests.stepCount() - 1}) {
                String fileBefore = sha256(db);
                Process p = new ProcessBuilder(javaBin, "-cp", cp, "db.migration.V11HaltChild", db.toString(), String.valueOf(haltAt), mode)
                        .redirectErrorStream(true).start();
                String out = new String(p.getInputStream().readAllBytes());
                assertThat(p.waitFor(120, java.util.concurrent.TimeUnit.SECONDS)).isTrue();
                attempts++;
                assertThat(p.exitValue()).as("halted abruptly (not an exception exit): " + out).isEqualTo(V11HaltChild.HALT_CODE);
                assertThat(out).contains("HALTING inside the V11 transaction after step " + haltAt).doesNotContain("Exception");
                boolean hot = hotJournal(db);
                boolean fileChanged = !sha256(db).equals(fileBefore);
                if ("spill".equals(mode) && haltAt > 0) {
                    assertThat(hot).as("spill mode leaves a HOT journal at step " + haltAt).isTrue();
                    assertThat(fileChanged).as("spill mode wrote uncommitted pages into the database file").isTrue();
                }
                if ("default".equals(mode)) assertThat(fileChanged).as("default cache: database file not touched before commit").isFalse();
                System.out.println("ABRUPT-EXIT mode=" + mode + " step=" + haltAt + " hotJournal=" + hot + " fileChangedBeforeRecovery=" + fileChanged);
                assertThat(snapshot()).as("after an abrupt exit at step " + haltAt + " (" + mode + ")").isEqualTo(before);
                assertThat(hotJournal(db)).as("no hot journal after the next opening").isFalse();
                try (Connection c = DriverManager.getConnection(url())) {
                    assertThat(n(c, "SELECT COUNT(*) FROM sqlite_master WHERE name LIKE '%product_request%'")).isZero();
                    try (Statement st = c.createStatement(); ResultSet r = st.executeQuery("PRAGMA integrity_check")) {
                        r.next();
                        assertThat(r.getString(1)).isEqualTo("ok");
                    }
                    assertThat(n(c, "SELECT COUNT(*) FROM pragma_foreign_key_check")).isZero();
                    assertThat(n(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1")).isEqualTo(10);
                    assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE success = 0")).isZero();
                }
            }
        }
        try (var l = Files.list(dir)) {
            assertThat(l.filter(f -> f.getFileName().toString().startsWith(V11__product_requests.BACKUP_PREFIX)).count())
                    .as("one verified backup per attempt, kept").isEqualTo(attempts);
        }
        assertThat(flyway("11").migrate().migrationsExecuted).isEqualTo(1);
        assertThat(flyway("11").migrate().migrationsExecuted).isZero();
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE version = '11' AND success = 1")).isEqualTo(1);
            assertThat(n(c, "SELECT COUNT(*) FROM products")).isEqualTo(3);
        }
    }

    @Test
    void refusesADatabaseThatIsNotAtVersion10() throws Exception {
        db = dir.resolve("v9.db");
        flyway("9").migrate();
        assertThatThrownBy(() -> V11__product_requests.migrate(db, null, null)).hasMessageContaining("not 10");
    }
}
