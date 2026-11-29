package com.clixsell.pos.sync;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.PrivateKey;
import java.security.SecureRandom;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Phase 3 (M3.2): sends the outbox to the central server, in outbox order, signed with the store server's Ed25519
 * key. Off until a System Admin enables synchronization AND a key file is configured
 * (clixsell.sync.private-key-file). Selling never waits for it: it runs on its own schedule, and a failure only
 * leaves events PENDING for the next attempt (exponential backoff, at most 10 minutes).
 * <ul>
 *   <li>Seals first (PayloadSealer), then sends the next batch after the last acknowledged event, exactly the stored
 *       bytes, so a retry can never differ from the first attempt.</li>
 *   <li>Everything up to the central server's position becomes ACKED; events it held for review become QUARANTINED;
 *       the rest return to PENDING.</li>
 *   <li>A central STOP (e.g. a store not registered, a financial conflict) is kept as the blocked event and shown in
 *       the status; it is retried, never skipped. A central position behind ours (CENTRAL_BEHIND) acknowledges
 *       nothing.</li>
 * </ul>
 * Logged: result, codes, outbox range. Never the key, the signature or a payload.
 */
@Service
public class SyncUploader {

    private static final Logger log = LoggerFactory.getLogger(SyncUploader.class);
    public static final String PATH = "/api/sync/v1/events";

    public enum Outcome { NOT_CONFIGURED, KEY_PROBLEM, BACKING_OFF, NOTHING_TO_SEND, OK, PARTIAL, QUARANTINE, BLOCKED, NETWORK, REFUSED, ERROR }

    private final JdbcTemplate db;
    private final TransactionTemplate tx;
    private final PayloadSealer sealer;
    private final Clock clock;
    private final String keyFile;
    private final int batchSize;
    private final HttpClient http;
    private final JsonMapper json = JsonMapper.builder().build();
    private final SecureRandom random = new SecureRandom();
    private Instant nextAttempt = Instant.EPOCH;

