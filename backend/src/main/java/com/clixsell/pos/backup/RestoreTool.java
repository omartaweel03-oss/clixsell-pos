package com.clixsell.pos.backup;

import java.io.PrintStream;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * M5.3 (approval A7) — offline restore, with the store server STOPPED:
 * <pre>java -jar clixsell-backend.jar restore --database &lt;clixsell.db&gt; --backup &lt;backup.db&gt; [--yes]</pre>
 * <ol>
 *   <li>Refuses while anything holds the database (the server must be stopped) or when the files are the same.</li>
 *   <li>Checks the backup: integrity, a ClixSell schema history, not newer than this version of the program.</li>
 *   <li>Without {@code --yes}: prints what it would do and changes nothing.</li>
 *   <li>Keeps the current database: a checked copy {@code clixsell-before-restore-<time>.db} next to it (never
 *       deleted by the tool).</li>
 *   <li>Writes the backup to a temporary file, starts a NEW synchronization epoch there (epoch + 1, beyond the
 *       current database's, synchronization switched off), checks it, then replaces the database in one move.</li>
 * </ol>
 * Why a new epoch: the restored outbox reuses numbers the central server may already hold. With the new epoch the
 * central server stops at the first event (EPOCH_MISMATCH) instead of mixing two histories; linking the epochs is a
 * manual decision of the central administrator. Real restores of an operational database need their own approval.
 */
public final class RestoreTool {

    /** The newest schema this program knows (Flyway migrations V1…V10); RestoreToolTest checks it against the classpath. */
    static final int LATEST_SCHEMA = 10;

    private RestoreTool() {
    }

    public static int run(String[] args, PrintStream out, PrintStream err) {
        Map<String, String> o = new LinkedHashMap<>();
        for (int i = 0; i < args.length; i++) {
            if (args[i].equals("--yes")) o.put("yes", "true");
            else if (args[i].startsWith("--") && i + 1 < args.length) o.put(args[i].substring(2), args[++i]);
            else {
                err.println("usage: restore --database <clixsell.db> --backup <backup.db> [--yes]");
                return 2;
            }
        }
        if (!o.containsKey("database") || !o.containsKey("backup")) {
            err.println("usage: restore --database <clixsell.db> --backup <backup.db> [--yes]");
            return 2;
        }
        try {
            return restore(Path.of(o.get("database")), Path.of(o.get("backup")), o.containsKey("yes"), out);
        } catch (Exception e) {
            err.println("Restore refused, nothing was changed: " + e.getMessage());
            return 1;
        }
    }

    static int restore(Path db, Path backup, boolean yes, PrintStream out) throws Exception {
        db = db.toAbsolutePath().normalize();
        backup = backup.toAbsolutePath().normalize();
        if (!Files.isRegularFile(db, LinkOption.NOFOLLOW_LINKS)) throw new IllegalStateException("database file not found: " + db);
        if (!Files.isRegularFile(backup, LinkOption.NOFOLLOW_LINKS)) throw new IllegalStateException("backup file not found: " + backup);
        if (Files.isSameFile(db, backup)) throw new IllegalStateException("the backup is the database itself");
        // the running server holds this lock for its whole life; keep it ourselves until the restore is done
        try (java.nio.channels.FileChannel ch = java.nio.channels.FileChannel.open(ServerProcessLock.lockFile(db),
                java.nio.file.StandardOpenOption.CREATE, java.nio.file.StandardOpenOption.WRITE)) {
            java.nio.channels.FileLock held;
            try {
                held = ch.tryLock();
            } catch (java.nio.channels.OverlappingFileLockException e) {
                held = null;
            }
            if (held == null) throw new IllegalStateException("the store server is running on this database: stop it first");
            try {
                return restoreLocked(db, backup, yes, out);
            } finally {
                held.release();
            }
        }
    }

    private static int restoreLocked(Path db, Path backup, boolean yes, PrintStream out) throws Exception {
        requireNotInUse(db);
        int backupVersion = checkDatabase(backup, "the backup");
        if (backupVersion > LATEST_SCHEMA) {
            throw new IllegalStateException("the backup has schema version " + backupVersion + ", newer than this program ("
                    + LATEST_SCHEMA + ")");
        }
        int currentVersion = checkDatabase(db, "the current database");
        int currentEpoch = epoch(db);
        Path keep = db.resolveSibling("clixsell-before-restore-" + LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss")) + ".db");
        out.println("Database:      " + db + " (schema " + currentVersion + (currentEpoch > 0 ? ", sync epoch " + currentEpoch : "") + ")");
        out.println("Backup:        " + backup + " (schema " + backupVersion + ")");
        out.println("Kept as:       " + keep);
        if (!yes) {
            out.println("Dry run: nothing was changed. Run again with --yes to restore.");
            return 3;
        }
        // 1. keep the current database (checked copy; WAL content included)
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + db); Statement s = c.createStatement()) {
            s.execute("VACUUM INTO '" + keep.toString().replace("'", "''") + "'");
        }
        if (!sameCounts(db, keep)) throw new IllegalStateException("the safety copy does not match the current database");
        // 2. the backup into a temporary file, new sync epoch, checked
        Path tmp = db.resolveSibling(db.getFileName() + ".restore-tmp");
        Files.deleteIfExists(tmp);
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + backup + "?open_mode=1"); Statement s = c.createStatement()) {
            s.execute("VACUUM INTO '" + tmp.toString().replace("'", "''") + "'");
        }
        int newEpoch = 0;
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + tmp + "?foreign_keys=on"); Statement s = c.createStatement()) {
            if (count(s, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'sync_installation'") > 0
                    && count(s, "SELECT COUNT(*) FROM sync_installation") > 0) {
                newEpoch = (int) Math.max(count(s, "SELECT epoch FROM sync_installation WHERE id = 1"), currentEpoch) + 1;
                s.executeUpdate("UPDATE sync_installation SET epoch = " + newEpoch + ", enabled = 0 WHERE id = 1");
                s.executeUpdate("UPDATE sync_state SET last_error_code = 'RESTORED_NEW_EPOCH', "
                        + "last_error = 'Restored from a backup: new synchronization epoch; synchronization is off until re-enabled' WHERE id = 1");
            }
            if (!"ok".equalsIgnoreCase(text(s, "PRAGMA integrity_check"))) throw new IllegalStateException("the restored copy failed its check");
        }
        // 3. replace in one move; the old database's -wal / -shm belong to it (its content is in the safety copy)
        Files.deleteIfExists(db.resolveSibling(db.getFileName() + "-wal"));
        Files.deleteIfExists(db.resolveSibling(db.getFileName() + "-shm"));
        Files.move(tmp, db, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
        checkDatabase(db, "the restored database");
        out.println("Restored. The previous database is kept as " + keep.getFileName() + "."
                + (newEpoch > 0 ? " Synchronization: new epoch " + newEpoch + ", switched OFF until a System Admin re-enables it "
                + "after the central administrator has decided how to link the epochs." : ""));
        return 0;
    }

    /** The server (or anyone) holding the database blocks an exclusive lock: then nothing is done. */
    static void requireNotInUse(Path db) throws SQLException {
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + db + "?busy_timeout=0"); Statement s = c.createStatement()) {
            try {
                // auto-commit connection: an explicit exclusive transaction fails at once if anyone holds a lock
                s.execute("BEGIN EXCLUSIVE");
                s.execute("COMMIT");
            } catch (SQLException e) {
                throw new IllegalStateException("the database is in use: stop the store server first");
            }
        }
    }

    static int checkDatabase(Path file, String what) throws SQLException {
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + file + "?open_mode=1"); Statement s = c.createStatement()) {
            if (!"ok".equalsIgnoreCase(text(s, "PRAGMA integrity_check"))) throw new IllegalStateException(what + " failed its integrity check");
            if (count(s, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'flyway_schema_history'") == 0) {
                throw new IllegalStateException(what + " is not a ClixSell database (no schema history)");
            }
            return (int) count(s, "SELECT coalesce(max(CAST(version AS INTEGER)), 0) FROM flyway_schema_history WHERE success = 1");
        } catch (SQLException e) {
            throw new IllegalStateException(what + " cannot be read as a database: " + e.getMessage());
        }
    }

    static int epoch(Path db) throws SQLException {
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + db + "?open_mode=1"); Statement s = c.createStatement()) {
            if (count(s, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'sync_installation'") == 0) return 0;
            return (int) count(s, "SELECT coalesce(max(epoch), 0) FROM sync_installation");
        }
    }

    static boolean sameCounts(Path a, Path b) throws SQLException {
        return counts(a).equals(counts(b));
    }

    static Map<String, Long> counts(Path db) throws SQLException {
        Map<String, Long> m = new LinkedHashMap<>();
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + db + "?open_mode=1"); Statement s = c.createStatement()) {
            java.util.List<String> tables = new java.util.ArrayList<>();
            try (ResultSet r = s.executeQuery("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")) {
                while (r.next()) tables.add(r.getString(1));
            }
            for (String t : tables) m.put(t, count(s, "SELECT COUNT(*) FROM \"" + t + "\""));
        }
        return m;
    }

    private static long count(Statement s, String q) throws SQLException {
        try (ResultSet r = s.executeQuery(q)) {
            r.next();
            return r.getLong(1);
        }
    }

    private static String text(Statement s, String q) throws SQLException {
        try (ResultSet r = s.executeQuery(q)) {
            r.next();
            return r.getString(1);
        }
    }
}
