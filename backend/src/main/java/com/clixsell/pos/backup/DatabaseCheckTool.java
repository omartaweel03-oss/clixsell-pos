package com.clixsell.pos.backup;

import java.io.PrintStream;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.List;

/**
 * Offline check of a store database FILE (normally a backup copy), used by the automatic updater and by setup before
 * they rely on a backup (review M-04: a matching SHA-256 only proves the copy equals the original, not that the
 * original is a sound database):
 * <pre>java -jar clixsell-backend.jar db-check --database &lt;file&gt;</pre>
 * Opens the file READ-ONLY (no server, no Spring, nothing written), runs SQLite's full {@code PRAGMA integrity_check}
 * and reads the ClixSell schema version. Last output line "OK ..." and exit 0 = sound; "FAILED ..." and exit 1 =
 * do not use it; exit 2 = usage.
 */
public final class DatabaseCheckTool {

    private DatabaseCheckTool() {
    }

    public static int run(String[] args, PrintStream out, PrintStream err) {
        if (args.length != 2 || !args[0].equals("--database")) {
            err.println("usage: db-check --database <file>");
            return 2;
        }
        Path file = Path.of(args[1]).toAbsolutePath().normalize();
        try {
            if (!Files.isRegularFile(file, LinkOption.NOFOLLOW_LINKS)) throw new IllegalStateException("file not found: " + file);
            for (String s : new String[]{"-journal", "-wal"}) {
                Path f = file.resolveSibling(file.getFileName() + s);
                if (Files.isRegularFile(f) && Files.size(f) > 0) {
                    throw new IllegalStateException(f.getFileName() + " is not empty: the file was not closed cleanly");
                }
            }
            List<String> problems = new ArrayList<>();
            int schema;
            long tables;
            try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + file + "?open_mode=1"); Statement s = c.createStatement()) {
                try (ResultSet r = s.executeQuery("PRAGMA integrity_check")) {
                    while (r.next()) problems.add(r.getString(1));
                }
                if (!(problems.size() == 1 && "ok".equalsIgnoreCase(problems.get(0)))) {
                    throw new IllegalStateException("integrity_check: " + String.join("; ", problems.subList(0, Math.min(5, problems.size()))));
                }
                try (ResultSet r = s.executeQuery("SELECT COUNT(*) FROM sqlite_master WHERE name = 'flyway_schema_history'")) {
                    r.next();
                    if (r.getLong(1) == 0) throw new IllegalStateException("not a ClixSell database (no schema history)");
                }
                try (ResultSet r = s.executeQuery("SELECT coalesce(max(CAST(version AS INTEGER)), 0) FROM flyway_schema_history WHERE success = 1")) {
                    r.next();
                    schema = r.getInt(1);
                }
                try (ResultSet r = s.executeQuery("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table'")) {
                    r.next();
                    tables = r.getLong(1);
                }
            }
            out.println("OK integrity ok, schema V" + schema + ", " + tables + " tables");
            return 0;
        } catch (Exception e) {
            out.println("FAILED " + e.getMessage());
            return 1;
        }
    }
}
