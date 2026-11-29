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
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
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
 * V10 (management approval, option B): multi-currency cash payments — ILS stays the only accounting currency;
 * USD, EUR and JOD may be received as physical cash, change is paid in ILS, every drawer tracks each currency.
 * Design: ClixSell_Multi_Currency_Database_Proposal_v2 (approved), with two documented deviations:
 * <ul>
 *   <li>The proposal's deferred key sales.fx_sale_id cannot be added by ALTER TABLE as a composite key and would need
 *       the sale id before the sale exists; instead an AFTER trigger writes a row in sale_fx_marker whose DEFERRED key
 *       to payment_fx is checked at COMMIT — a foreign-cash sale still cannot commit without its FX record.</li>
 *   <li>store_fx_settings.ils_change_unit_minor (default 10 agorot) and the CHANGE_NOT_PAYABLE rule: change that cannot
 *       be paid with physical ILS (management decision 7) is refused, never rounded.</li>
 * </ul>
 * Method of V7/V8/V9: pre-flight, verified VACUUM INTO backup, one transaction, verifyAfter (every existing table and
 * column byte-identical; every existing shift's ILS expectation unchanged), recovery of a rolled-back attempt.
 * Triggers of V7/V8 that compute or publish drawer cash are REPLACED here (their files are not edited).
 */
public class V10__multi_currency extends BaseJavaMigration {

    private static final Logger log = LoggerFactory.getLogger(V10__multi_currency.class);
    public static final String BACKUP_PREFIX = "clixsell-backup-before-v10-";
    static final List<String> NEW_TABLES = List.of("currencies", "store_fx_settings", "store_fx_policy", "fx_published_rates",
            "store_applied_rates", "payment_fx", "sale_fx_marker", "fx_audit", "shift_currency_cash");
    static final String NOW = "strftime('%Y-%m-%dT%H:%M:%S', 'now')";
    static final String FOREIGN = "'USD', 'EUR', 'JOD'";

    private static String role(String userExpr) {
        return "(SELECT role FROM users WHERE user_id = " + userExpr + ")";
    }

    private static String noChange(String table, String code) {
        return "CREATE TRIGGER trg_" + table + "_no_update BEFORE UPDATE ON " + table + " BEGIN SELECT RAISE(ABORT, '" + code + "'); END";
    }

    private static String noDelete(String table, String code) {
        return "CREATE TRIGGER trg_" + table + "_no_delete BEFORE DELETE ON " + table + " BEGIN SELECT RAISE(ABORT, '" + code + "'); END";
    }

    /** The ILS cash a shift's drawer should hold now (the view's ILS row). */
    static String ilsExpected(String shiftExpr) {
        return "(SELECT expected_minor FROM v_shift_cash_expected WHERE shift_id = " + shiftExpr + " AND currency = 'ILS')";
    }

    static String expected(String shiftExpr, String currencyExpr) {
        return "(SELECT expected_minor FROM v_shift_cash_expected WHERE shift_id = " + shiftExpr + " AND currency = " + currencyExpr + ")";
    }

    // ── schema ─────────────────────────────────────────────────────────────────────────────────
    static final List<String> STEPS = List.of(
            // currencies (fixed)
            """
            CREATE TABLE currencies (
                code        TEXT    PRIMARY KEY NOT NULL CHECK (code IN ('ILS', 'USD', 'EUR', 'JOD')),
                minor_units INTEGER NOT NULL CHECK (typeof(minor_units) = 'integer' AND minor_units IN (2, 3)),
                name_en     TEXT    NOT NULL,
                name_ar     TEXT    NOT NULL
            )""",
            "INSERT INTO currencies (code, minor_units, name_en, name_ar) VALUES ('ILS', 2, 'Israeli shekel', 'شيكل'), "
                    + "('USD', 2, 'US dollar', 'دولار أمريكي'), ('EUR', 2, 'Euro', 'يورو'), ('JOD', 3, 'Jordanian dinar', 'دينار أردني')",
            noChange("currencies", "CURRENCIES_FIXED"),
            noDelete("currencies", "CURRENCIES_FIXED"),

            // audit (append-only), written by the triggers below in the same transaction
            """
            CREATE TABLE fx_audit (
                audit_id        INTEGER PRIMARY KEY AUTOINCREMENT,
                store_id        INTEGER REFERENCES stores (store_id),
                actor_type      TEXT    NOT NULL,
                actor_user_id   INTEGER REFERENCES users (user_id),
                actor_component TEXT,
                action          TEXT    NOT NULL,
                currency        TEXT    REFERENCES currencies (code),
                ref_id          INTEGER,
                before_json     TEXT,
                after_json      TEXT,
                created_at      TEXT    NOT NULL,
                CHECK (coalesce(actor_type IN ('USER', 'SYSTEM')
                    AND action IN ('SETTINGS_CHANGED', 'POLICY_CHANGED', 'PUBLISHED_RECORDED', 'PUBLISHED_REVISED',
                                   'APPLIED_GENERATED', 'APPLIED_MANUAL', 'APPLIED_WITHDRAWN', 'SHIFT_CURRENCY_INITIALIZED')
                    AND (before_json IS NULL OR json_valid(before_json)) AND (after_json IS NULL OR json_valid(after_json))
                    AND ((actor_type = 'USER' AND actor_user_id IS NOT NULL AND actor_component IS NULL)
                      OR (actor_type = 'SYSTEM' AND actor_user_id IS NULL AND actor_component IS NOT NULL)), 0))
            )""",
            noChange("fx_audit", "FX_AUDIT_APPEND_ONLY"),
            noDelete("fx_audit", "FX_AUDIT_APPEND_ONLY"),

            // store settings (one row per store that uses foreign cash)
            """
            CREATE TABLE store_fx_settings (
                store_id              INTEGER PRIMARY KEY NOT NULL REFERENCES stores (store_id),
                business_timezone     TEXT    NOT NULL DEFAULT 'Asia/Hebron',
                ils_change_unit_minor INTEGER NOT NULL DEFAULT 10,
                updated_by            INTEGER NOT NULL,
                updated_at            TEXT    NOT NULL,
                version               INTEGER NOT NULL DEFAULT 0,
                FOREIGN KEY (updated_by, store_id) REFERENCES users (user_id, store_id),
                CHECK (coalesce(length(business_timezone) BETWEEN 3 AND 64
                    AND typeof(ils_change_unit_minor) = 'integer' AND ils_change_unit_minor IN (1, 5, 10, 50, 100)
                    AND typeof(version) = 'integer' AND version >= 0, 0))
            )""",
            "CREATE TRIGGER trg_fx_settings_admin BEFORE INSERT ON store_fx_settings WHEN " + role("NEW.updated_by")
                    + " IS NOT 'STORE_ADMIN' BEGIN SELECT RAISE(ABORT, 'FX_ADMIN_ONLY'); END",
            "CREATE TRIGGER trg_fx_settings_admin_u BEFORE UPDATE ON store_fx_settings WHEN " + role("NEW.updated_by")
                    + " IS NOT 'STORE_ADMIN' OR NEW.store_id IS NOT OLD.store_id OR NEW.version IS NOT OLD.version + 1 "
                    + "BEGIN SELECT RAISE(ABORT, 'FX_ADMIN_ONLY'); END",
            noDelete("store_fx_settings", "FX_SETTINGS_NO_DELETE"),
            "CREATE TRIGGER trg_fx_settings_audit_i AFTER INSERT ON store_fx_settings BEGIN INSERT INTO fx_audit (store_id, actor_type, "
                    + "actor_user_id, action, after_json, created_at) VALUES (NEW.store_id, 'USER', NEW.updated_by, 'SETTINGS_CHANGED', "
                    + "json_object('business_timezone', NEW.business_timezone, 'ils_change_unit_minor', NEW.ils_change_unit_minor), " + NOW + "); END",
            "CREATE TRIGGER trg_fx_settings_audit_u AFTER UPDATE ON store_fx_settings BEGIN INSERT INTO fx_audit (store_id, actor_type, "
                    + "actor_user_id, action, before_json, after_json, created_at) VALUES (NEW.store_id, 'USER', NEW.updated_by, 'SETTINGS_CHANGED', "
                    + "json_object('business_timezone', OLD.business_timezone, 'ils_change_unit_minor', OLD.ils_change_unit_minor), "
                    + "json_object('business_timezone', NEW.business_timezone, 'ils_change_unit_minor', NEW.ils_change_unit_minor), " + NOW + "); END",

            // store policy per currency
            """
            CREATE TABLE store_fx_policy (
                store_id                 INTEGER NOT NULL,
                currency                 TEXT    NOT NULL REFERENCES currencies (code),
                accept_cash              INTEGER NOT NULL DEFAULT 0,
                mode                     TEXT    NOT NULL DEFAULT 'PUBLISHED_MINUS_MARGIN',
                margin_bps               INTEGER NOT NULL DEFAULT 0,
                max_rate_age_days        INTEGER NOT NULL DEFAULT 4,
                allow_cached_offline     INTEGER NOT NULL DEFAULT 1,
                max_manual_deviation_bps INTEGER NOT NULL DEFAULT 500,
                updated_by               INTEGER NOT NULL,
                updated_at               TEXT    NOT NULL,
                version                  INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (store_id, currency),
                FOREIGN KEY (store_id) REFERENCES store_fx_settings (store_id),
                FOREIGN KEY (updated_by, store_id) REFERENCES users (user_id, store_id),
                CHECK (coalesce(currency IN (%s)
                    AND accept_cash IN (0, 1) AND allow_cached_offline IN (0, 1)
                    AND mode IN ('PUBLISHED_MINUS_MARGIN', 'MANUAL_DAILY')
                    AND typeof(margin_bps) = 'integer' AND margin_bps BETWEEN 0 AND 2000
                    AND typeof(max_rate_age_days) = 'integer' AND max_rate_age_days BETWEEN 0 AND 7
                    AND typeof(max_manual_deviation_bps) = 'integer' AND max_manual_deviation_bps BETWEEN 0 AND 5000
                    AND typeof(version) = 'integer' AND version >= 0, 0))
            )""".formatted(FOREIGN),
            "CREATE TRIGGER trg_fx_policy_admin BEFORE INSERT ON store_fx_policy WHEN " + role("NEW.updated_by")
                    + " IS NOT 'STORE_ADMIN' BEGIN SELECT RAISE(ABORT, 'FX_ADMIN_ONLY'); END",
            "CREATE TRIGGER trg_fx_policy_admin_u BEFORE UPDATE ON store_fx_policy WHEN " + role("NEW.updated_by")
                    + " IS NOT 'STORE_ADMIN' OR NEW.store_id IS NOT OLD.store_id OR NEW.currency IS NOT OLD.currency "
                    + "OR NEW.version IS NOT OLD.version + 1 BEGIN SELECT RAISE(ABORT, 'FX_ADMIN_ONLY'); END",
            noDelete("store_fx_policy", "FX_POLICY_NO_DELETE"),
            "CREATE TRIGGER trg_fx_policy_audit_i AFTER INSERT ON store_fx_policy BEGIN INSERT INTO fx_audit (store_id, actor_type, "
                    + "actor_user_id, action, currency, after_json, created_at) VALUES (NEW.store_id, 'USER', NEW.updated_by, 'POLICY_CHANGED', "
                    + "NEW.currency, " + policyJson("NEW") + ", " + NOW + "); END",
            "CREATE TRIGGER trg_fx_policy_audit_u AFTER UPDATE ON store_fx_policy BEGIN INSERT INTO fx_audit (store_id, actor_type, "
                    + "actor_user_id, action, currency, before_json, after_json, created_at) VALUES (NEW.store_id, 'USER', NEW.updated_by, "
                    + "'POLICY_CHANGED', NEW.currency, " + policyJson("OLD") + ", " + policyJson("NEW") + ", " + NOW + "); END",

            // published reference rates (installation level), append-only, corrections are new revisions
            """
            CREATE TABLE fx_published_rates (
                published_rate_id INTEGER PRIMARY KEY AUTOINCREMENT,
                provider          TEXT    NOT NULL,
                currency          TEXT    NOT NULL REFERENCES currencies (code),
                rate_date         TEXT    NOT NULL,
                revision          INTEGER NOT NULL DEFAULT 1,
                supersedes_id     INTEGER REFERENCES fx_published_rates (published_rate_id),
                quoted_units      INTEGER NOT NULL,
                source_value      TEXT    NOT NULL,
                ils_per_unit_ppm  INTEGER NOT NULL,
                fetched_at        TEXT    NOT NULL,
                response_sha256   TEXT    NOT NULL,
                UNIQUE (provider, currency, rate_date, revision),
                CHECK (coalesce(provider IN ('BOI', 'TEST') AND currency IN (%s)
                    AND rate_date GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
                    AND typeof(revision) = 'integer' AND revision >= 1
                    AND (revision = 1) = (supersedes_id IS NULL)
                    AND quoted_units IN (1, 10, 100) AND length(source_value) BETWEEN 1 AND 40
                    AND typeof(ils_per_unit_ppm) = 'integer' AND ils_per_unit_ppm BETWEEN 1 AND 10000000
                    AND length(response_sha256) = 64, 0))
            )""".formatted(FOREIGN),
            // a revision supersedes the latest revision of the same provider / currency / day
            "CREATE TRIGGER trg_fx_published_revision BEFORE INSERT ON fx_published_rates WHEN NEW.revision > 1 AND coalesce("
                    + "(SELECT revision FROM fx_published_rates WHERE published_rate_id = NEW.supersedes_id AND provider = NEW.provider "
                    + "AND currency = NEW.currency AND rate_date = NEW.rate_date) IS NOT NEW.revision - 1, 1) "
                    + "BEGIN SELECT RAISE(ABORT, 'FX_REVISION_INVALID'); END",
            noChange("fx_published_rates", "FX_PUBLISHED_IMMUTABLE"),
            noDelete("fx_published_rates", "FX_PUBLISHED_IMMUTABLE"),
            "CREATE TRIGGER trg_fx_published_audit AFTER INSERT ON fx_published_rates BEGIN INSERT INTO fx_audit (actor_type, "
                    + "actor_component, action, currency, ref_id, after_json, created_at) VALUES ('SYSTEM', 'fx-reference-rates', "
                    + "CASE WHEN NEW.revision = 1 THEN 'PUBLISHED_RECORDED' ELSE 'PUBLISHED_REVISED' END, NEW.currency, NEW.published_rate_id, "
                    + "json_object('provider', NEW.provider, 'rate_date', NEW.rate_date, 'revision', NEW.revision, 'source_value', "
                    + "NEW.source_value, 'quoted_units', NEW.quoted_units, 'ils_per_unit_ppm', NEW.ils_per_unit_ppm), " + NOW + "); END",

            // the store's applied cash-buying rate for one business day
            """
            CREATE TABLE store_applied_rates (
                applied_rate_id   INTEGER PRIMARY KEY AUTOINCREMENT,
                store_id          INTEGER NOT NULL,
                currency          TEXT    NOT NULL REFERENCES currencies (code),
                business_date     TEXT    NOT NULL,
                ils_per_unit_ppm  INTEGER NOT NULL,
                basis             TEXT    NOT NULL,
                published_rate_id INTEGER REFERENCES fx_published_rates (published_rate_id),
                policy_version    INTEGER,
                margin_bps        INTEGER,
                generated_by      TEXT,
                approved_by       INTEGER,
                reason            TEXT,
                created_at        TEXT    NOT NULL,
                status            TEXT    NOT NULL DEFAULT 'ACTIVE',
                withdrawn_at      TEXT,
                withdrawn_by_user INTEGER,
                withdrawn_reason  TEXT,
                UNIQUE (applied_rate_id, store_id),
                UNIQUE (applied_rate_id, store_id, currency),
                FOREIGN KEY (store_id, currency) REFERENCES store_fx_policy (store_id, currency),
                FOREIGN KEY (approved_by, store_id) REFERENCES users (user_id, store_id),
                FOREIGN KEY (withdrawn_by_user, store_id) REFERENCES users (user_id, store_id),
                CHECK (coalesce(currency IN (%s)
                    AND business_date GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
                    AND typeof(ils_per_unit_ppm) = 'integer' AND ils_per_unit_ppm BETWEEN 1 AND 10000000
                    AND status IN ('ACTIVE', 'WITHDRAWN')
                    AND ((basis = 'POLICY_AUTO' AND published_rate_id IS NOT NULL AND typeof(policy_version) = 'integer'
                            AND typeof(margin_bps) = 'integer' AND generated_by = 'SYSTEM:fx-daily-rate'
                            AND approved_by IS NULL AND reason IS NULL)
                      OR (basis = 'MANUAL' AND approved_by IS NOT NULL AND generated_by IS NULL
                            AND reason IS NOT NULL AND length(trim(reason)) BETWEEN 3 AND 300
                            AND published_rate_id IS NULL AND policy_version IS NULL AND margin_bps IS NULL))
                    AND ((status = 'ACTIVE') = (withdrawn_at IS NULL))
                    AND (status = 'ACTIVE' OR (withdrawn_reason IS NOT NULL AND length(trim(withdrawn_reason)) BETWEEN 3 AND 300))
                    AND (status = 'WITHDRAWN' OR (withdrawn_by_user IS NULL AND withdrawn_reason IS NULL)), 0))
            )""".formatted(FOREIGN),
            "CREATE UNIQUE INDEX ux_applied_rate_active ON store_applied_rates (store_id, currency, business_date) WHERE status = 'ACTIVE'",
            // POLICY_AUTO: exactly the published rate of the policy's provider minus the margin, within the age limit
            """
            CREATE TRIGGER trg_applied_auto BEFORE INSERT ON store_applied_rates WHEN NEW.basis = 'POLICY_AUTO' AND coalesce(
                (SELECT p.accept_cash = 1 AND p.mode = 'PUBLISHED_MINUS_MARGIN' AND p.version = NEW.policy_version
                        AND p.margin_bps = NEW.margin_bps
                        AND r.currency = NEW.currency
                        AND NEW.ils_per_unit_ppm = (r.ils_per_unit_ppm * (10000 - NEW.margin_bps)) / 10000
                        AND r.rate_date <= NEW.business_date
                        AND julianday(NEW.business_date) - julianday(r.rate_date) <= p.max_rate_age_days
                        AND NOT EXISTS (SELECT 1 FROM fx_published_rates x WHERE x.supersedes_id = r.published_rate_id)
                 FROM store_fx_policy p, fx_published_rates r
                 WHERE p.store_id = NEW.store_id AND p.currency = NEW.currency AND r.published_rate_id = NEW.published_rate_id), 0) = 0
            BEGIN SELECT RAISE(ABORT, 'FX_APPLIED_AUTO_INVALID'); END""",
            "CREATE TRIGGER trg_applied_manual BEFORE INSERT ON store_applied_rates WHEN NEW.basis = 'MANUAL' AND (" + role("NEW.approved_by")
                    + " IS NOT 'STORE_ADMIN' OR coalesce((SELECT accept_cash FROM store_fx_policy WHERE store_id = NEW.store_id "
                    + "AND currency = NEW.currency), 0) <> 1) BEGIN SELECT RAISE(ABORT, 'FX_APPLIED_MANUAL_INVALID'); END",
            "CREATE TRIGGER trg_applied_new_active BEFORE INSERT ON store_applied_rates WHEN NEW.status IS NOT 'ACTIVE' "
                    + "BEGIN SELECT RAISE(ABORT, 'FX_APPLIED_INVALID'); END",
            // the only change: ACTIVE -> WITHDRAWN once (by a Store Admin of the store, or by the system without a user)
            "CREATE TRIGGER trg_applied_update BEFORE UPDATE ON store_applied_rates WHEN OLD.status IS NOT 'ACTIVE' "
                    + "OR NEW.status IS NOT 'WITHDRAWN' OR NEW.applied_rate_id IS NOT OLD.applied_rate_id OR NEW.store_id IS NOT OLD.store_id "
                    + "OR NEW.currency IS NOT OLD.currency OR NEW.business_date IS NOT OLD.business_date "
                    + "OR NEW.ils_per_unit_ppm IS NOT OLD.ils_per_unit_ppm OR NEW.basis IS NOT OLD.basis "
                    + "OR NEW.published_rate_id IS NOT OLD.published_rate_id OR NEW.policy_version IS NOT OLD.policy_version "
                    + "OR NEW.margin_bps IS NOT OLD.margin_bps OR NEW.generated_by IS NOT OLD.generated_by "
                    + "OR NEW.approved_by IS NOT OLD.approved_by OR NEW.reason IS NOT OLD.reason OR NEW.created_at IS NOT OLD.created_at "
                    + "OR (NEW.withdrawn_by_user IS NOT NULL AND " + role("NEW.withdrawn_by_user") + " IS NOT 'STORE_ADMIN') "
                    + "BEGIN SELECT RAISE(ABORT, 'FX_APPLIED_FIXED'); END",
            noDelete("store_applied_rates", "FX_APPLIED_FIXED"),
            "CREATE TRIGGER trg_applied_audit_i AFTER INSERT ON store_applied_rates BEGIN INSERT INTO fx_audit (store_id, actor_type, "
                    + "actor_user_id, actor_component, action, currency, ref_id, after_json, created_at) VALUES (NEW.store_id, "
                    + "CASE WHEN NEW.basis = 'MANUAL' THEN 'USER' ELSE 'SYSTEM' END, NEW.approved_by, "
                    + "CASE WHEN NEW.basis = 'MANUAL' THEN NULL ELSE NEW.generated_by END, "
                    + "CASE WHEN NEW.basis = 'MANUAL' THEN 'APPLIED_MANUAL' ELSE 'APPLIED_GENERATED' END, NEW.currency, NEW.applied_rate_id, "
                    + "json_object('business_date', NEW.business_date, 'ils_per_unit_ppm', NEW.ils_per_unit_ppm, 'basis', NEW.basis, "
                    + "'published_rate_id', NEW.published_rate_id, 'policy_version', NEW.policy_version, 'margin_bps', NEW.margin_bps, "
                    + "'reason', NEW.reason), " + NOW + "); END",
            "CREATE TRIGGER trg_applied_audit_u AFTER UPDATE ON store_applied_rates BEGIN INSERT INTO fx_audit (store_id, actor_type, "
                    + "actor_user_id, actor_component, action, currency, ref_id, after_json, created_at) VALUES (NEW.store_id, "
                    + "CASE WHEN NEW.withdrawn_by_user IS NULL THEN 'SYSTEM' ELSE 'USER' END, NEW.withdrawn_by_user, "
                    + "CASE WHEN NEW.withdrawn_by_user IS NULL THEN 'fx-daily-rate' ELSE NULL END, 'APPLIED_WITHDRAWN', NEW.currency, "
                    + "NEW.applied_rate_id, json_object('withdrawn_reason', NEW.withdrawn_reason), " + NOW + "); END",

            // physical foreign cash per shift
            """
            CREATE TABLE shift_currency_cash (
                shift_id         INTEGER NOT NULL,
                store_id         INTEGER NOT NULL,
                currency         TEXT    NOT NULL REFERENCES currencies (code),
                opening_minor    INTEGER NOT NULL,
                initialized_by   INTEGER NOT NULL,
                initialized_at   TEXT    NOT NULL,
                expected_minor   INTEGER,
                counted_minor    INTEGER,
                difference_minor INTEGER,
                note             TEXT,
                PRIMARY KEY (shift_id, currency),
                FOREIGN KEY (shift_id, store_id) REFERENCES cash_shifts (shift_id, store_id),
                FOREIGN KEY (initialized_by, store_id) REFERENCES users (user_id, store_id),
                CHECK (coalesce(currency IN (%s)
                    AND typeof(opening_minor) = 'integer' AND opening_minor BETWEEN 0 AND 1000000000
                    AND ((expected_minor IS NULL AND counted_minor IS NULL AND difference_minor IS NULL AND note IS NULL)
                      OR (typeof(expected_minor) = 'integer' AND typeof(counted_minor) = 'integer' AND counted_minor >= 0
                          AND difference_minor = counted_minor - expected_minor
                          AND (difference_minor = 0 OR (note IS NOT NULL AND length(trim(note)) BETWEEN 3 AND 300)))), 0))
            )""".formatted(FOREIGN),
            // added while the shift is OPEN, by its cashier or a Store Admin, before any activity in that currency
            """
            CREATE TRIGGER trg_shift_currency_insert BEFORE INSERT ON shift_currency_cash
            WHEN coalesce((SELECT status FROM cash_shifts WHERE shift_id = NEW.shift_id AND store_id = NEW.store_id) IS NOT 'OPEN'
                OR (NEW.initialized_by IS NOT (SELECT cashier_id FROM cash_shifts WHERE shift_id = NEW.shift_id)
                    AND %s IS NOT 'STORE_ADMIN')
                OR EXISTS (SELECT 1 FROM cash_movements WHERE shift_id = NEW.shift_id AND currency = NEW.currency)
                OR NEW.expected_minor IS NOT NULL, 1)
            BEGIN SELECT RAISE(ABORT, 'SHIFT_CURRENCY_NOT_ALLOWED'); END""".formatted(role("NEW.initialized_by")),
            "CREATE TRIGGER trg_shift_currency_audit AFTER INSERT ON shift_currency_cash BEGIN INSERT INTO fx_audit (store_id, actor_type, "
                    + "actor_user_id, action, currency, ref_id, after_json, created_at) VALUES (NEW.store_id, 'USER', NEW.initialized_by, "
                    + "'SHIFT_CURRENCY_INITIALIZED', NEW.currency, NEW.shift_id, json_object('opening_minor', NEW.opening_minor), " + NOW + "); END",
            // counted once, while the shift is OPEN, at the database's own expectation
            """
            CREATE TRIGGER trg_shift_currency_count BEFORE UPDATE ON shift_currency_cash
            WHEN coalesce(OLD.expected_minor IS NOT NULL OR NEW.expected_minor IS NULL
                OR (SELECT status FROM cash_shifts WHERE shift_id = OLD.shift_id) IS NOT 'OPEN'
                OR NEW.shift_id IS NOT OLD.shift_id OR NEW.store_id IS NOT OLD.store_id OR NEW.currency IS NOT OLD.currency
                OR NEW.opening_minor IS NOT OLD.opening_minor OR NEW.initialized_by IS NOT OLD.initialized_by
                OR NEW.initialized_at IS NOT OLD.initialized_at
                OR NEW.expected_minor IS NOT %s, 1)
            BEGIN SELECT RAISE(ABORT, 'SHIFT_CURRENCY_COUNT_INVALID'); END""".formatted(expected("OLD.shift_id", "OLD.currency")),
            noDelete("shift_currency_cash", "SHIFT_CURRENCY_FIXED"),

            // the currency of physical cash in manual movements and in a sale
            "ALTER TABLE cash_movements ADD COLUMN currency TEXT NOT NULL DEFAULT 'ILS' CHECK (currency IN ('ILS', " + FOREIGN + "))",
            "ALTER TABLE sales ADD COLUMN cash_currency TEXT NOT NULL DEFAULT 'ILS' CHECK (cash_currency IN ('ILS', " + FOREIGN + "))",

            // the foreign-cash detail of a completed sale (locked copy of the rate), append-only
            """
            CREATE TABLE payment_fx (
                sale_id                INTEGER PRIMARY KEY NOT NULL,
                store_id               INTEGER NOT NULL,
                shift_id               INTEGER NOT NULL,
                currency               TEXT    NOT NULL,
                tendered_foreign_minor INTEGER NOT NULL,
                applied_rate_id        INTEGER NOT NULL,
                ils_per_unit_ppm       INTEGER NOT NULL,
                rate_basis             TEXT    NOT NULL,
                rate_business_date     TEXT    NOT NULL,
                rate_source_text       TEXT    NOT NULL,
                published_rate_id      INTEGER,
                converted_ils_minor    INTEGER NOT NULL,
                payable_ils_minor      INTEGER NOT NULL,
                change_ils_minor       INTEGER NOT NULL,
                created_at             TEXT    NOT NULL,
                FOREIGN KEY (sale_id, store_id)                    REFERENCES sales (sale_id, store_id),
                FOREIGN KEY (shift_id, store_id)                   REFERENCES cash_shifts (shift_id, store_id),
                FOREIGN KEY (applied_rate_id, store_id, currency)  REFERENCES store_applied_rates (applied_rate_id, store_id, currency),
                FOREIGN KEY (published_rate_id)                    REFERENCES fx_published_rates (published_rate_id),
                UNIQUE (sale_id, currency),
                CHECK (coalesce(currency IN (%s)
                    -- bounds keep tendered x ppm x 100 below 2^63: 10^9 x 10^7 x 100 = 10^18
                    AND typeof(tendered_foreign_minor) = 'integer' AND tendered_foreign_minor BETWEEN 1 AND 1000000000
                    AND typeof(ils_per_unit_ppm) = 'integer' AND ils_per_unit_ppm BETWEEN 1 AND 10000000
                    AND rate_basis IN ('POLICY_AUTO', 'MANUAL')
                    AND (rate_basis = 'POLICY_AUTO') = (published_rate_id IS NOT NULL)
                    AND length(rate_source_text) BETWEEN 3 AND 200
                    AND typeof(converted_ils_minor) = 'integer' AND typeof(payable_ils_minor) = 'integer'
                    AND typeof(change_ils_minor) = 'integer' AND payable_ils_minor > 0 AND change_ils_minor >= 0
                    AND change_ils_minor = converted_ils_minor - payable_ils_minor
                    AND converted_ils_minor = (tendered_foreign_minor * ils_per_unit_ppm * 100)
                          / (1000000 * CASE currency WHEN 'JOD' THEN 1000 ELSE 100 END), 0))
            )""".formatted(FOREIGN),
            // every rule again in the database (the service checks first; this is the last line of defence)
            """
            CREATE TRIGGER trg_payment_fx_insert BEFORE INSERT ON payment_fx
            WHEN coalesce(NOT (
                (SELECT status = 'COMPLETED' AND cash_currency = NEW.currency AND shift_id IS NEW.shift_id AND store_id = NEW.store_id
                   FROM sales WHERE sale_id = NEW.sale_id)
                AND (SELECT payment_method = 'CASH' AND tendered_minor IS NEW.converted_ils_minor AND change_minor IS NEW.change_ils_minor
                        AND CAST(round(amount * 100) AS INTEGER) = NEW.payable_ils_minor
                   FROM payments WHERE sale_id = NEW.sale_id)
                AND (SELECT status = 'OPEN' FROM cash_shifts WHERE shift_id = NEW.shift_id AND store_id = NEW.store_id)
                AND (SELECT status = 'ACTIVE' AND business_date = NEW.rate_business_date AND ils_per_unit_ppm = NEW.ils_per_unit_ppm
                        AND basis = NEW.rate_basis AND published_rate_id IS NEW.published_rate_id
                   FROM store_applied_rates WHERE applied_rate_id = NEW.applied_rate_id AND store_id = NEW.store_id
                        AND currency = NEW.currency)
                AND (SELECT accept_cash = 1 FROM store_fx_policy WHERE store_id = NEW.store_id AND currency = NEW.currency)
                AND EXISTS (SELECT 1 FROM shift_currency_cash WHERE shift_id = NEW.shift_id AND currency = NEW.currency)
            ), 1)
            BEGIN SELECT RAISE(ABORT, 'FX_PAYMENT_INVALID'); END""",
            // change must be payable with physical ILS: whole multiples of the store's smallest unit (no silent rounding)
            """
            CREATE TRIGGER trg_payment_fx_change_payable BEFORE INSERT ON payment_fx
            WHEN NEW.change_ils_minor % coalesce((SELECT ils_change_unit_minor FROM store_fx_settings WHERE store_id = NEW.store_id), 1) <> 0
            BEGIN SELECT RAISE(ABORT, 'CHANGE_NOT_PAYABLE'); END""",
            // the ILS change must be in the drawer: never a negative ILS balance
            "CREATE TRIGGER trg_payment_fx_change_available BEFORE INSERT ON payment_fx WHEN coalesce(" + ilsExpected("NEW.shift_id")
                    + " - NEW.change_ils_minor < 0, 1) BEGIN SELECT RAISE(ABORT, 'CHANGE_UNAVAILABLE'); END",
            noChange("payment_fx", "FX_PAYMENT_FIXED"),
            noDelete("payment_fx", "FX_PAYMENT_FIXED"),
            // a foreign-cash sale cannot COMMIT without its payment_fx row (deferred key, checked at commit)
            """
            CREATE TABLE sale_fx_marker (
                sale_id  INTEGER PRIMARY KEY NOT NULL,
                currency TEXT    NOT NULL,
                FOREIGN KEY (sale_id, currency) REFERENCES payment_fx (sale_id, currency) DEFERRABLE INITIALLY DEFERRED
            )""",
            noChange("sale_fx_marker", "FX_MARKER_FIXED"),
            noDelete("sale_fx_marker", "FX_MARKER_FIXED"),
            "CREATE TRIGGER trg_sale_fx_marker_i AFTER INSERT ON sales WHEN NEW.status = 'COMPLETED' AND NEW.cash_currency <> 'ILS' "
                    + "BEGIN INSERT INTO sale_fx_marker (sale_id, currency) VALUES (NEW.sale_id, NEW.cash_currency); END",
            "CREATE TRIGGER trg_sale_fx_marker_u AFTER UPDATE OF status ON sales WHEN NEW.status = 'COMPLETED' "
                    + "AND OLD.status IS NOT 'COMPLETED' AND NEW.cash_currency <> 'ILS' "
                    + "BEGIN INSERT INTO sale_fx_marker (sale_id, currency) VALUES (NEW.sale_id, NEW.cash_currency); END",
            // the cash currency of a completed sale never changes; foreign cash needs a tracked shift
            "CREATE TRIGGER trg_sale_cash_currency_fixed BEFORE UPDATE OF cash_currency ON sales WHEN OLD.status = 'COMPLETED' "
                    + "AND NEW.cash_currency IS NOT OLD.cash_currency BEGIN SELECT RAISE(ABORT, 'SALE_CURRENCY_FIXED'); END",
            "CREATE TRIGGER trg_sale_fx_shift_i BEFORE INSERT ON sales WHEN NEW.cash_currency <> 'ILS' AND NEW.status = 'COMPLETED' "
                    + "AND NEW.shift_id IS NULL BEGIN SELECT RAISE(ABORT, 'SHIFT_REQUIRED'); END",
            "CREATE TRIGGER trg_sale_fx_shift_u BEFORE UPDATE ON sales WHEN NEW.cash_currency <> 'ILS' AND NEW.status = 'COMPLETED' "
                    + "AND NEW.shift_id IS NULL BEGIN SELECT RAISE(ABORT, 'SHIFT_REQUIRED'); END",
            // a foreign-cash sale is paid in CASH and its payment records what the conversion gave and the ILS change
            """
            CREATE TRIGGER trg_payment_fx_sale BEFORE INSERT ON payments
            WHEN (SELECT cash_currency FROM sales WHERE sale_id = NEW.sale_id) IS NOT 'ILS'
                AND (NEW.payment_method IS NOT 'CASH' OR NEW.tendered_minor IS NULL OR NEW.change_minor IS NULL)
            BEGIN SELECT RAISE(ABORT, 'FX_PAYMENT_INVALID'); END""",

            // ── the single source of truth for drawer cash, per shift and currency ──
            """
            CREATE VIEW v_shift_cash_expected AS
            SELECT s.shift_id AS shift_id, s.store_id AS store_id, 'ILS' AS currency,
              s.opening_cash_minor
              + coalesce((SELECT sum(CAST(round(p.amount * 100) AS INTEGER)) FROM payments p JOIN sales x ON x.sale_id = p.sale_id
                          WHERE x.shift_id = s.shift_id AND p.payment_method = 'CASH' AND x.cash_currency = 'ILS'), 0)
              - coalesce((SELECT sum(f.change_ils_minor) FROM payment_fx f WHERE f.shift_id = s.shift_id), 0)
              - coalesce((SELECT sum(coalesce(r.refund_minor, CAST(round(r.refund_amount * 100) AS INTEGER)))
                          FROM returns r WHERE r.shift_id = s.shift_id AND r.refund_method = 'CASH'), 0)
              + coalesce((SELECT sum(m.amount_minor) FROM cash_movements m WHERE m.shift_id = s.shift_id AND m.currency = 'ILS'
                          AND m.type = 'CASH_IN'), 0)
              - coalesce((SELECT sum(m.amount_minor) FROM cash_movements m WHERE m.shift_id = s.shift_id AND m.currency = 'ILS'
                          AND m.type IN ('CASH_OUT', 'CHEQUE_REFUND_OUT')), 0) AS expected_minor
            FROM cash_shifts s
            UNION ALL
            SELECT c.shift_id, c.store_id, c.currency,
              c.opening_minor
              + coalesce((SELECT sum(f.tendered_foreign_minor) FROM payment_fx f WHERE f.shift_id = c.shift_id AND f.currency = c.currency), 0)
              + coalesce((SELECT sum(m.amount_minor) FROM cash_movements m WHERE m.shift_id = c.shift_id AND m.currency = c.currency
                          AND m.type = 'CASH_IN'), 0)
              - coalesce((SELECT sum(m.amount_minor) FROM cash_movements m WHERE m.shift_id = c.shift_id AND m.currency = c.currency
                          AND m.type = 'CASH_OUT'), 0)
            FROM shift_currency_cash c""",

            // ── V7 triggers that computed ILS drawer cash: replaced (V7's file is unchanged) ──
            "DROP TRIGGER trg_shift_expected",
            "CREATE TRIGGER trg_shift_expected BEFORE UPDATE ON cash_shifts WHEN NEW.status = 'CLOSED' AND OLD.status = 'OPEN' "
                    + "AND NEW.expected_cash_minor IS NOT " + ilsExpected("OLD.shift_id")
                    + " BEGIN SELECT RAISE(ABORT, 'SHIFT_EXPECTED_MISMATCH'); END",
            "DROP TRIGGER trg_return_cash_within_drawer",
            "CREATE TRIGGER trg_return_cash_within_drawer BEFORE INSERT ON returns WHEN NEW.refund_method = 'CASH' "
                    + "AND NEW.shift_id IS NOT NULL AND coalesce(NEW.refund_minor, CAST(round(NEW.refund_amount * 100) AS INTEGER)) > "
                    + ilsExpected("NEW.shift_id") + " BEGIN SELECT RAISE(ABORT, 'DRAWER_INSUFFICIENT'); END",
            // a shift closes only when every currency it holds was counted (all or nothing)
            "CREATE TRIGGER trg_shift_currencies_counted BEFORE UPDATE ON cash_shifts WHEN NEW.status = 'CLOSED' AND OLD.status = 'OPEN' "
                    + "AND EXISTS (SELECT 1 FROM shift_currency_cash WHERE shift_id = OLD.shift_id AND counted_minor IS NULL) "
                    + "BEGIN SELECT RAISE(ABORT, 'SHIFT_CURRENCY_NOT_COUNTED'); END",
            // manual cash in / out per currency: a foreign movement needs the currency in the shift; never below zero
            """
            CREATE TRIGGER trg_cash_movement_currency BEFORE INSERT ON cash_movements
            WHEN coalesce((NEW.type = 'CHEQUE_REFUND_OUT' AND NEW.currency <> 'ILS')
                OR (NEW.currency <> 'ILS' AND NOT EXISTS (SELECT 1 FROM shift_currency_cash
                       WHERE shift_id = NEW.shift_id AND currency = NEW.currency))
                OR (NEW.type IN ('CASH_OUT', 'CHEQUE_REFUND_OUT') AND NEW.amount_minor > %s), 1)
            BEGIN SELECT RAISE(ABORT, 'DRAWER_INSUFFICIENT'); END""".formatted(expected("NEW.shift_id", "NEW.currency"))
    );

    private static String policyJson(String row) {
        return "json_object('accept_cash', " + row + ".accept_cash, 'mode', " + row + ".mode, 'margin_bps', " + row + ".margin_bps, "
                + "'max_rate_age_days', " + row + ".max_rate_age_days, 'allow_cached_offline', " + row + ".allow_cached_offline, "
                + "'max_manual_deviation_bps', " + row + ".max_manual_deviation_bps, 'version', " + row + ".version)";
    }

    /** V8 events that publish drawer cash now include the currency (old sealed events are unchanged). */
    static List<String> syncTriggers() {
        List<String> t = new ArrayList<>();
        t.add("DROP TRIGGER trg_sync_shift_closed");
        t.add(V8__sync_outbox.live("shift_closed", "UPDATE OF status", "cash_shifts", "NEW.status = 'CLOSED' AND OLD.status IS NOT 'CLOSED'",
                "NEW.store_id", "SHIFT", "NEW.shift_id", "SHIFT_CLOSED",
                "json_patch(" + V8__sync_outbox.snap("cash_shifts", "NEW") + ", json_object('currencies', (SELECT json_group_array("
                        + "json_object('currency', c.currency, 'opening_minor', c.opening_minor, 'expected_minor', c.expected_minor, "
                        + "'counted_minor', c.counted_minor, 'difference_minor', c.difference_minor, 'note', c.note)) FROM "
                        + "(SELECT * FROM shift_currency_cash WHERE shift_id = NEW.shift_id ORDER BY currency) c)))"));
        t.add("DROP TRIGGER trg_sync_movement_recorded");
        t.add(V8__sync_outbox.live("movement_recorded", "INSERT", "cash_movements", null, "NEW.store_id", "MOVEMENT", "NEW.movement_id",
                "MOVEMENT_RECORDED", "json_patch(" + V8__sync_outbox.snap("cash_movements", "NEW")
                        + ", json_object('currency', NEW.currency))"));
        return t;
    }

    @Override
    public Integer getChecksum() {
        CRC32 crc = new CRC32();
        for (String s : STEPS) crc.update(s.getBytes(StandardCharsets.UTF_8));
        for (String s : syncTriggers()) crc.update(s.getBytes(StandardCharsets.UTF_8));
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
        log.info("V10 multi-currency added in {} ms; existing rows kept unchanged", o.millis());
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
        Map<Long, Long> ilsBefore = v7IlsExpected(c);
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
            for (String s : syncTriggers()) exec(c, s);
            verifyAfter(c, rows, hashes, columns, objects, ilsBefore);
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

    /** Stops before ANY change (no backup, no schema) unless this is a sound version-9 database. */
    static void preflight(Connection c) throws SQLException {
        if (!"ok".equalsIgnoreCase(one(c, "PRAGMA integrity_check"))) throw new IllegalStateException("Integrity check failed; nothing was changed");
        if (count(c, "SELECT COUNT(*) FROM pragma_foreign_key_check") > 0) {
            throw new IllegalStateException("Broken references in the database; nothing was changed");
        }
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'flyway_schema_history'") > 0) {
            String v = one(c, "SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success = 1");
            if (!"9".equals(v)) throw new IllegalStateException("Database schema is at version " + v + ", not 9; nothing was changed");
        }
        if (count(c, "SELECT COUNT(*) FROM pragma_table_info('users') WHERE name = 'email'") == 0) {
            throw new IllegalStateException("V9 (users.email) is missing; V10 runs only after V9; nothing was changed");
        }
        for (String t : NEW_TABLES) {
            if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = '" + t + "'") > 0) {
                throw new IllegalStateException("Table " + t + " already exists; nothing was changed");
            }
        }
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'v_shift_cash_expected'") > 0) {
            throw new IllegalStateException("View v_shift_cash_expected already exists; nothing was changed");
        }
        for (String col : new String[]{"cash_movements:currency", "sales:cash_currency"}) {
            String[] tc = col.split(":");
            if (count(c, "SELECT COUNT(*) FROM pragma_table_info('" + tc[0] + "') WHERE name = '" + tc[1] + "'") > 0) {
                throw new IllegalStateException(tc[0] + "." + tc[1] + " already exists; nothing was changed");
            }
        }
        for (String trg : new String[]{"trg_shift_expected", "trg_return_cash_within_drawer", "trg_sync_shift_closed", "trg_sync_movement_recorded"}) {
            if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name = '" + trg + "'") != 1) {
                throw new IllegalStateException("Expected trigger " + trg + " is missing; nothing was changed");
            }
        }
    }

    /** Each shift's ILS drawer expectation by the V7 formula (before V10): must be the same afterwards. */
    static Map<Long, Long> v7IlsExpected(Connection c) throws SQLException {
        Map<Long, Long> m = new LinkedHashMap<>();
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery("""
                SELECT s.shift_id, s.opening_cash_minor
                  + coalesce((SELECT sum(CAST(round(p.amount * 100) AS INTEGER)) FROM payments p JOIN sales x ON x.sale_id = p.sale_id
                              WHERE x.shift_id = s.shift_id AND p.payment_method = 'CASH'), 0)
                  - coalesce((SELECT sum(coalesce(r.refund_minor, CAST(round(r.refund_amount * 100) AS INTEGER)))
                              FROM returns r WHERE r.shift_id = s.shift_id AND r.refund_method = 'CASH'), 0)
                  + coalesce((SELECT sum(amount_minor) FROM cash_movements WHERE shift_id = s.shift_id AND type = 'CASH_IN'), 0)
                  - coalesce((SELECT sum(amount_minor) FROM cash_movements WHERE shift_id = s.shift_id
                              AND type IN ('CASH_OUT', 'CHEQUE_REFUND_OUT')), 0)
                FROM cash_shifts s ORDER BY s.shift_id""")) {
            while (r.next()) m.put(r.getLong(1), r.getLong(2));
        }
        return m;
    }

    static void verifyAfter(Connection c, Map<String, Long> rows, Map<String, String> hashes, Map<String, List<String>> columns,
                            TreeSet<String> objectsBefore, Map<Long, Long> ilsBefore) throws Exception {
        if (!counts(c, rows.keySet()).equals(rows)) throw new IllegalStateException("Row counts changed; rolled back");
        if (!hashes(c, columns).equals(hashes)) throw new IllegalStateException("Existing data changed; rolled back");
        TreeSet<String> now = objects(c);
        for (String o : objectsBefore) if (!now.contains(o)) throw new IllegalStateException("Lost " + o + "; rolled back");
        if (count(c, "SELECT COUNT(*) FROM cash_movements WHERE currency IS NOT 'ILS'") != 0
                || count(c, "SELECT COUNT(*) FROM sales WHERE cash_currency IS NOT 'ILS'") != 0) {
            throw new IllegalStateException("Existing cash was not all ILS; rolled back");
        }
        for (String t : NEW_TABLES) {
            if (!t.equals("currencies") && count(c, "SELECT COUNT(*) FROM " + t) != 0) throw new IllegalStateException(t + " not empty; rolled back");
        }
        if (count(c, "SELECT COUNT(*) FROM currencies") != 4) throw new IllegalStateException("Currencies missing; rolled back");
        Map<Long, Long> ilsAfter = new LinkedHashMap<>();
        try (Statement s = c.createStatement(); ResultSet r = s.executeQuery(
                "SELECT shift_id, expected_minor FROM v_shift_cash_expected WHERE currency = 'ILS' ORDER BY shift_id")) {
            while (r.next()) ilsAfter.put(r.getLong(1), r.getLong(2));
        }
        if (!ilsAfter.equals(ilsBefore)) throw new IllegalStateException("A shift's ILS drawer expectation changed; rolled back");
        if (count(c, "SELECT COUNT(*) FROM cash_shifts s JOIN v_shift_cash_expected v ON v.shift_id = s.shift_id AND v.currency = 'ILS' "
                + "WHERE s.status = 'CLOSED' AND v.expected_minor IS NOT s.expected_cash_minor") != 0) {
            throw new IllegalStateException("A closed shift no longer matches its recorded expectation; rolled back");
        }
        if (count(c, "SELECT COUNT(*) FROM pragma_foreign_key_check") > 0) throw new IllegalStateException("Broken references; rolled back");
        if (!"ok".equalsIgnoreCase(one(c, "PRAGMA quick_check"))) throw new IllegalStateException("quick_check failed; rolled back");
    }

    /** True when the history holds a FAILED version 10 attempt and V10 left nothing behind. */
    public static boolean failedAttemptLeftNoChanges(Connection c, String historyTable) throws SQLException {
        String h = '"' + historyTable.replace("\"", "\"\"") + '"';
        if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = '" + historyTable.replace("'", "''") + "'") == 0) return false;
        if (count(c, "SELECT COUNT(*) FROM " + h + " WHERE version = '10' AND success = 0") == 0) return false;
        if (count(c, "SELECT COUNT(*) FROM " + h + " WHERE success = 1 AND CAST(version AS INTEGER) >= 10") > 0) return false;
        for (String t : NEW_TABLES) if (count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = '" + t + "'") > 0) return false;
        return count(c, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'v_shift_cash_expected'") == 0
                && count(c, "SELECT COUNT(*) FROM pragma_table_info('sales') WHERE name = 'cash_currency'") == 0;
    }
}
