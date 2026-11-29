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
 * V9 (approval A2): an OPTIONAL e-mail address per user account, unique when present, so a user may sign in with
 * the username or the e-mail. Strictly after V8. Same method as V7/V8: pre-flight (sound version-8 database, no
 * email column yet), a verified VACUUM INTO backup, one transaction, verifyAfter (every existing table and every
 * existing column byte-identical; all e-mails empty), recovery of a rolled-back attempt.
 * Users are never synchronized (A1-c): no sync trigger reads this column.
 */
public class V9__user_email extends BaseJavaMigration {

    private static final Logger log = LoggerFactory.getLogger(V9__user_email.class);
    public static final String BACKUP_PREFIX = "clixsell-backup-before-v9-";

    static final List<String> STEPS = List.of(
            "ALTER TABLE users ADD COLUMN email TEXT CHECK (email IS NULL OR (length(email) BETWEEN 6 AND 254 "
                    + "AND email = lower(email) AND email = trim(email) AND instr(email, '@') > 1 AND instr(email, ' ') = 0))",
            "CREATE UNIQUE INDEX ux_users_email ON users (email) WHERE email IS NOT NULL");

    @Override
    public Integer getChecksum() {
        CRC32 crc = new CRC32();
        for (String s : STEPS) crc.update(s.getBytes(StandardCharsets.UTF_8));
        return (int) crc.getValue();
    }

    @Override
    public boolean canExecuteInTransaction() {
        return false; // VACUUM INTO (the backup) cannot run inside a transaction
    }

    public record Outcome(Path backup, long millis) {
    }

    @Override
    public void migrate(Context context) throws Exception {
        Connection c = context.getConnection();
        String file = one(c, "SELECT file FROM pragma_database_list WHERE name = 'main'");
        Outcome o = apply(c, file == null || file.isBlank() ? null : Path.of(file), null, null);
        if (o.backup() != null) log.info("Database backup written and checked: {}", o.backup());
        log.info("V9 optional user e-mail added in {} ms; existing rows kept unchanged", o.millis());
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
            if (dbFile == null) throw new IllegalStateException("The database has data but no file to back up next to; nothing was changed");
            backup = dbFile.toAbsolutePath().getParent().resolve(backupName != null ? backupName : backupName());
            try {
                V7__store_operations.writeBackup(c, backup, rows, hashes, columns);
            } catch (Exception e) {
                throw new IllegalStateException("Backup failed; the database was not changed: " + e.getMessage(), e);
            }
        }
        boolean autoCommit = c.getAutoCommit();
        c.setAutoCommit(false);
        try {
            int step = 0;
            for (String s : STEPS) {
                exec(c, s);
                if (afterStep != null) afterStep.accept(step++);
            }
            verifyAfter(c, rows, hashes, columns, objects);
            c.commit();
        } catch (Exception e) {
            c.rollback();
            throw e;
        } finally {
            c.setAutoCommit(autoCommit);
        }
        return new Outcome(backup, (System.nanoTime() - start) / 1_000_000);
    }

    static String backupName() {
        byte[] r = new byte[4];
        new SecureRandom().nextBytes(r);
        return BACKUP_PREFIX + LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss-SSS"))
                + "-" + HexFormat.of().formatHex(r) + ".db";
    }

    static boolean hasEmail(Connection c) throws SQLException {
        return count(c, "SELECT COUNT(*) FROM pragma_table_info('users') WHERE name = 'email'") > 0;
    }

    /** Stops before ANY change (no backup, no schema) unless this is a sound version-8 database without the column. */
    static void preflight(Connection c) throws SQLException {
        if (!"ok".equalsIgnoreCase(one(c, "PRAGMA integrity_check"))) throw new IllegalStateException("Integrity check failed; nothing was changed");
        if (count(c, "SELECT COUNT(*) FROM pragma_foreign_key_check") > 0) {
            throw new IllegalStateException("Broken references in the database; nothing was changed");
        }
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'flyway_schema_history'") > 0) {
            String v = one(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1");
            if (!"8".equals(v)) throw new IllegalStateException("Database schema is at version " + v + ", not 8; nothing was changed");
        }
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'sync_outbox'") == 0) {
            throw new IllegalStateException("V8 (sync_outbox) is missing; V9 runs only after V8; nothing was changed");
        }
        if (hasEmail(c)) throw new IllegalStateException("users.email already exists; nothing was changed");
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'ux_users_email'") > 0) {
            throw new IllegalStateException("Index ux_users_email already exists; nothing was changed");
        }
    }

    static void verifyAfter(Connection c, Map<String, Long> rows, Map<String, String> hashes,
                            Map<String, List<String>> columns, TreeSet<String> objectsBefore) throws Exception {
        if (!counts(c, rows.keySet()).equals(rows)) throw new IllegalStateException("Row counts changed; rolled back");
        if (!hashes(c, columns).equals(hashes)) throw new IllegalStateException("Existing data changed; rolled back");
        TreeSet<String> now = objects(c);
        for (String o : objectsBefore) if (!now.contains(o)) throw new IllegalStateException("Lost " + o + "; rolled back");
        if (!hasEmail(c) || count(c, "SELECT COUNT(*) FROM users WHERE email IS NOT NULL") != 0) {
            throw new IllegalStateException("users.email missing or not empty; rolled back");
        }
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'ux_users_email'") != 1) {
            throw new IllegalStateException("Unique e-mail index missing; rolled back");
        }
        if (count(c, "SELECT COUNT(*) FROM pragma_foreign_key_check") > 0) throw new IllegalStateException("Broken references; rolled back");
        if (!"ok".equalsIgnoreCase(one(c, "PRAGMA quick_check"))) throw new IllegalStateException("quick_check failed; rolled back");
    }

    /** True when the history holds a FAILED version 9 attempt and V9 left nothing (no column, no index). */
    public static boolean failedAttemptLeftNoChanges(Connection c, String historyTable) throws SQLException {
        String h = '"' + historyTable.replace("\"", "\"\"") + '"';
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = '" + historyTable.replace("'", "''") + "'") == 0) return false;
        if (count(c, "SELECT COUNT(*) FROM " + h + " WHERE version = '9' AND success = 0") == 0) return false;
        if (count(c, "SELECT COUNT(*) FROM " + h + " WHERE success = 1 AND CAST(version AS INTEGER) >= 9") > 0) return false;
        return !hasEmail(c) && count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'ux_users_email'") == 0;
    }
}
