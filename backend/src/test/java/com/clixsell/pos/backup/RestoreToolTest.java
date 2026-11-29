package com.clixsell.pos.backup;

import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.Statement;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * M5.3 (approval A7) — the offline restore tool, on disposable databases only: keeps the current database, puts
 * the backup in place, starts a new synchronization epoch with synchronization off, and refuses (changing nothing)
 * while the database is in use, for a damaged, foreign or newer backup, and without --yes.
 */
public class RestoreToolTest {

    @TempDir
    Path dir;
    Path db;
    Path backup;

    static void sql(Path f, String... s) throws Exception {
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + f + "?foreign_keys=on"); Statement st = c.createStatement()) {
            for (String x : s) st.execute(x);
        }
    }

    static long n(Path f, String q) throws Exception {
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + f); Statement st = c.createStatement(); ResultSet r = st.executeQuery(q)) {
            r.next();
            return r.getLong(1);
        }
    }

    record Run(int code, String out) {
    }

    Run restore(String... extra) {
        ByteArrayOutputStream o = new ByteArrayOutputStream();
        String[] args = new String[4 + extra.length];
        args[0] = "--database";
        args[1] = db.toString();
        args[2] = "--backup";
        args[3] = backup.toString();
        System.arraycopy(extra, 0, args, 4, extra.length);
        int code = RestoreTool.run(args, new PrintStream(o), new PrintStream(o));
        return new Run(code, o.toString(StandardCharsets.UTF_8));
    }

    @BeforeEach
    void databaseAndBackup() throws Exception {
        db = dir.resolve("clixsell.db");
        Flyway.configure().dataSource("jdbc:sqlite:" + db, null, null).locations("classpath:db/migration")
                .baselineOnMigrate(true).baselineVersion("1").load().migrate();
        sql(db, "INSERT INTO stores (store_id, name, status, created_at, guardian_enabled, next_invoice_number) VALUES "
                + "(1, 'Shini', 'ACTIVE', '2026-11-01T09:00:00', 0, 1)");
        backup = dir.resolve("clixsell-backup-20261129-100000.db");
        sql(db, "VACUUM INTO '" + backup + "'");
        // after the backup: more work, and synchronization was set up
        sql(db, "INSERT INTO stores (store_id, name, status, created_at, guardian_enabled, next_invoice_number) VALUES "
                        + "(2, 'Neshan', 'ACTIVE', '2026-11-02T09:00:00', 0, 1)",
                "UPDATE sync_installation SET enabled = 1, central_url = 'http://127.0.0.1:9', active_key_id = 'store-key-0001', epoch = 3");
    }

    @Test
    void dryRunFirst_thenRestore_currentKept_newEpoch_syncOff() throws Exception {
        String installation = (String) null;
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + db); Statement s = c.createStatement();
             ResultSet r = s.executeQuery("SELECT installation_id FROM sync_installation")) {
            r.next();
            installation = r.getString(1);
        }
        byte[] before = Files.readAllBytes(db);
        Run dry = restore();
        assertThat(dry.code()).isEqualTo(3);
        assertThat(dry.out()).contains("Dry run: nothing was changed");
        assertThat(Files.readAllBytes(db)).isEqualTo(before);

        Run r = restore("--yes");
        assertThat(r.code()).as(r.out()).isZero();
        assertThat(n(db, "SELECT COUNT(*) FROM stores")).isEqualTo(1);           // the backup's content
        assertThat(n(db, "SELECT epoch FROM sync_installation")).isEqualTo(4);    // beyond the current epoch 3
        assertThat(n(db, "SELECT enabled FROM sync_installation")).isZero();      // off until re-enabled
        assertThat(n(db, "SELECT COUNT(*) FROM sync_state WHERE last_error_code = 'RESTORED_NEW_EPOCH'")).isEqualTo(1);
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + db); Statement s = c.createStatement();
             ResultSet x = s.executeQuery("SELECT installation_id FROM sync_installation")) {
            x.next();
            assertThat(x.getString(1)).isEqualTo(installation); // identity unchanged (V8 protection kept)
        }
        Path kept;
        try (var files = Files.list(dir)) {
            kept = files.filter(p -> p.getFileName().toString().startsWith("clixsell-before-restore-")).findFirst().orElseThrow();
        }
        assertThat(n(kept, "SELECT COUNT(*) FROM stores")).isEqualTo(2);
        assertThat(n(kept, "SELECT epoch FROM sync_installation")).isEqualTo(3);
        assertThat(Files.exists(backup)).isTrue();
        assertThat(n(db, "SELECT COUNT(*) FROM pragma_integrity_check WHERE integrity_check = 'ok'")).isEqualTo(1);
    }

    @Test
    void refusedWhileTheDatabaseIsInUse() throws Exception {
        byte[] before = Files.readAllBytes(db);
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + db); Statement s = c.createStatement()) {
            s.execute("BEGIN IMMEDIATE");
            s.execute("UPDATE stores SET name = name WHERE store_id = 1"); // a running server holding a write
            Run r = restore("--yes");
            assertThat(r.code()).isEqualTo(1);
            assertThat(r.out()).contains("the database is in use: stop the store server first");
            s.execute("ROLLBACK");
        }
        assertThat(Files.readAllBytes(db)).isEqualTo(before);
        try (var files = Files.list(dir)) {
            assertThat(files.noneMatch(p -> p.getFileName().toString().startsWith("clixsell-before-restore-"))).isTrue();
        }
    }

    /** Integration guard: the tool's newest known schema is the newest migration this program ships. */
    @Test
    void latestSchemaMatchesTheNewestMigrationOnTheClasspath() throws Exception {
        int max = 0;
        for (org.springframework.core.io.Resource r : new org.springframework.core.io.support.PathMatchingResourcePatternResolver()
                .getResources("classpath*:db/migration/V*")) {
            java.util.regex.Matcher m = java.util.regex.Pattern.compile("^V(\\d+)__").matcher(String.valueOf(r.getFilename()));
            if (m.find()) max = Math.max(max, Integer.parseInt(m.group(1)));
        }
        assertThat(max).isGreaterThanOrEqualTo(9);
        assertThat(RestoreTool.LATEST_SCHEMA).isEqualTo(max);
    }

    /** Regression: an IDLE running server holds no SQLite lock; its server lock file must stop the restore. */
    @Test
    void refusedWhileAServerHoldsTheServerLock_evenWhenIdle() throws Exception {
        byte[] before = Files.readAllBytes(db);
        ServerProcessLock server = new ServerProcessLock("jdbc:sqlite:" + db + "?foreign_keys=on");
        try {
            assertThat(server.held()).isTrue();
            Run r = restore("--yes");
            assertThat(r.code()).isEqualTo(1);
            assertThat(r.out()).contains("the store server is running on this database: stop it first");
        } finally {
            server.release();
        }
        assertThat(Files.readAllBytes(db)).isEqualTo(before);
        assertThat(restore("--yes").code()).isZero(); // stopped: the restore goes ahead
    }

    @Test
    void damagedForeignOrNewerBackups_refused_nothingChanged() throws Exception {
        byte[] before = Files.readAllBytes(db);
        Files.write(backup, "not a database at all".getBytes(StandardCharsets.UTF_8));
        assertThat(restore("--yes").out()).contains("the backup cannot be read as a database");
        Files.delete(backup);
        sql(backup, "CREATE TABLE notes (x TEXT)");
        assertThat(restore("--yes").out()).contains("is not a ClixSell database");
        Files.delete(backup);
        sql(db, "VACUUM INTO '" + backup + "'");
        sql(backup, "INSERT INTO flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, "
                + "execution_time, success) VALUES (999, '99', 'future', 'SQL', 'V99__future.sql', 0, 'x', 0, 1)");
        assertThat(restore("--yes").out()).contains("newer than this program");
        assertThat(Files.readAllBytes(db)).isEqualTo(before);
        backup = db;
        assertThat(restore("--yes").out()).contains("the backup is the database itself");
    }
}
