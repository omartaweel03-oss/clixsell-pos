package com.clixsell.central.security;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.dao.DuplicateKeyException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.sql.Timestamp;
import java.time.Clock;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Checks a store's request, in this order: the installation and key exist and may be used (ACTIVE or ROTATING; not
 * REVOKED), the timestamp is within ±window, the Ed25519 signature is valid, and the nonce was never used before
 * (stored until timestamp + 2 × window). Any failure is a {@link Refused} with a code; nothing is applied.
 */
@Component
public class RequestVerifier {

    public record Caller(String installationId, String keyId) {
    }

    public static class Refused extends RuntimeException {
        public final String code;

        public Refused(String code) {
            super(code);
            this.code = code;
        }
    }

    private static final Pattern INSTALLATION = Pattern.compile("^[0-9a-f]{32}$");
    private static final Pattern KEY_ID = Pattern.compile("^[A-Za-z0-9._-]{8,64}$");
    private static final Pattern NONCE = Pattern.compile("^[0-9a-f]{32}$");

    private final JdbcTemplate db;
    private final Clock clock;
    private final long windowSeconds;

    public RequestVerifier(JdbcTemplate db, Clock clock, @Value("${clixsell.central.window-seconds:300}") long windowSeconds) {
        this.db = db;
        this.clock = clock;
        this.windowSeconds = windowSeconds;
    }

    public Caller verify(String method, String path, Map<String, String> headers, byte[] body) {
        String inst = headers.get(Signatures.H_INSTALLATION), keyId = headers.get(Signatures.H_KEY_ID);
        String ts = headers.get(Signatures.H_TIMESTAMP), nonce = headers.get(Signatures.H_NONCE);
        String sig = headers.get(Signatures.H_SIGNATURE);
        if (inst == null || keyId == null || ts == null || nonce == null || sig == null) throw new Refused("AUTH_MISSING");
        if (!INSTALLATION.matcher(inst).matches() || !KEY_ID.matcher(keyId).matches() || !NONCE.matcher(nonce).matches()
                || !ts.matches("^[0-9]{1,12}$") || sig.length() > 200) {
            throw new Refused("AUTH_MALFORMED");
        }
        List<Map<String, Object>> key = db.queryForList("SELECT k.public_key, k.status AS key_status, i.status AS inst_status "
                + "FROM installation_keys k JOIN installations i ON i.installation_id = k.installation_id "
                + "WHERE k.installation_id = ? AND k.key_id = ?", inst, keyId);
        if (key.isEmpty()) throw new Refused("AUTH_UNKNOWN_KEY");
        if (!"ACTIVE".equals(key.get(0).get("inst_status"))) throw new Refused("AUTH_INSTALLATION_REVOKED");
        if ("REVOKED".equals(key.get(0).get("key_status"))) throw new Refused("AUTH_KEY_REVOKED");
        long timestamp = Long.parseLong(ts), now = Instant.now(clock).getEpochSecond();
        if (Math.abs(now - timestamp) > windowSeconds) throw new Refused("AUTH_CLOCK_WINDOW");
        try {
            if (!Signatures.verify(Signatures.publicKey((String) key.get(0).get("public_key")),
                    Signatures.canonical(method, path, inst, keyId, timestamp, nonce, body), sig)) {
                throw new Refused("AUTH_BAD_SIGNATURE");
            }
        } catch (Refused r) {
            throw r;
        } catch (Exception e) {
            throw new Refused("AUTH_BAD_SIGNATURE");
        }
        db.update("DELETE FROM used_nonces WHERE expires_at < ?", Timestamp.from(Instant.now(clock)));
        try {
            db.update("INSERT INTO used_nonces (installation_id, nonce, expires_at) VALUES (?, ?, ?)", inst, nonce,
                    Timestamp.from(Instant.ofEpochSecond(timestamp + 2 * windowSeconds)));
        } catch (DuplicateKeyException e) {
            throw new Refused("AUTH_REPLAY");
        }
        // rotation: the first good request with a ROTATING key makes it the active key and retires the old one
        if ("ROTATING".equals(key.get(0).get("key_status"))) {
            db.update("UPDATE installation_keys SET status = 'REVOKED', revoked_at = now() WHERE installation_id = ? "
                    + "AND status = 'ACTIVE' AND key_id <> ?", inst, keyId);
            db.update("UPDATE installation_keys SET status = 'ACTIVE' WHERE installation_id = ? AND key_id = ?", inst, keyId);
        }
        return new Caller(inst, keyId);
    }
}
