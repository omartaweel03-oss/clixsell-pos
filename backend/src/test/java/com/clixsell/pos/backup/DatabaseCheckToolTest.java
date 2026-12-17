package com.clixsell.pos.backup;

import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Review M-04: the offline "db-check" used by the updater and setup before they rely on a database backup. Real
 * SQLite files on a temporary folder only (all migrations applied); the checked file is never changed.
 */
class DatabaseCheckToolTest {

    @TempDir
    Path dir;
    Path db;

    record Run(int code, String out) {
    }

    static Run check(String... args) {
        ByteArrayOutputStream o = new ByteArrayOutputStream();
        int code = DatabaseCheckTool.run(args, new PrintStream(o), new PrintStream(o));
        return new Run(code, o.toString(StandardCharsets.UTF_8).trim());
    }

    @BeforeEach
    void database() throws Exception {
        db = dir.resolve("clixsell.db");
        Flyway.configure().dataSource("jdbc:sqlite:" + db, null, null).locations("classpath:db/migration")
                .baselineOnMigrate(true).baselineVersion("1").load().migrate();
        RestoreToolTest.sql(db, "INSERT INTO stores (store_id, name, status, created_at, guardian_enabled, next_invoice_number) VALUES "
                + "(1, 'Check Shop', 'ACTIVE', '2026-11-01T09:00:00', 0, 1)");
    }

    @Test
    void soundDatabase_isOk_withItsSchemaVersion_andIsNotChanged() throws Exception {
        byte[] before = Files.readAllBytes(db);
        Run r = check("--database", db.toString());
        assertThat(r.code()).as(r.out()).isZero();
        assertThat(r.out()).startsWith("OK integrity ok, schema V" + RestoreTool.LATEST_SCHEMA + ",");
        assertThat(Files.readAllBytes(db)).isEqualTo(before);
    }

    @Test
    void v11RecordedButIncomplete_fails() throws Exception {
        RestoreToolTest.sql(db, "DROP TRIGGER trg_product_requests_update");
        Run r = check("--database", db.toString());
        assertThat(r.code()).as(r.out()).isEqualTo(1);
        assertThat(r.out()).isEqualTo("FAILED schema V11 is recorded but its tables or triggers are incomplete");
    }

    @Test
    void damagedDatabase_fails() throws Exception {
        long size = Files.size(db);
        try (RandomAccessFile f = new RandomAccessFile(db.toFile(), "rw")) {
            byte[] junk = new byte[4096];
            java.util.Arrays.fill(junk, (byte) 0x5a);
            f.seek(Math.max(4096, size / 2));   // a page in the middle, header kept
            f.write(junk);
        }
        Run r = check("--database", db.toString());
        assertThat(r.code()).as(r.out()).isEqualTo(1);
        assertThat(r.out()).startsWith("FAILED");
    }

    @Test
    void notCleanlyClosed_foreign_missing_andUsage_areRefused() throws Exception {
        Files.writeString(dir.resolve("clixsell.db-journal"), "hot journal");
        assertThat(check("--database", db.toString()).out()).contains("not closed cleanly");
        Files.delete(dir.resolve("clixsell.db-journal"));
        Path foreign = dir.resolve("other.db");
        RestoreToolTest.sql(foreign, "CREATE TABLE t (x INTEGER)");
        assertThat(check("--database", foreign.toString()).out()).contains("not a ClixSell database");
        assertThat(check("--database", dir.resolve("missing.db").toString()).code()).isEqualTo(1);
        assertThat(check().code()).isEqualTo(2);
        assertThat(check("--database").code()).isEqualTo(2);
    }
}
