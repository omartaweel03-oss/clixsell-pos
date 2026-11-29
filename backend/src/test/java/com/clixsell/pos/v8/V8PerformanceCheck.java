package com.clixsell.pos.v8;

import db.migration.V7__store_operations;
import db.migration.V8__sync_outbox;
import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.Statement;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * A12 performance check (run explicitly: {@code mvn -o test -Dtest=V8PerformanceCheck}; not part of the default
 * suite because it builds a large database). A disposable database with 50,000 completed invoices (100,000 lines,
 * payments, receipts), 2,000 products and 2,000 returns is migrated V6 → V7 → V8; V8 must finish within 180 s
 * (management decision A12) and its baseline must hold every record exactly once.
 */
class V8PerformanceCheck {

    static final int INVOICES = 50_000;
    static final int PRODUCTS = 2_000;
    static final int RETURNS = 2_000;
    static final long LIMIT_MS = 180_000;

    @TempDir
    Path dir;

    @Test
    void v8_on50000Invoices_withinTheApprovedLimit() throws Exception {
        Path db = dir.resolve("perf.db");
        String url = "jdbc:sqlite:" + db + "?foreign_keys=on";
        Flyway.configure().dataSource(url, null, null).locations("classpath:db/migration")
                .baselineOnMigrate(true).baselineVersion("1").target("6").load().migrate();
        try (Connection c = DriverManager.getConnection(url); Statement s = c.createStatement()) {
            c.setAutoCommit(false);
            String seq = "WITH RECURSIVE seq(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM seq WHERE x < %d) ";
            s.execute("INSERT INTO stores (store_id, name, status, created_at, guardian_enabled, next_invoice_number) VALUES "
                    + "(1, 'Perf', 'ACTIVE', '2026-01-01T09:00:00', 1, " + (INVOICES + 1) + ")");
            s.execute("INSERT INTO users (user_id, store_id, username, full_name, password_hash, role, status, created_at) VALUES "
                    + "(1, 1, 'perf.admin', 'Admin', 'x', 'STORE_ADMIN', 'ACTIVE', '2026-01-01T09:00:00'),"
                    + "(2, 1, 'perf.cashier', 'Cashier', 'x', 'CASHIER', 'ACTIVE', '2026-01-01T09:00:00')");
            s.execute("INSERT INTO suppliers (supplier_id, store_id, name) VALUES (1, 1, 'Perf Supplier')");
            s.execute(seq.formatted(PRODUCTS) + "INSERT INTO products (product_id, store_id, supplier_id, name, barcode, category, selling_price, "
                    + "quantity, min_stock, created_at, updated_at, cost_price) SELECT x, 1, 1, 'Product ' || x, printf('%08d', x), "
                    + "'general', 5, 1000, 5, '2026-01-01T09:00:00', '2026-01-01T09:00:00', 3 FROM seq");
            s.execute(seq.formatted(INVOICES) + "INSERT INTO sales (sale_id, store_id, cashier_id, invoice_number, status, subtotal, "
                    + "discount, tax_rate, tax, total, created_at, updated_at, completed_at) SELECT x, 1, 2, printf('INV-%06d', x), "
                    + "'COMPLETED', 10, 0, 0, 0, 10, '2026-02-01T10:00:00', '2026-02-01T10:00:00', '2026-02-01T10:00:00' FROM seq");
            s.execute(seq.formatted(INVOICES) + "INSERT INTO sale_items (sale_item_id, sale_id, product_id, product_name, barcode, "
                    + "quantity, unit_price, line_total, returned_quantity, unit_cost) SELECT 2 * x - 1, x, (x % " + PRODUCTS + ") + 1, "
                    + "'Product', '00000000', 1, 5, 5, CASE WHEN x <= " + RETURNS + " THEN 1 ELSE 0 END, 3 FROM seq "
                    + "UNION ALL SELECT 2 * x, x, ((x + 7) % " + PRODUCTS + ") + 1, 'Product', '00000000', 1, 5, 5, 0, 3 FROM seq");
            s.execute(seq.formatted(INVOICES) + "INSERT INTO payments (payment_id, sale_id, payment_method, amount, payment_status, paid_at) "
                    + "SELECT x, x, CASE x % 3 WHEN 0 THEN 'CASH' WHEN 1 THEN 'CARD' ELSE 'WALLET' END, 10, 'PAID', "
                    + "'2026-02-01T10:00:00' FROM seq");
            s.execute(seq.formatted(INVOICES) + "INSERT INTO receipts (sale_id, qr_code_value, issued_at) "
                    + "SELECT x, 'CLIXSELL-P' || x, '2026-02-01T10:00:00' FROM seq");
            s.execute(seq.formatted(RETURNS) + "INSERT INTO returns (store_id, sale_id, sale_item_id, product_id, cashier_id, quantity, "
                    + "reason, refund_amount, refund_method, return_date) SELECT 1, x, 2 * x - 1, (x % " + PRODUCTS + ") + 1, 2, 1, "
                    + "'Damaged', 5, 'CASH', '2026-02-02T09:00:00' FROM seq");
            c.commit();
        }
        long t7 = System.currentTimeMillis();
        V7__store_operations.migrate(db, null, null);
        t7 = System.currentTimeMillis() - t7;
        try (Connection c = DriverManager.getConnection(url); Statement s = c.createStatement()) {
            s.execute("INSERT INTO flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, "
                    + "execution_time, success) VALUES ((SELECT max(installed_rank) + 1 FROM flyway_schema_history), '7', "
                    + "'store operations', 'JDBC', 'db.migration.V7__store_operations', NULL, 'perf', 0, 1)");
        }
        V8__sync_outbox.Outcome o = V8__sync_outbox.migrate(db, null, null);
        try (Connection c = DriverManager.getConnection(url); Statement s = c.createStatement()) {
            long sales = count(s, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'SALE_COMPLETED' AND origin = 'BASELINE'");
            long returns = count(s, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'RETURN_RECORDED' AND origin = 'BASELINE'");
            long products = count(s, "SELECT COUNT(*) FROM sync_outbox WHERE event_type = 'PRODUCT_UPSERT' AND origin = 'BASELINE'");
            long gaps = count(s, "SELECT COUNT(*) FROM sync_outbox WHERE prev_outbox_id <> outbox_id - 1");
            System.out.printf("A12-PERF invoices=%d lines=%d products=%d returns=%d | V7=%d ms | V8=%d ms (limit %d ms) "
                            + "baselineEvents=%d sales=%d returns=%d products=%d gaps=%d dbBytes=%d%n",
                    INVOICES, 2 * INVOICES, PRODUCTS, RETURNS, t7, o.millis(), LIMIT_MS, o.baselineEvents(), sales, returns,
                    products, gaps, java.nio.file.Files.size(db));
            assertThat(sales).isEqualTo(INVOICES);
            assertThat(returns).isEqualTo(RETURNS);
            assertThat(products).isEqualTo(PRODUCTS);
            assertThat(gaps).isZero();
        }
        assertThat(o.millis()).isLessThan(LIMIT_MS);
        // after the migration: sealing every baseline payload (as the uploader will, in batches of 500)
        org.springframework.jdbc.datasource.SingleConnectionDataSource ds =
                new org.springframework.jdbc.datasource.SingleConnectionDataSource(url, true);
        try {
            org.springframework.jdbc.core.JdbcTemplate jdbc = new org.springframework.jdbc.core.JdbcTemplate(ds);
            org.springframework.transaction.support.TransactionTemplate tx = new org.springframework.transaction.support.TransactionTemplate(
                    new org.springframework.jdbc.datasource.DataSourceTransactionManager(ds));
            com.clixsell.pos.sync.PayloadSealer sealer = new com.clixsell.pos.sync.PayloadSealer(jdbc);
            long t = System.currentTimeMillis(), sealed = 0, batch;
            do {
                batch = tx.execute(st -> sealer.sealPending(500));
                sealed += batch;
            } while (batch > 0);
            t = System.currentTimeMillis() - t;
            System.out.printf("A12-SEAL sealed=%d in %d ms, unsealed left=%d%n", sealed, t,
                    jdbc.queryForObject("SELECT COUNT(*) FROM sync_outbox WHERE payload_hash IS NULL", Long.class));
            assertThat(sealed).isEqualTo(o.baselineEvents());
        } finally {
            ds.destroy();
        }
    }

    private static long count(Statement s, String q) throws Exception {
        try (ResultSet r = s.executeQuery(q)) {
            r.next();
            return r.getLong(1);
        }
    }
}
