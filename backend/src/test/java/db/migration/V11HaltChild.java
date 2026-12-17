package db.migration;

import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.Statement;

/**
 * TEST-ONLY child process (src/test, never in the production jar): runs the V11 migration on the DISPOSABLE database
 * given as the first argument and ends the JVM ABRUPTLY with {@code Runtime.halt} right after the given step, inside
 * the open migration transaction. No exception, no finally block, no rollback call and no shutdown hook runs. It is NOT
 * a power-loss test: the operating system keeps running and keeps what was already written.
 * Mode {@code spill}: a 10-page cache forces SQLite to write changed pages into the database file before the commit,
 * so a HOT rollback journal is left behind (the next opening must roll it back).
 */
public final class V11HaltChild {
    public static final int HALT_CODE = 86;

    private V11HaltChild() {
    }

    public static void main(String[] args) throws Exception {
        Path db = Path.of(args[0]);
        int haltAt = Integer.parseInt(args[1]);
        boolean spill = args.length > 2 && "spill".equals(args[2]);
        if (!db.toAbsolutePath().toString().contains("junit")) throw new IllegalStateException("refusing a database outside a JUnit temporary folder");
        try (Connection c = DriverManager.getConnection("jdbc:sqlite:" + db + "?foreign_keys=on")) {
            if (spill) {
                try (Statement st = c.createStatement()) {
                    st.execute("PRAGMA cache_size = 10");
                }
            }
            V11__product_requests.apply(c, db, step -> {
                if (step == haltAt) {
                    System.out.println("HALTING inside the V11 transaction after step " + step + (spill ? " (pages spilled)" : ""));
                    System.out.flush();
                    Runtime.getRuntime().halt(HALT_CODE);
                }
            }, null);
        }
        System.out.println("migration finished without halting");
        System.exit(0);
    }
}