    public SyncUploader(JdbcTemplate db, PlatformTransactionManager tm, PayloadSealer sealer,
                        @Value("${clixsell.sync.private-key-file:}") String keyFile,
                        @Value("${clixsell.sync.batch-size:200}") int batchSize) {
        this.db = db;
        this.tx = new TransactionTemplate(tm);
        this.sealer = sealer;
        this.clock = Clock.systemUTC();
        this.keyFile = keyFile;
        this.batchSize = Math.max(1, Math.min(batchSize, 500));
        this.http = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).proxy(HttpClient.Builder.NO_PROXY).build();
    }

    public boolean keyFileConfigured() {
        return keyFile != null && !keyFile.isBlank() && Files.isRegularFile(Path.of(keyFile));
    }

    @Scheduled(initialDelayString = "${clixsell.sync.initial-delay-ms:20000}", fixedDelayString = "${clixsell.sync.interval-ms:15000}")
    public void scheduled() {
        try {
            runOnce(false);
        } catch (Exception e) {
            log.warn("sync attempt failed unexpectedly: {}", e.getClass().getSimpleName());
        }
    }

    /** One attempt; {@code force} ignores the backoff (System Admin "send now"). */
    public synchronized Outcome runOnce(boolean force) {
        Map<String, Object> inst = db.queryForMap("SELECT installation_id, epoch, enabled, central_url, active_key_id FROM sync_installation WHERE id = 1");
        if (((Number) inst.get("enabled")).intValue() != 1 || inst.get("central_url") == null || inst.get("active_key_id") == null) {
            return Outcome.NOT_CONFIGURED;
        }
        Instant now = Instant.now(clock);
        if (!force && now.isBefore(nextAttempt)) return Outcome.BACKING_OFF;
        PrivateKey key;
        try {
            if (keyFile == null || keyFile.isBlank()) throw new IllegalStateException("SYNC_KEY_FILE_MISSING");
            key = SyncKeys.load(Path.of(keyFile));
        } catch (Exception e) {
            String code = e.getMessage() != null && e.getMessage().startsWith("SYNC_KEY") ? e.getMessage() : "SYNC_KEY_FILE_INVALID";
            failed(now, null, null, null, Outcome.KEY_PROBLEM, code, "the key file cannot be used");
            return Outcome.KEY_PROBLEM;
        }
        while (true) {
            Integer n = tx.execute(st -> sealer.sealPending(500));
            if (n == null || n < 500) break;
            if (db.queryForObject("SELECT COUNT(*) FROM sync_outbox WHERE payload_hash IS NULL AND outbox_id <= "
                    + "(SELECT last_acked_outbox_id FROM sync_state WHERE id = 1) + ?", Long.class, batchSize) == 0) break;
        }
        long acked = db.queryForObject("SELECT last_acked_outbox_id FROM sync_state WHERE id = 1", Long.class);
        List<Map<String, Object>> rows = db.queryForList("SELECT outbox_id, prev_outbox_id, event_id, store_id, entity_type, entity_id, "
                + "event_type, origin, created_at, payload, payload_hash, status FROM sync_outbox WHERE outbox_id > ? "
                + "ORDER BY outbox_id LIMIT ?", acked, batchSize);
        List<Map<String, Object>> batch = new ArrayList<>();
        for (Map<String, Object> r : rows) {
            if (r.get("payload_hash") == null || "ACKED".equals(r.get("status")) || "QUARANTINED".equals(r.get("status"))) break;
            batch.add(r);
        }
        if (batch.isEmpty()) {
            db.update("UPDATE sync_state SET last_attempt_at = ? WHERE id = 1", iso(now));
            return Outcome.NOTHING_TO_SEND;
        }
        long first = num(batch.get(0), "outbox_id"), last = num(batch.get(batch.size() - 1), "outbox_id");
        tx.executeWithoutResult(st -> db.update("UPDATE sync_outbox SET status = 'SENT', attempts = attempts + 1, sent_at = ? "
                + "WHERE outbox_id BETWEEN ? AND ? AND status IN ('PENDING', 'SENT')", iso(now), first, last));
        byte[] body;
        try {
            Map<String, Object> b = new LinkedHashMap<>();
            b.put("installationId", inst.get("installation_id"));
            b.put("epoch", ((Number) inst.get("epoch")).intValue());
            List<Map<String, Object>> events = new ArrayList<>();
            for (Map<String, Object> r : batch) {
                Map<String, Object> e = new LinkedHashMap<>();
                e.put("outboxId", num(r, "outbox_id"));
                e.put("prevOutboxId", num(r, "prev_outbox_id"));
                e.put("eventId", r.get("event_id"));
                e.put("storeId", num(r, "store_id"));
                e.put("entityType", r.get("entity_type"));
                e.put("entityId", num(r, "entity_id"));
                e.put("eventType", r.get("event_type"));
                e.put("origin", r.get("origin"));
                e.put("createdAt", r.get("created_at"));
                e.put("payload", r.get("payload"));
                e.put("payloadHash", r.get("payload_hash"));
                events.add(e);
            }
            b.put("events", events);
            body = json.writeValueAsBytes(b);
        } catch (Exception e) {
            failed(now, first, last, null, Outcome.ERROR, "SYNC_ENCODE", "could not encode the batch");
            return Outcome.ERROR;
        }
        HttpResponse<byte[]> resp;
        try {
            long ts = now.getEpochSecond();
            byte[] nb = new byte[16];
            random.nextBytes(nb);
            String nonce = HexFormat.of().formatHex(nb);
            String installation = (String) inst.get("installation_id"), keyId = (String) inst.get("active_key_id");
            String signature = SyncKeys.sign(key, SyncKeys.canonical("POST", PATH, installation, keyId, ts, nonce, body));
            String base = ((String) inst.get("central_url")).replaceAll("/+$", "");
            HttpRequest req = HttpRequest.newBuilder(URI.create(base + PATH)).timeout(Duration.ofSeconds(30))
                    .header("Content-Type", "application/json")
                    .header("X-ClixSell-Installation", installation).header("X-ClixSell-Key-Id", keyId)
                    .header("X-ClixSell-Timestamp", String.valueOf(ts)).header("X-ClixSell-Nonce", nonce)
                    .header("X-ClixSell-Signature", signature)
                    .POST(HttpRequest.BodyPublishers.ofByteArray(body)).build();
            resp = http.send(req, HttpResponse.BodyHandlers.ofByteArray());
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            failed(now, first, last, null, Outcome.NETWORK, "NETWORK", "interrupted");
            return Outcome.NETWORK;
        } catch (Exception e) {
            failed(now, first, last, null, Outcome.NETWORK, "NETWORK", e.getClass().getSimpleName());
            return Outcome.NETWORK;
        }
        JsonNode answer;
        try {
            answer = json.readTree(resp.body());
        } catch (Exception e) {
            answer = null;
        }
        if (resp.statusCode() != 200 || answer == null || !answer.has("lastApplied")) {
            String code = answer != null && answer.hasNonNull("error") ? answer.get("error").asString() : "HTTP_" + resp.statusCode();
            Outcome o = resp.statusCode() == 401 ? Outcome.REFUSED : Outcome.ERROR;
            failed(now, first, last, resp.statusCode(), o, code, "central answered " + resp.statusCode());
            return o;
        }
        long lastApplied = answer.get("lastApplied").asLong();
        List<Long> quarantined = new ArrayList<>();
        for (JsonNode q : answer.path("quarantined")) quarantined.add(q.asLong());
        JsonNode stop = answer.get("stop");
        String stopCode = stop == null || stop.isNull() ? null : stop.path("code").asString();
        Long stopAt = stopCode == null ? null : stop.path("outboxId").asLong();
        if (lastApplied < acked) {
            failed(now, first, last, 200, Outcome.ERROR, "CENTRAL_BEHIND", "central position " + lastApplied + " is behind ours " + acked);
            return Outcome.ERROR;
        }
        Outcome outcome = stopCode != null && !"GAP".equals(stopCode) ? Outcome.BLOCKED
                : !quarantined.isEmpty() ? Outcome.QUARANTINE : lastApplied >= last ? Outcome.OK : Outcome.PARTIAL;
        String at = iso(Instant.now(clock));
        tx.executeWithoutResult(st -> {
            for (Long q : quarantined) {
                db.update("UPDATE sync_outbox SET status = 'QUARANTINED', last_error = 'QUARANTINED_BY_CENTRAL' WHERE outbox_id = ? "
                        + "AND status IN ('PENDING', 'SENT')", q);
            }
            db.update("UPDATE sync_outbox SET status = 'ACKED', acked_at = ?, last_error = NULL WHERE outbox_id <= ? "
                    + "AND status IN ('PENDING', 'SENT')", at, lastApplied);
            db.update("UPDATE sync_outbox SET status = 'PENDING', last_error = ? WHERE status = 'SENT'", stopCode);
            db.update("UPDATE sync_state SET last_acked_outbox_id = max(last_acked_outbox_id, ?), last_attempt_at = ?, "
                            + "last_success_at = CASE WHEN ? IS NULL THEN ? ELSE last_success_at END, last_error_code = ?, last_error = ?, "
                            + "consecutive_failures = CASE WHEN ? IS NULL THEN 0 ELSE consecutive_failures + 1 END, blocked_outbox_id = ? WHERE id = 1",
                    lastApplied, at, stopCode, at, stopCode, stopCode == null ? null : trim(stop.path("detail").asString()), stopCode,
                    outcome == Outcome.BLOCKED ? stopAt : null);
            db.update("INSERT INTO sync_attempt_log (started_at, finished_at, from_outbox_id, to_outbox_id, http_status, result, error_code, "
                    + "acked_up_to) VALUES (?, ?, ?, ?, 200, ?, ?, ?)", iso(now), at, first, last, outcome.name(), stopCode, lastApplied);
        });
        nextAttempt = stopCode == null ? Instant.EPOCH : backoff(now);
        log.info("sync attempt result={} code={} range={}..{} ackedUpTo={} quarantined={}", outcome, stopCode == null ? "-" : stopCode,
                first, last, lastApplied, quarantined.size());
        return outcome;
    }

    private void failed(Instant started, Long first, Long last, Integer http, Outcome o, String code, String detail) {
        String at = iso(Instant.now(clock));
        tx.executeWithoutResult(st -> {
            db.update("UPDATE sync_outbox SET status = 'PENDING', last_error = ? WHERE status = 'SENT'", code);
            db.update("UPDATE sync_state SET last_attempt_at = ?, last_error_code = ?, last_error = ?, "
                    + "consecutive_failures = consecutive_failures + 1 WHERE id = 1", at, code, trim(detail));
            db.update("INSERT INTO sync_attempt_log (started_at, finished_at, from_outbox_id, to_outbox_id, http_status, result, error_code) "
                    + "VALUES (?, ?, ?, ?, ?, ?, ?)", iso(started), at, first, last, http, logResult(o), code);
        });
        nextAttempt = backoff(started);
        log.warn("sync attempt result={} code={} range={}..{}", o, code, first, last);
    }

    private Instant backoff(Instant from) {
        int f = db.queryForObject("SELECT consecutive_failures FROM sync_state WHERE id = 1", Integer.class);
        long seconds = Math.min(600, 5L << Math.min(Math.max(f - 1, 0), 7));
        return from.plusSeconds(seconds);
    }

    private static String logResult(Outcome o) {
        return switch (o) {
            case NETWORK -> "NETWORK";
            case REFUSED, KEY_PROBLEM -> "REFUSED";
            default -> "ERROR";
        };
    }

    private static long num(Map<String, Object> r, String k) {
        return ((Number) r.get(k)).longValue();
    }

    private static String iso(Instant i) {
        return i.truncatedTo(ChronoUnit.SECONDS).toString();
    }

    private static String trim(String s) {
        return s == null ? null : s.length() > 500 ? s.substring(0, 500) : s;
    }
}
