package com.clixsell.central.db;

import org.springframework.core.io.ClassPathResource;
import org.springframework.stereotype.Component;

import javax.sql.DataSource;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.Statement;
import java.util.HexFormat;
import java.util.List;

/**
 * Versioned schema for the central PostgreSQL database (C1, C2, ...). Flyway 10+ needs a separate PostgreSQL module
 * that is not an approved download, so this small runner does the same essentials: each version is applied once,
 * in one transaction, under an advisory lock, recorded with its SHA-256; a changed script that was already applied
 * stops the service (it is never re-run or silently accepted).
 */
@Component
public class SchemaMigrator {

    public static final List<String> VERSIONS = List.of("C1__core", "C2__fx_payments");
    private static final long LOCK = 0x436c697853656c6cL; // "ClixSell"

    public SchemaMigrator(DataSource ds) throws Exception {
        migrate(ds);
    }

    public static void migrate(DataSource ds) throws Exception {
        try (Connection c = ds.getConnection()) {
            c.setAutoCommit(false);
            try (Statement s = c.createStatement()) {
                s.execute("SELECT pg_advisory_xact_lock(" + LOCK + ")");
                s.execute("CREATE TABLE IF NOT EXISTS central_schema_version (version TEXT PRIMARY KEY, "
                        + "sha256 TEXT NOT NULL, applied_at TIMESTAMPTZ NOT NULL DEFAULT now())");
            }
            c.commit();
            for (String v : VERSIONS) {
                String sql = new String(new ClassPathResource("central/" + v + ".sql").getInputStream().readAllBytes(),
                        StandardCharsets.UTF_8);
                String hash = HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(sql.getBytes(StandardCharsets.UTF_8)));
                try (Statement s = c.createStatement()) {
                    s.execute("SELECT pg_advisory_xact_lock(" + LOCK + ")");
                }
                String applied = null;
                try (PreparedStatement p = c.prepareStatement("SELECT sha256 FROM central_schema_version WHERE version = ?")) {
                    p.setString(1, v);
                    try (ResultSet r = p.executeQuery()) {
                        if (r.next()) applied = r.getString(1);
                    }
                }
                if (applied != null) {
                    c.commit();
                    if (!applied.equals(hash)) {
                        throw new IllegalStateException("Central schema " + v + " was changed after it was applied "
                                + "(recorded " + applied + ", now " + hash + "); refusing to start.");
                    }
                    continue;
                }
                try (Statement s = c.createStatement(); PreparedStatement p =
                        c.prepareStatement("INSERT INTO central_schema_version (version, sha256) VALUES (?, ?)")) {
                    s.execute(sql);
                    p.setString(1, v);
                    p.setString(2, hash);
                    p.executeUpdate();
                    c.commit();
                } catch (Exception e) {
                    c.rollback();
                    throw new IllegalStateException("Central schema " + v + " failed and was rolled back: " + e.getMessage(), e);
                }
            }
        }
    }
}
