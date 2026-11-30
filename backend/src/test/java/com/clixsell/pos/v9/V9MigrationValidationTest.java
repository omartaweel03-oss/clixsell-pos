package com.clixsell.pos.v9;

import com.clixsell.pos.config.FailedV7AttemptRecovery;
import db.migration.V9__user_email;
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
import java.util.ArrayList;
import java.util.List;
import java.util.TreeMap;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * V9 (optional unique user e-mail) on disposable databases: a populated version-8 database keeps every table, row
 * and column byte-identical; the new column is empty and unique when used; pre-flight refusal (F1), failure inside
 * the transaction (F2), and the Flyway path with recovery of a failed attempt.
 */
public class V9MigrationValidationTest {

    @TempDir
    Path dir;
    Path db;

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

    /** Every table's rows (all columns that existed), as text, for an exact before/after comparison. */
    static TreeMap<String, List<String>> dump(Connection c, List<String> skipColumns) throws SQLException {
        TreeMap<String, List<String>> out = new TreeMap<>();
        List<String> tables = new ArrayList<>();
        try (Statement st = c.createStatement(); ResultSet r = st.executeQuery(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> 'flyway_schema_history'")) {
            while (r.next()) tables.add(r.getString(1));
        }
        for (String t : tables) {
            List<String> rows = new ArrayList<>();
            try (Statement st = c.createStatement(); ResultSet r = st.executeQuery("SELECT * FROM \"" + t + "\" ORDER BY rowid")) {
                int cols = r.getMetaData().getColumnCount();
                while (r.next()) {
                    StringBuilder b = new StringBuilder();
                    for (int i = 1; i <= cols; i++) {
                        if (skipColumns.contains(t + "." + r.getMetaData().getColumnName(i))) continue;
                        b.append(r.getMetaData().getColumnName(i)).append('=').append(r.getString(i)).append(';');
                    }
                    rows.add(b.toString());
                }
            }
            out.put(t, rows);
        }
        return out;
    }

    @BeforeEach
    void populatedVersion8() throws Exception {
        db = dir.resolve("clixsell.db");
        flyway("6").migrate();
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "INSERT INTO stores (store_id, name, status, created_at, guardian_enabled, next_invoice_number) VALUES "
                            + "(1, 'Shini', 'ACTIVE', '2026-11-01T09:00:00', 1, 3), (2, 'Neshan', 'ACTIVE', '2026-11-01T09:00:00', 0, 1)",
                    "INSERT INTO users (user_id, store_id, username, full_name, password_hash, role, status, created_at) VALUES "
                            + "(1, NULL, 'sysadmin', 'System', 'x', 'SYSTEM_ADMIN', 'ACTIVE', '2026-11-01T09:00:00'),"
                            + "(4, 1, 'shini.admin', 'Ahmad', 'h4', 'STORE_ADMIN', 'ACTIVE', '2026-11-01T09:00:00'),"
                            + "(5, 1, 'shini.cashier', 'Lina', 'h5', 'CASHIER', 'ACTIVE', '2026-11-01T09:00:00'),"
                            + "(6, 2, 'neshan.cashier', 'Rana', 'h6', 'CASHIER', 'INACTIVE', '2026-11-01T09:00:00')",
                    "INSERT INTO user_sessions (user_id, token_hash, created_at, expires_at) VALUES (4, 'th', '2026-11-20T09:00:00', '2026-11-30T09:00:00')",
                    "INSERT INTO suppliers (supplier_id, store_id, name) VALUES (1, 1, 'Dairy Co')",
                    "INSERT INTO products (product_id, store_id, supplier_id, name, barcode, category, selling_price, quantity, min_stock, "
                            + "created_at, updated_at, cost_price) VALUES (1, 1, 1, 'Milk', '22222222', 'dairy', 5, 20, 5, 'a', 'a', 3.2)",
                    "INSERT INTO sales (sale_id, store_id, cashier_id, invoice_number, status, subtotal, discount, tax_rate, tax, total, "
                            + "created_at, updated_at, completed_at) VALUES (1, 1, 5, 'INV-000001', 'COMPLETED', 10, 0, 0, 0, 10, 'a', 'a', 'a')",
                    "INSERT INTO sale_items (sale_item_id, sale_id, product_id, product_name, barcode, quantity, unit_price, line_total, "
                            + "returned_quantity, unit_cost) VALUES (1, 1, 1, 'Milk', '22222222', 2, 5, 10, 0, 3.2)",
                    "INSERT INTO payments (sale_id, payment_method, amount, payment_status, paid_at) VALUES (1, 'CARD', 10, 'PAID', 'a')");
        }
        flyway("8").migrate(); // the real V7 and V8 (with its baseline) through Flyway
    }

    @Test
    void populatedV8_everythingKept_emailColumnEmpty_uniqueAndLowerCaseEnforced_verifiedBackup() throws Exception {
        TreeMap<String, List<String>> before;
        try (Connection c = DriverManager.getConnection(url())) {
            before = dump(c, List.of());
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox")).isPositive();
        }
        V9__user_email.Outcome o = V9__user_email.migrate(db, null, null);
        assertThat(o.backup()).exists().hasFileName(o.backup().getFileName().toString());
        assertThat(o.backup().getFileName().toString()).startsWith("clixsell-backup-before-v9-");
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(dump(c, List.of("users.email"))).isEqualTo(before);
            assertThat(n(c, "SELECT COUNT(*) FROM users WHERE email IS NOT NULL")).isZero();
            // no outbox event for users: never synchronized (A1-c)
            long events = n(c, "SELECT COUNT(*) FROM sync_outbox");
            sql(c, "UPDATE users SET email = 'ahmad@shini.ps' WHERE user_id = 4");
            assertThat(n(c, "SELECT COUNT(*) FROM sync_outbox")).isEqualTo(events);
            assertThatThrownBy(() -> sql(c, "UPDATE users SET email = 'ahmad@shini.ps' WHERE user_id = 5")).hasMessageContaining("UNIQUE");
            assertThatThrownBy(() -> sql(c, "UPDATE users SET email = 'Lina@Shini.ps' WHERE user_id = 5")).hasMessageContaining("CHECK");
            assertThatThrownBy(() -> sql(c, "UPDATE users SET email = 'no-at-sign' WHERE user_id = 5")).hasMessageContaining("CHECK");
            sql(c, "UPDATE users SET email = NULL WHERE user_id = 4", "UPDATE users SET email = NULL WHERE user_id = 5"); // many empty: fine
        }
        try (Connection b = DriverManager.getConnection("jdbc:sqlite:" + o.backup())) {
            assertThat(dump(b, List.of())).isEqualTo(before);
        }
    }

    @Test
    void F1_refusedBeforeAnyChange_notV8_orColumnAlreadyThere() throws Exception {
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "CREATE INDEX ux_users_email ON products (name)");
        }
        long files = Files.list(dir).count();
        assertThatThrownBy(() -> V9__user_email.migrate(db, null, null)).hasMessageContaining("ux_users_email already exists");
        assertThat(Files.list(dir).count()).isEqualTo(files); // no backup written
        Path v7 = dir.resolve("v7.db");
        Flyway.configure().dataSource("jdbc:sqlite:" + v7, null, null).locations("classpath:db/migration")
                .baselineOnMigrate(true).baselineVersion("1").target("7").load().migrate();
        assertThatThrownBy(() -> V9__user_email.migrate(v7, null, null)).hasMessageContaining("not 8");
    }

    @Test
    void F2_failureInsideTheTransaction_rollsBackEverything_backupKept() throws Exception {
        TreeMap<String, List<String>> before;
        try (Connection c = DriverManager.getConnection(url())) {
            before = dump(c, List.of());
        }
        assertThatThrownBy(() -> V9__user_email.migrate(db, step -> { if (step == 0) throw new IllegalStateException("boom"); }, null))
                .hasMessageContaining("boom");
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(dump(c, List.of())).isEqualTo(before);
            assertThat(n(c, "SELECT COUNT(*) FROM pragma_table_info('users') WHERE name = 'email'")).isZero();
        }
        assertThat(Files.list(dir).filter(p -> p.getFileName().toString().startsWith("clixsell-backup-before-v9-")).count()).isEqualTo(1);
        V9__user_email.migrate(db, null, null); // after the cause is gone: migrates, second backup
        assertThat(Files.list(dir).filter(p -> p.getFileName().toString().startsWith("clixsell-backup-before-v9-")).count()).isEqualTo(2);
    }

    @Test
    void flywayPath_failedAttemptRecovered_thenMigratesOnce() throws Exception {
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "CREATE INDEX ux_users_email ON products (name)");
        }
        assertThatThrownBy(() -> flyway("9").migrate()).hasStackTraceContaining("ux_users_email already exists");
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE version = '9' AND success = 0")).isEqualTo(1);
            sql(c, "DROP INDEX ux_users_email");
        }
        assertThat(FailedV7AttemptRecovery.clearRolledBackV9Attempt(flyway("9"))).isTrue();
        flyway("9").migrate();
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(n(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1")).isEqualTo(9);
            assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE success = 0")).isZero();
        }
        assertThat(flyway("9").migrate().migrationsExecuted).isZero();
        assertThat(FailedV7AttemptRecovery.clearRolledBackV9Attempt(flyway("9"))).isFalse();
    }
}
