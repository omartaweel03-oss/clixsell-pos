package com.clixsell.pos.v10;

import com.clixsell.pos.config.FailedV7AttemptRecovery;
import db.migration.V10__multi_currency;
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
 * V10 multi-currency on disposable databases: a populated version-9 database keeps every row, column and shift result;
 * the financial rules hold in the database itself (even against direct SQL); F1, F2 and recovery.
 * The rate 3.20 ILS per USD is a test fixture, not a market rate.
 */
public class V10MigrationValidationTest {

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

    static TreeMap<String, List<String>> dump(Connection c, List<String> skip) throws SQLException {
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
                    for (int i = 1; i <= cols; i++) {
                        if (skip.contains(t + "." + r.getMetaData().getColumnName(i))) continue;
                        b.append(r.getMetaData().getColumnName(i)).append('=').append(r.getString(i)).append(';');
                    }
                    rows.add(b.toString());
                }
            }
            out.put(t, rows);
        }
        return out;
    }

    /** Version 9 with V6-era data, then V7–V9 through Flyway, then shifts (one closed with history, one open). */
    @BeforeEach
    void populatedVersion9() throws Exception {
        db = dir.resolve("clixsell.db");
        flyway("6").migrate();
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "INSERT INTO stores (store_id, name, status, created_at, guardian_enabled, next_invoice_number) VALUES "
                            + "(1, 'Shini', 'ACTIVE', '2026-11-01T09:00:00', 0, 1), (2, 'Neshan', 'ACTIVE', '2026-11-01T09:00:00', 0, 1)",
                    "INSERT INTO users (user_id, store_id, username, full_name, password_hash, role, status, created_at) VALUES "
                            + "(4, 1, 'shini.admin', 'Ahmad', 'h', 'STORE_ADMIN', 'ACTIVE', 'a'), (5, 1, 'shini.cashier', 'Lina', 'h', 'CASHIER', 'ACTIVE', 'a'),"
                            + "(8, 2, 'neshan.admin', 'Huda', 'h', 'STORE_ADMIN', 'ACTIVE', 'a'), (6, 2, 'neshan.cashier', 'Rana', 'h', 'CASHIER', 'ACTIVE', 'a')",
                    "INSERT INTO suppliers (supplier_id, store_id, name) VALUES (1, 1, 'Dairy Co')",
                    "INSERT INTO products (product_id, store_id, supplier_id, name, barcode, category, selling_price, quantity, min_stock, "
                            + "created_at, updated_at, cost_price) VALUES (1, 1, 1, 'Milk', '22222222', 'dairy', 100, 500, 5, 'a', 'a', 60)");
        }
        flyway("9").migrate();
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "INSERT INTO cash_drawers (drawer_id, store_id, name, created_at) VALUES (1, 1, 'Main', 'a'), (2, 1, 'Second', 'a')",
                    // shift 1: a cash sale of 100.00, a cash in of 20.00, then closed at the right amount
                    "INSERT INTO cash_shifts (shift_id, store_id, drawer_id, cashier_id, status, opened_at, opening_cash_minor) VALUES (1, 1, 1, 5, 'OPEN', 'a', 50000)");
            sql(c, sale(1, "'INV-000001'", 1, 1));
            sql(c,
                    "INSERT INTO cash_movements (store_id, shift_id, type, amount_minor, reason, created_by, created_at, request_key) "
                            + "VALUES (1, 1, 'CASH_IN', 2000, 'Change from the safe', 4, 'a', 'mv-key-000001')",
                    "UPDATE cash_shifts SET status = 'CLOSED', closed_at = 'b', closed_by = 5, close_kind = 'CASHIER', expected_cash_minor = 62000, "
                            + "counted_cash_minor = 62000, difference_minor = 0, version = 1 WHERE shift_id = 1");
        }
    }

    /** A completed CASH sale of 1 × Milk (100.00) in shift (or none), with its payment. */
    static String[] sale(int id, String invoice, int qty, Integer shift) {
        return new String[]{"INSERT INTO sales (sale_id, store_id, cashier_id, invoice_number, status, subtotal, discount, tax_rate, tax, total, created_at, "
                + "updated_at, completed_at, shift_id) VALUES (" + id + ", 1, 5, " + invoice + ", 'COMPLETED', " + (100 * qty) + ", 0, 0, 0, "
                + (100 * qty) + ", 'a', 'a', 'a', " + shift + ")",
                "INSERT INTO sale_items (sale_id, product_id, product_name, barcode, quantity, unit_price, line_total, unit_cost) VALUES ("
                + id + ", 1, 'Milk', '22222222', " + qty + ", 100, " + (100 * qty) + ", 60)",
                "INSERT INTO payments (sale_id, payment_method, amount, payment_status, paid_at) VALUES (" + id + ", 'CASH', " + (100 * qty) + ", 'PAID', 'a')"};
    }

    @Test
    void populatedV9_everythingKept_shiftResultsUnchanged_newObjectsEmpty_verifiedBackup() throws Exception {
        TreeMap<String, List<String>> before;
        try (Connection c = DriverManager.getConnection(url())) {
            before = dump(c, List.of());
        }
        V10__multi_currency.Outcome o = V10__multi_currency.migrate(db, null, null);
        assertThat(o.backup().getFileName().toString()).startsWith("clixsell-backup-before-v10-");
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(dump(c, List.of("cash_movements.currency", "sales.cash_currency")).entrySet().stream()
                    .filter(e -> before.containsKey(e.getKey())).toList()).isEqualTo(before.entrySet().stream().toList());
            assertThat(n(c, "SELECT COUNT(*) FROM sales WHERE cash_currency = 'ILS'")).isEqualTo(n(c, "SELECT COUNT(*) FROM sales"));
            assertThat(n(c, "SELECT expected_minor FROM v_shift_cash_expected WHERE shift_id = 1 AND currency = 'ILS'")).isEqualTo(62000);
            assertThat(n(c, "SELECT COUNT(*) FROM currencies")).isEqualTo(4);
            assertThat(n(c, "SELECT minor_units FROM currencies WHERE code = 'JOD'")).isEqualTo(3);
            assertThat(n(c, "SELECT COUNT(*) FROM payment_fx")).isZero();
        }
        try (Connection b = DriverManager.getConnection("jdbc:sqlite:" + o.backup())) {
            assertThat(dump(b, List.of())).isEqualTo(before);
        }
    }

    /** Store 1 accepts USD at a manual 3.20 for business day 2026-11-29; an open shift with ILS 500.00 and USD 0.00. */
    void fxReady(Connection c, long ilsOpening) throws SQLException {
        sql(c, "INSERT INTO store_fx_settings (store_id, updated_by, updated_at) VALUES (1, 4, 'a')",
                "INSERT INTO store_fx_policy (store_id, currency, accept_cash, mode, updated_by, updated_at) VALUES (1, 'USD', 1, 'MANUAL_DAILY', 4, 'a')",
                "INSERT INTO store_applied_rates (store_id, currency, business_date, ils_per_unit_ppm, basis, approved_by, reason, created_at) "
                        + "VALUES (1, 'USD', '2026-11-29', 3200000, 'MANUAL', 4, 'Test fixture rate', 'a')",
                "INSERT INTO cash_shifts (shift_id, store_id, drawer_id, cashier_id, status, opened_at, opening_cash_minor) VALUES (2, 1, 2, 5, 'OPEN', 'a', "
                        + ilsOpening + ")",
                "INSERT INTO shift_currency_cash (shift_id, store_id, currency, opening_minor, initialized_by, initialized_at) VALUES (2, 1, 'USD', 0, 5, 'a')");
    }

    /** The approved example: invoice 200.00 ILS, 100.00 USD received at 3.20 = 320.00 ILS, change 120.00 ILS. */
    static String[] fxSale(int id, long changeMinor, long convertedMinor) {
        return new String[]{
                "INSERT INTO sales (sale_id, store_id, cashier_id, invoice_number, status, subtotal, discount, tax_rate, tax, total, created_at, "
                        + "updated_at, completed_at, shift_id, cash_currency) VALUES (" + id + ", 1, 5, 'INV-FX-" + id + "', 'COMPLETED', 200, 0, 0, 0, 200, "
                        + "'a', 'a', 'a', 2, 'USD')",
                "INSERT INTO sale_items (sale_id, product_id, product_name, barcode, quantity, unit_price, line_total, unit_cost) VALUES ("
                        + id + ", 1, 'Milk', '22222222', 2, 100, 200, 60)",
                "INSERT INTO payments (sale_id, payment_method, amount, payment_status, paid_at, tendered_minor, change_minor) VALUES (" + id
                        + ", 'CASH', 200, 'PAID', 'a', " + convertedMinor + ", " + changeMinor + ")",
                "INSERT INTO payment_fx (sale_id, store_id, shift_id, currency, tendered_foreign_minor, applied_rate_id, ils_per_unit_ppm, rate_basis, "
                        + "rate_business_date, rate_source_text, converted_ils_minor, payable_ils_minor, change_ils_minor, created_at) VALUES (" + id
                        + ", 1, 2, 'USD', " + (convertedMinor * 100 / 320) + ", 1, 3200000, 'MANUAL', '2026-11-29', 'MANUAL 3.20 by shini.admin', "
                        + convertedMinor + ", 20000, " + changeMinor + ", 'a')"};
    }

    void inTx(Connection c, String... statements) throws SQLException {
        c.setAutoCommit(false);
        try {
            sql(c, statements);
            c.commit();
        } catch (SQLException e) {
            c.rollback();
            throw e;
        } finally {
            c.setAutoCommit(true);
        }
    }

    @Test
    void approvedExample_drawerPerCurrency_andTheDatabaseRefusesUnsafeFx() throws Exception {
        V10__multi_currency.migrate(db, null, null);
        try (Connection c = DriverManager.getConnection(url())) {
            fxReady(c, 50000);
            inTx(c, fxSale(10, 12000, 32000));
            assertThat(n(c, "SELECT expected_minor FROM v_shift_cash_expected WHERE shift_id = 2 AND currency = 'ILS'")).isEqualTo(50000 - 12000);
            assertThat(n(c, "SELECT expected_minor FROM v_shift_cash_expected WHERE shift_id = 2 AND currency = 'USD'")).isEqualTo(10000);
            assertThat(n(c, "SELECT CAST(round(amount * 100) AS INTEGER) FROM payments WHERE sale_id = 10")).isEqualTo(20000);
            // locked copy: immutable
            assertThatThrownBy(() -> sql(c, "UPDATE payment_fx SET change_ils_minor = 0 WHERE sale_id = 10")).hasMessageContaining("FX_PAYMENT_FIXED");
            // a foreign-cash sale cannot commit without its payment_fx row (deferred key)
            String[] noFx = fxSale(11, 12000, 32000);
            assertThatThrownBy(() -> inTx(c, noFx[0], noFx[1], noFx[2])).hasMessageContaining("FOREIGN KEY");
            assertThat(n(c, "SELECT COUNT(*) FROM sales WHERE sale_id = 11")).isZero();
            // change not available in the ILS drawer (only 380.00 left; ask 400.00 change)
            assertThatThrownBy(() -> inTx(c, fxSale(12, 40000, 60000))).hasMessageContaining("CHANGE_UNAVAILABLE");
            // conversion must be exact: a wrong converted amount is refused by the CHECK
            String[] wrong = fxSale(13, 12000, 32000);
            wrong[3] = wrong[3].replace("'USD', 10000, 1, 3200000", "'USD', 9999, 1, 3200000"); // 99.99 USD is not 320.00 ILS
            assertThatThrownBy(() -> inTx(c, wrong)).hasMessageContaining("CHECK");
            // a rate that is not the store's applied rate is refused by the trigger
            String[] otherRate = fxSale(15, 12000, 32000);
            otherRate[3] = otherRate[3].replace("3200000, 'MANUAL'", "3100000, 'MANUAL'");
            assertThatThrownBy(() -> inTx(c, otherRate)).hasMessageContaining("FX_PAYMENT_INVALID");
            // change that cannot be paid with physical ILS (unit 10 agorot): refused, never rounded
            String[] odd = fxSale(14, 12005, 32005);
            assertThatThrownBy(() -> inTx(c, odd)).hasMessageMatching("(?s).*(CHANGE_NOT_PAYABLE|CHECK).*");
            // foreign cash out beyond the USD in the drawer; ILS cash out beyond ILS
            assertThatThrownBy(() -> sql(c, "INSERT INTO cash_movements (store_id, shift_id, type, amount_minor, reason, created_by, created_at, "
                    + "request_key, currency) VALUES (1, 2, 'CASH_OUT', 10001, 'Too much', 4, 'a', 'mv-usd-out-1', 'USD')"))
                    .hasMessageContaining("DRAWER_INSUFFICIENT");
            sql(c, "INSERT INTO cash_movements (store_id, shift_id, type, amount_minor, reason, created_by, created_at, request_key, currency) "
                    + "VALUES (1, 2, 'CASH_OUT', 10000, 'To the safe', 4, 'a', 'mv-usd-out-2', 'USD')");
            assertThat(n(c, "SELECT expected_minor FROM v_shift_cash_expected WHERE shift_id = 2 AND currency = 'USD'")).isZero();
            // closing: all currencies counted, at the database's own expectation, or nothing
            assertThatThrownBy(() -> sql(c, "UPDATE cash_shifts SET status = 'CLOSED', closed_at = 'b', closed_by = 5, close_kind = 'CASHIER', "
                    + "expected_cash_minor = 38000, counted_cash_minor = 38000, difference_minor = 0, version = 1 WHERE shift_id = 2"))
                    .hasMessageContaining("SHIFT_CURRENCY_NOT_COUNTED");
            assertThatThrownBy(() -> sql(c, "UPDATE shift_currency_cash SET expected_minor = 5, counted_minor = 5, difference_minor = 0 "
                    + "WHERE shift_id = 2")).hasMessageContaining("SHIFT_CURRENCY_COUNT_INVALID");
            assertThatThrownBy(() -> sql(c, "UPDATE shift_currency_cash SET expected_minor = 0, counted_minor = 100, difference_minor = 100 "
                    + "WHERE shift_id = 2")).hasMessageContaining("CHECK"); // a difference needs a note
            sql(c, "UPDATE shift_currency_cash SET expected_minor = 0, counted_minor = 0, difference_minor = 0 WHERE shift_id = 2",
                    "UPDATE cash_shifts SET status = 'CLOSED', closed_at = 'b', closed_by = 5, close_kind = 'CASHIER', expected_cash_minor = 38000, "
                            + "counted_cash_minor = 38000, difference_minor = 0, version = 1 WHERE shift_id = 2");
            // frozen after closing
            assertThatThrownBy(() -> sql(c, "INSERT INTO shift_currency_cash (shift_id, store_id, currency, opening_minor, initialized_by, "
                    + "initialized_at) VALUES (2, 1, 'EUR', 0, 4, 'a')")).hasMessageContaining("SHIFT_CURRENCY_NOT_ALLOWED");
        }
    }

    @Test
    void rateAttribution_autoNeverHuman_manualNeedsAdminAndReason_revisionsAreNewRows_nullsRefused() throws Exception {
        V10__multi_currency.migrate(db, null, null);
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "INSERT INTO store_fx_settings (store_id, updated_by, updated_at) VALUES (1, 4, 'a')",
                    "INSERT INTO store_fx_policy (store_id, currency, accept_cash, margin_bps, updated_by, updated_at) VALUES (1, 'EUR', 1, 100, 4, 'a')",
                    "INSERT INTO fx_published_rates (provider, currency, rate_date, quoted_units, source_value, ils_per_unit_ppm, fetched_at, response_sha256) "
                            + "VALUES ('TEST', 'EUR', '2026-11-27', 1, '4.0000', 4000000, 'a', '" + "a".repeat(64) + "')");
            String auto = "INSERT INTO store_applied_rates (store_id, currency, business_date, ils_per_unit_ppm, basis, published_rate_id, "
                    + "policy_version, margin_bps, generated_by, created_at) VALUES (1, 'EUR', '%s', %d, 'POLICY_AUTO', 1, 0, 100, '%s', 'a')";
            // wrong arithmetic, a human pretending to be the system, too old (4 days limit): refused
            assertThatThrownBy(() -> sql(c, auto.formatted("2026-11-29", 3999999, "SYSTEM:fx-daily-rate"))).hasMessageContaining("FX_APPLIED_AUTO_INVALID");
            assertThatThrownBy(() -> sql(c, auto.formatted("2026-11-29", 3960000, "shini.admin"))).hasMessageContaining("CHECK");
            assertThatThrownBy(() -> sql(c, auto.formatted("2026-12-02", 3960000, "SYSTEM:fx-daily-rate"))).hasMessageContaining("FX_APPLIED_AUTO_INVALID");
            sql(c, auto.formatted("2026-11-29", 3960000, "SYSTEM:fx-daily-rate"));     // 4.0000 − 1% = 3.96
            assertThat(n(c, "SELECT COUNT(*) FROM fx_audit WHERE action = 'APPLIED_GENERATED' AND actor_type = 'SYSTEM' AND actor_user_id IS NULL")).isEqualTo(1);
            // a manual rate needs a Store Admin and a reason; a cashier cannot
            assertThatThrownBy(() -> sql(c, "INSERT INTO store_applied_rates (store_id, currency, business_date, ils_per_unit_ppm, basis, approved_by, "
                    + "reason, created_at) VALUES (1, 'EUR', '2026-11-30', 3900000, 'MANUAL', 5, 'Cashier try', 'a')")).hasMessageContaining("FX_APPLIED_MANUAL_INVALID");
            assertThatThrownBy(() -> sql(c, "INSERT INTO store_applied_rates (store_id, currency, business_date, ils_per_unit_ppm, basis, approved_by, "
                    + "created_at) VALUES (1, 'EUR', '2026-11-30', 3900000, 'MANUAL', 4, 'a')")).hasMessageContaining("CHECK");
            // an official correction is a new revision; the original row stays; the old revision can no longer back a new rate
            sql(c, "INSERT INTO fx_published_rates (provider, currency, rate_date, revision, supersedes_id, quoted_units, source_value, ils_per_unit_ppm, "
                    + "fetched_at, response_sha256) VALUES ('TEST', 'EUR', '2026-11-27', 2, 1, 1, '4.0100', 4010000, 'b', '" + "b".repeat(64) + "')");
            assertThatThrownBy(() -> sql(c, "UPDATE fx_published_rates SET ils_per_unit_ppm = 1 WHERE published_rate_id = 1")).hasMessageContaining("FX_PUBLISHED_IMMUTABLE");
            assertThatThrownBy(() -> sql(c, auto.formatted("2026-11-30", 3960000, "SYSTEM:fx-daily-rate"))).hasMessageContaining("FX_APPLIED_AUTO_INVALID");
            assertThat(n(c, "SELECT COUNT(*) FROM fx_audit WHERE action = 'PUBLISHED_REVISED'")).isEqualTo(1);
            // withdrawal: once, by the system (no user) with a reason; no other change; no delete
            sql(c, "UPDATE store_applied_rates SET status = 'WITHDRAWN', withdrawn_at = 'c', withdrawn_reason = 'SOURCE_REVISED' WHERE applied_rate_id = 1");
            assertThatThrownBy(() -> sql(c, "UPDATE store_applied_rates SET withdrawn_reason = 'other' WHERE applied_rate_id = 1")).hasMessageContaining("FX_APPLIED_FIXED");
            assertThatThrownBy(() -> sql(c, "DELETE FROM store_applied_rates")).hasMessageContaining("FX_APPLIED_FIXED");
            // NULLs in required fields never pass
            assertThatThrownBy(() -> sql(c, "INSERT INTO store_fx_policy (store_id, currency, accept_cash, updated_by, updated_at) VALUES (1, 'USD', NULL, 4, 'a')"))
                    .hasMessageMatching("(?s).*(NOT NULL|CHECK).*");
            assertThatThrownBy(() -> sql(c, "INSERT INTO fx_published_rates (provider, currency, rate_date, quoted_units, source_value, ils_per_unit_ppm, "
                    + "fetched_at, response_sha256) VALUES ('TEST', 'USD', '2026-11-27', 1, '3', NULL, 'a', '" + "c".repeat(64) + "')")).hasMessageContaining("NOT NULL");
            // policy changes are audited (store isolation: another store's admin cannot write store 1's policy)
            assertThatThrownBy(() -> sql(c, "INSERT INTO store_fx_policy (store_id, currency, updated_by, updated_at) VALUES (1, 'JOD', 8, 'a')"))
                    .hasMessageContaining("FOREIGN KEY");
            assertThat(n(c, "SELECT COUNT(*) FROM fx_audit WHERE action = 'POLICY_CHANGED'")).isEqualTo(1);
        }
    }

    @Test
    void F1_refusedBeforeAnyChange_F2_rolledBackWithBackupKept_thenFlywayRecovery() throws Exception {
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "CREATE TABLE payment_fx (x INTEGER)");
        }
        long files = Files.list(dir).count();
        assertThatThrownBy(() -> V10__multi_currency.migrate(db, null, null)).hasMessageContaining("payment_fx already exists");
        assertThat(Files.list(dir).count()).isEqualTo(files);
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "DROP TABLE payment_fx");
        }
        TreeMap<String, List<String>> before;
        try (Connection c = DriverManager.getConnection(url())) {
            before = dump(c, List.of());
        }
        assertThatThrownBy(() -> V10__multi_currency.migrate(db, step -> { if (step == 30) throw new IllegalStateException("boom"); }, null))
                .hasMessageContaining("boom");
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(dump(c, List.of())).isEqualTo(before);
            assertThat(n(c, "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('currencies', 'v_shift_cash_expected')")).isZero();
            assertThat(n(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name = 'trg_shift_expected'")).isEqualTo(1);
        }
        assertThat(Files.list(dir).filter(p -> p.getFileName().toString().startsWith("clixsell-backup-before-v10-")).count()).isEqualTo(1);
        // the Flyway path: a failed attempt (index name taken -> refused) is cleared once the cause is gone
        try (Connection c = DriverManager.getConnection(url())) {
            sql(c, "CREATE TABLE fx_audit (x INTEGER)");
        }
        assertThatThrownBy(() -> flyway("10").migrate()).hasStackTraceContaining("fx_audit already exists");
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE version = '10' AND success = 0")).isEqualTo(1);
            sql(c, "DROP TABLE fx_audit");
        }
        assertThat(FailedV7AttemptRecovery.clearRolledBackV10Attempt(flyway("10"))).isTrue();
        flyway("10").migrate();
        try (Connection c = DriverManager.getConnection(url())) {
            assertThat(n(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1")).isEqualTo(10);
            assertThat(n(c, "SELECT COUNT(*) FROM flyway_schema_history WHERE success = 0")).isZero();
        }
        assertThat(flyway("10").migrate().migrationsExecuted).isZero();
    }
}
