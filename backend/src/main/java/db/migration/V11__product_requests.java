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
 * V11 (owner approval for an isolated feature branch and disposable databases): PRODUCT REQUESTS. A cashier asks the
 * store manager to add a product that is not in the store; the manager approves (a product is created through the
 * normal product service) or rejects; the requester may cancel while it is pending.
 *
 * <p>Strictly additive: two NEW tables, their indexes and triggers. No existing table, column, index or trigger is
 * changed; V1-V10 are not edited. Same method as V7-V10: pre-flight (sound version-10 database, nothing of V11 yet),
 * a verified VACUUM INTO backup when the database holds data, one transaction, verifyAfter (every existing table and
 * column byte-identical), recovery of a rolled-back attempt ({@link #failedAttemptLeftNoChanges}).
 *
 * <p>Integrity rules held by the DATABASE itself (also against direct SQL):
 * <ul>
 *   <li>one transition only: PENDING to APPROVED, REJECTED or CANCELED; a final request never changes again, except
 *       that its photo may be removed (privacy expiry: image, image_mime to NULL and image_purged_at set, nothing else);</li>
 *   <li>coherent decision data: APPROVED has decider, time and a product of the SAME store; REJECTED has decider, time
 *       and a non-blank reason; CANCELED is done by the requester; PENDING has none of them;</li>
 *   <li>requester and decider belong to the request's store (composite keys to users (user_id, store_id)); the decider
 *       of an approval or rejection is a STORE_ADMIN; event actor and request share the store;</li>
 *   <li>idempotency key UNIQUE (store, requester, client_request_id) with a fingerprint of the normalized content;</li>
 *   <li>at most one PENDING request per store and barcode; one product per approved request;</li>
 *   <li>the request's content is immutable; the version rises by exactly one per change of a pending request;</li>
 *   <li>requests and events are never deleted; events are never changed.</li>
 * </ul>
 * created_product_id deliberately has NO foreign key: products are deleted by managers with a hard DELETE today, and a
 * key would block that existing workflow. The product's existence and store are checked when the request is approved;
 * afterwards the id is a historical reference (documented in the V11 report).
 * Requests are never synchronized to the central server (photos stay in the store); the product created on approval is
 * synchronized by the existing PRODUCT_UPSERT outbox trigger.
 */
public class V11__product_requests extends BaseJavaMigration {

    private static final Logger log = LoggerFactory.getLogger(V11__product_requests.class);
    public static final String BACKUP_PREFIX = "clixsell-backup-before-v11-";
    public static final int IMAGE_MAX_BYTES = 1_572_864; // 1.5 MiB
    static final List<String> NEW_TABLES = List.of("product_requests", "product_request_events");

    private static String role(String userExpr) {
        return "(SELECT role FROM users WHERE user_id = " + userExpr + ")";
    }

    private static String len(String col, int min, int max) {
        return col + " IS NULL OR (typeof(" + col + ") = 'text' AND length(" + col + ") BETWEEN " + min + " AND " + max
                + " AND " + col + " = trim(" + col + "))";
    }

    static final List<String> STEPS = List.of(
            "CREATE TABLE product_requests ("
                    + " request_id INTEGER PRIMARY KEY AUTOINCREMENT,"
                    + " store_id INTEGER NOT NULL REFERENCES stores (store_id),"
                    + " requested_by INTEGER NOT NULL,"
                    + " client_request_id TEXT NOT NULL CHECK (length(client_request_id) BETWEEN 8 AND 64"
                    + "   AND client_request_id NOT GLOB '*[^A-Za-z0-9_-]*'),"
                    + " fingerprint TEXT NOT NULL CHECK (length(fingerprint) = 64 AND fingerprint NOT GLOB '*[^0-9a-f]*'),"
                    + " source TEXT NOT NULL CHECK (source IN ('PHOTO_AI', 'BARCODE_SCAN', 'MANUAL')),"
                    + " suggested_name TEXT NOT NULL CHECK (" + len("suggested_name", 1, 120) + "),"
                    + " suggested_name_en TEXT CHECK (" + len("suggested_name_en", 1, 120) + "),"
                    + " suggested_brand TEXT CHECK (" + len("suggested_brand", 1, 60) + "),"
                    + " suggested_category TEXT CHECK (" + len("suggested_category", 1, 60) + "),"
                    + " suggested_size TEXT CHECK (" + len("suggested_size", 1, 30) + "),"
                    + " suggested_flavor TEXT CHECK (" + len("suggested_flavor", 1, 60) + "),"
                    + " barcode TEXT CHECK (barcode IS NULL OR (length(barcode) BETWEEN 8 AND 14 AND barcode NOT GLOB '*[^0-9]*')),"
                    + " note TEXT CHECK (" + len("note", 1, 300) + "),"
                    + " image BLOB CHECK (image IS NULL OR (typeof(image) = 'blob' AND length(image) BETWEEN 1 AND " + IMAGE_MAX_BYTES + ")),"
                    + " image_mime TEXT CHECK (image_mime IS NULL OR image_mime = 'image/jpeg'),"
                    + " image_purged_at TEXT CHECK (image_purged_at IS NULL OR length(image_purged_at) >= 16),"
                    + " status TEXT NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'APPROVED', 'REJECTED', 'CANCELED')),"
                    + " version INTEGER NOT NULL DEFAULT 0 CHECK (typeof(version) = 'integer' AND version >= 0),"
                    + " business_date TEXT NOT NULL CHECK (length(business_date) = 10 AND business_date GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'),"
                    + " created_at TEXT NOT NULL CHECK (length(created_at) >= 16),"
                    + " updated_at TEXT NOT NULL CHECK (length(updated_at) >= 16),"
                    + " decided_by INTEGER,"
                    + " decided_at TEXT CHECK (decided_at IS NULL OR length(decided_at) >= 16),"
                    + " decision_note TEXT CHECK (" + len("decision_note", 1, 300) + "),"
                    + " created_product_id INTEGER CHECK (created_product_id IS NULL OR created_product_id > 0),"
                    + " CHECK ((image IS NULL) = (image_mime IS NULL)),"
                    + " CHECK (image_purged_at IS NULL OR (image IS NULL AND status <> 'PENDING')),"
                    + " CHECK ((status = 'PENDING' AND decided_by IS NULL AND decided_at IS NULL AND decision_note IS NULL AND created_product_id IS NULL)"
                    + "     OR (status = 'APPROVED' AND decided_by IS NOT NULL AND decided_at IS NOT NULL AND created_product_id IS NOT NULL)"
                    + "     OR (status = 'REJECTED' AND decided_by IS NOT NULL AND decided_at IS NOT NULL AND decision_note IS NOT NULL"
                    + "         AND created_product_id IS NULL)"
                    + "     OR (status = 'CANCELED' AND decided_by = requested_by AND decided_at IS NOT NULL AND created_product_id IS NULL)),"
                    + " UNIQUE (store_id, requested_by, client_request_id),"
                    + " FOREIGN KEY (requested_by, store_id) REFERENCES users (user_id, store_id),"
                    + " FOREIGN KEY (decided_by, store_id) REFERENCES users (user_id, store_id))",
            "CREATE UNIQUE INDEX ux_product_requests_id_store ON product_requests (request_id, store_id)",
            "CREATE INDEX idx_product_requests_store_status ON product_requests (store_id, status, created_at, request_id)",
            "CREATE INDEX idx_product_requests_requester ON product_requests (store_id, requested_by, created_at, request_id)",
            "CREATE INDEX idx_product_requests_daily ON product_requests (store_id, requested_by, business_date)",
            "CREATE UNIQUE INDEX ux_product_requests_product ON product_requests (created_product_id) WHERE created_product_id IS NOT NULL",
            "CREATE UNIQUE INDEX ux_product_requests_pending_barcode ON product_requests (store_id, barcode)"
                    + " WHERE status = 'PENDING' AND barcode IS NOT NULL",
            "CREATE TRIGGER trg_product_requests_insert BEFORE INSERT ON product_requests BEGIN"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_NEW_NOT_PENDING') WHERE NEW.status <> 'PENDING' OR NEW.version <> 0"
                    + "   OR NEW.image_purged_at IS NOT NULL;"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_REQUESTER_ROLE') WHERE " + role("NEW.requested_by") + " NOT IN ('CASHIER', 'STORE_ADMIN');"
                    + " END",
            "CREATE TRIGGER trg_product_requests_update BEFORE UPDATE ON product_requests BEGIN"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_CONTENT_IMMUTABLE') WHERE NEW.request_id IS NOT OLD.request_id"
                    + "   OR NEW.store_id IS NOT OLD.store_id OR NEW.requested_by IS NOT OLD.requested_by"
                    + "   OR NEW.client_request_id IS NOT OLD.client_request_id OR NEW.fingerprint IS NOT OLD.fingerprint"
                    + "   OR NEW.source IS NOT OLD.source OR NEW.suggested_name IS NOT OLD.suggested_name"
                    + "   OR NEW.suggested_name_en IS NOT OLD.suggested_name_en OR NEW.suggested_brand IS NOT OLD.suggested_brand"
                    + "   OR NEW.suggested_category IS NOT OLD.suggested_category OR NEW.suggested_size IS NOT OLD.suggested_size"
                    + "   OR NEW.suggested_flavor IS NOT OLD.suggested_flavor OR NEW.barcode IS NOT OLD.barcode OR NEW.note IS NOT OLD.note"
                    + "   OR NEW.business_date IS NOT OLD.business_date OR NEW.created_at IS NOT OLD.created_at;"
                    // a final request: only the photo may be removed, nothing else
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_FINAL') WHERE OLD.status <> 'PENDING' AND ("
                    + "   NEW.status IS NOT OLD.status OR NEW.version IS NOT OLD.version OR NEW.decided_by IS NOT OLD.decided_by"
                    + "   OR NEW.decided_at IS NOT OLD.decided_at OR NEW.decision_note IS NOT OLD.decision_note"
                    + "   OR NEW.created_product_id IS NOT OLD.created_product_id"
                    + "   OR NOT (NEW.image IS NULL AND NEW.image_mime IS NULL AND NEW.image_purged_at IS NOT NULL)"
                    + "   OR (OLD.image_purged_at IS NOT NULL AND NEW.image_purged_at IS NOT OLD.image_purged_at));"
                    // a pending request: optimistic version, photo unchanged
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_VERSION') WHERE OLD.status = 'PENDING' AND NEW.version IS NOT OLD.version + 1;"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_CONTENT_IMMUTABLE') WHERE OLD.status = 'PENDING'"
                    + "   AND (NEW.image IS NOT OLD.image OR NEW.image_mime IS NOT OLD.image_mime);"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_DECIDER_ROLE') WHERE OLD.status = 'PENDING' AND NEW.status IN ('APPROVED', 'REJECTED')"
                    + "   AND " + role("NEW.decided_by") + " IS NOT 'STORE_ADMIN';"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_PRODUCT_STORE') WHERE OLD.status = 'PENDING' AND NEW.status = 'APPROVED'"
                    + "   AND (SELECT store_id FROM products WHERE product_id = NEW.created_product_id) IS NOT NEW.store_id;"
                    + " END",
            "CREATE TRIGGER trg_product_requests_no_delete BEFORE DELETE ON product_requests BEGIN"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_NO_DELETE'); END",
            "CREATE TABLE product_request_events ("
                    + " event_id INTEGER PRIMARY KEY AUTOINCREMENT,"
                    + " request_id INTEGER NOT NULL,"
                    + " store_id INTEGER NOT NULL,"
                    + " actor_id INTEGER NOT NULL,"
                    + " action TEXT NOT NULL CHECK (action IN ('SUBMITTED', 'APPROVED', 'REJECTED', 'CANCELED', 'IMAGE_PURGED')),"
                    + " details TEXT CHECK (details IS NULL OR (json_valid(details) AND length(details) <= 1000)),"
                    + " created_at TEXT NOT NULL CHECK (length(created_at) >= 16),"
                    + " FOREIGN KEY (request_id, store_id) REFERENCES product_requests (request_id, store_id),"
                    + " FOREIGN KEY (actor_id, store_id) REFERENCES users (user_id, store_id))",
            "CREATE INDEX idx_product_request_events_request ON product_request_events (request_id, event_id)",
            "CREATE UNIQUE INDEX ux_product_request_events_once ON product_request_events (request_id, action)",
            "CREATE TRIGGER trg_product_request_events_insert BEFORE INSERT ON product_request_events BEGIN"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_EVENT_ACTOR') WHERE"
                    + "   (NEW.action IN ('SUBMITTED', 'CANCELED') AND NEW.actor_id IS NOT (SELECT requested_by FROM product_requests WHERE request_id = NEW.request_id))"
                    + "   OR (NEW.action IN ('APPROVED', 'REJECTED') AND NEW.actor_id IS NOT (SELECT decided_by FROM product_requests WHERE request_id = NEW.request_id))"
                    + "   OR (NEW.action = 'IMAGE_PURGED' AND " + role("NEW.actor_id") + " IS NOT 'STORE_ADMIN');"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_EVENT_STATUS') WHERE"
                    + "   (NEW.action IN ('APPROVED', 'REJECTED', 'CANCELED') AND NEW.action IS NOT (SELECT status FROM product_requests WHERE request_id = NEW.request_id))"
                    + "   OR (NEW.action = 'IMAGE_PURGED' AND (SELECT image_purged_at FROM product_requests WHERE request_id = NEW.request_id) IS NULL);"
                    + " END",
            "CREATE TRIGGER trg_product_request_events_no_update BEFORE UPDATE ON product_request_events BEGIN"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_EVENT_IMMUTABLE'); END",
            "CREATE TRIGGER trg_product_request_events_no_delete BEFORE DELETE ON product_request_events BEGIN"
                    + " SELECT RAISE(ABORT, 'PRODUCT_REQUEST_EVENT_IMMUTABLE'); END");

    /** Number of schema steps (tests interrupt the migration after each one). */
    public static int stepCount() {
        return STEPS.size();
    }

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
        log.info("V11 product requests added in {} ms; existing rows kept unchanged", o.millis());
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

    /** Number of V11 objects (tables, indexes, triggers) present. */
    static long v11Objects(Connection c) throws SQLException {
        return count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('product_requests', 'product_request_events')"
                + " OR name LIKE 'ux_product_request%' OR name LIKE 'idx_product_request%' OR name LIKE 'trg_product_request%'");
    }

    /** Stops before ANY change (no backup, no schema) unless this is a sound version-10 database without V11. */
    static void preflight(Connection c) throws SQLException {
        if (!"ok".equalsIgnoreCase(one(c, "PRAGMA integrity_check"))) throw new IllegalStateException("Integrity check failed; nothing was changed");
        if (count(c, "SELECT COUNT(*) FROM pragma_foreign_key_check") > 0) {
            throw new IllegalStateException("Broken references in the database; nothing was changed");
        }
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'flyway_schema_history'") > 0) {
            String v = one(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1");
            if (!"10".equals(v)) throw new IllegalStateException("Database schema is at version " + v + ", not 10; nothing was changed");
        }
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'payment_fx'") == 0) {
            throw new IllegalStateException("V10 (payment_fx) is missing; V11 runs only after V10; nothing was changed");
        }
        if (v11Objects(c) > 0) throw new IllegalStateException("Product request objects already exist; nothing was changed");
    }

    static void verifyAfter(Connection c, Map<String, Long> rows, Map<String, String> hashes,
                            Map<String, List<String>> columns, TreeSet<String> objectsBefore) throws Exception {
        if (!counts(c, rows.keySet()).equals(rows)) throw new IllegalStateException("Row counts changed; rolled back");
        if (!hashes(c, columns).equals(hashes)) throw new IllegalStateException("Existing data changed; rolled back");
        for (String t : rows.keySet()) {
            if (!columns(c, t).equals(columns.get(t))) throw new IllegalStateException("Columns of " + t + " changed; rolled back");
        }
        TreeSet<String> now = objects(c);
        for (String o : objectsBefore) if (!now.contains(o)) throw new IllegalStateException("Lost " + o + "; rolled back");
        for (String t : NEW_TABLES) {
            if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = '" + t + "'") != 1) {
                throw new IllegalStateException("Table " + t + " missing; rolled back");
            }
            if (count(c, "SELECT COUNT(*) FROM " + t) != 0) throw new IllegalStateException("Table " + t + " not empty; rolled back");
        }
        if (v11Objects(c) != 16) throw new IllegalStateException("Expected 16 V11 objects, found " + v11Objects(c) + "; rolled back");
        if (count(c, "SELECT COUNT(*) FROM pragma_foreign_key_check") > 0) throw new IllegalStateException("Broken references; rolled back");
        if (!"ok".equalsIgnoreCase(one(c, "PRAGMA quick_check"))) throw new IllegalStateException("quick_check failed; rolled back");
    }

    /** True when the history holds a FAILED version 11 attempt and V11 left nothing behind. */
    public static boolean failedAttemptLeftNoChanges(Connection c, String historyTable) throws SQLException {
        String h = '"' + historyTable.replace("\"", "\"\"") + '"';
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = '" + historyTable.replace("'", "''") + "'") == 0) return false;
        if (count(c, "SELECT COUNT(*) FROM " + h + " WHERE version = '11' AND success = 0") == 0) return false;
        if (count(c, "SELECT COUNT(*) FROM " + h + " WHERE success = 1 AND CAST(version AS INTEGER) >= 11") > 0) return false;
        return v11Objects(c) == 0;
    }
}
