package com.clixsell.central.ingest;

import com.clixsell.central.security.Signatures;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.regex.Pattern;

/**
 * Applies one installation's events in chain order (PLAN §3, approval A11 SHARED: one stream and one position for all
 * the stores of an installation). Each event in its own transaction, the installation row locked FOR UPDATE.
 * <ol type="a">
 *   <li>prev_outbox_id == last applied: checked and applied; the position moves to its outbox_id.</li>
 *   <li>outbox_id &lt;= last applied: already here. Same event id and hash: DUPLICATE (nothing applied twice).
 *       Anything else: QUARANTINED for review, the accepted record unchanged.</li>
 *   <li>prev_outbox_id != last applied (a gap): STOP. The position is returned so the store resends from there.</li>
 *   <li>a store the installation is not registered for, or a payload naming another store: STOP (no skip).</li>
 *   <li>a new event conflicting with an existing financial record (same store, type and record, another event):
 *       STOP — not applied, not acknowledged, the position does not move.</li>
 *   <li>a malformed event or a payload whose hash does not match: STOP; the store keeps the event.</li>
 * </ol>
 * A STOP is recorded on the installation (code, outbox id, time) and stays visible until that event is applied:
 * the head-of-line block is intended (financial events are never skipped) and audited.
 */
@Service
public class IngestService {

    public static final Set<String> ONCE = Set.of("SALE_COMPLETED", "SALE_CANCELED", "RETURN_RECORDED",
            "MOVEMENT_RECORDED", "SHIFT_OPENED", "SHIFT_CLOSED", "CHEQUE_RECORDED", "CHEQUE_STATUS",
            "CHEQUE_REFUND_CREATED", "CHEQUE_REFUND_DECIDED", "PO_EVENT", "STOCK_ADJUSTED");
    public static final Set<String> SNAPSHOT = Set.of("STORE_SETTINGS", "SUPPLIER_UPSERT", "PRODUCT_UPSERT",
            "PRODUCT_DELETED", "PACKAGE_UPSERT", "FAVORITES_CHANGED", "DRAWER_UPSERT", "SALE_SUSPENDED", "PO_SNAPSHOT");
    static final Set<String> ENTITY_TYPES = Set.of("STORE", "SUPPLIER", "PRODUCT", "PACKAGE", "FAVORITES", "DRAWER",
            "SHIFT", "SALE", "RETURN", "MOVEMENT", "CHEQUE", "CHEQUE_EVENT", "CHEQUE_REFUND", "PURCHASE_ORDER",
            "PO_EVENT", "STOCK_ADJUSTMENT");
    private static final Pattern HEX32 = Pattern.compile("^[0-9a-f]{32}$");
    private static final Pattern HEX64 = Pattern.compile("^[0-9a-f]{64}$");
    public static final int MAX_EVENTS = 500;

    public record Event(long outboxId, long prevOutboxId, String eventId, long storeId, String entityType, long entityId,
                        String eventType, String origin, String createdAt, String payload, String payloadHash) {
    }

    public record Stop(String code, long outboxId, String detail) {
    }

    public record Result(long lastApplied, int applied, int duplicates, List<Long> quarantined, Stop stop) {
    }

    private static class Stopped extends RuntimeException {
        final Stop stop;

        Stopped(String code, long outboxId, String detail) {
            super(code);
            this.stop = new Stop(code, outboxId, detail);
        }
    }

    private enum Outcome { APPLIED, DUPLICATE, QUARANTINED }

    private final JdbcTemplate db;
    private final TransactionTemplate tx;
    private final JsonMapper json = JsonMapper.builder().build();

    public IngestService(JdbcTemplate db, PlatformTransactionManager tm) {
        this.db = db;
        this.tx = new TransactionTemplate(tm);
    }

    public Result ingest(String installationId, int epoch, List<Event> events) {
        int applied = 0, duplicates = 0;
        List<Long> quarantined = new ArrayList<>();
        Stop stop = null;
        if (events.size() > MAX_EVENTS) {
            stop = new Stop("BATCH_TOO_LARGE", events.isEmpty() ? 0 : events.get(0).outboxId(), "at most " + MAX_EVENTS);
        } else {
            Integer known = db.queryForObject("SELECT epoch FROM installations WHERE installation_id = ?", Integer.class, installationId);
            if (known == null || known != epoch) {
                stop = new Stop("EPOCH_MISMATCH", events.isEmpty() ? 0 : events.get(0).outboxId(),
                        "central expects epoch " + known + ", the store sent " + epoch);
            }
        }
        for (int i = 0; stop == null && i < events.size(); i++) {
            Event e = events.get(i);
            try {
                Outcome o = tx.execute(st -> one(installationId, epoch, e));
                switch (o) {
                    case APPLIED -> applied++;
                    case DUPLICATE -> duplicates++;
                    case QUARANTINED -> quarantined.add(e.outboxId());
                }
            } catch (Stopped s) {
                stop = s.stop;
            }
        }
        if (stop != null && !"GAP".equals(stop.code()) && !"BATCH_TOO_LARGE".equals(stop.code())) {
            Stop s = stop;
            db.update("UPDATE installations SET blocked_outbox_id = ?, blocked_code = ?, blocked_detail = ?, blocked_at = now() "
                    + "WHERE installation_id = ?", s.outboxId(), s.code(), trim(s.detail()), installationId);
        }
        db.update("UPDATE installations SET last_request_at = now() WHERE installation_id = ?", installationId);
        long last = db.queryForObject("SELECT last_applied_outbox_id FROM installations WHERE installation_id = ?", Long.class,
                installationId);
        return new Result(last, applied, duplicates, quarantined, stop);
    }

    private Outcome one(String inst, int epoch, Event e) {
        Map<String, Object> row = db.queryForMap("SELECT last_applied_outbox_id FROM installations WHERE installation_id = ? FOR UPDATE", inst);
        long last = ((Number) row.get("last_applied_outbox_id")).longValue();
        validate(e);
        if (e.outboxId() <= last) {
            List<Map<String, Object>> have = db.queryForList("SELECT event_id, payload_hash FROM ingested_events "
                    + "WHERE installation_id = ? AND outbox_id = ?", inst, e.outboxId());
            if (have.isEmpty()) throw new Stopped("INTERNAL_MISSING", e.outboxId(), "an applied position has no event");
            if (e.eventId().equals(have.get(0).get("event_id")) && e.payloadHash().equals(have.get(0).get("payload_hash"))) {
                return Outcome.DUPLICATE;
            }
            db.update("INSERT INTO quarantined_events (installation_id, outbox_id, event_id, reason, received_hash, accepted_hash, "
                            + "received_payload) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT DO NOTHING", inst, e.outboxId(), e.eventId(),
                    e.eventId().equals(have.get(0).get("event_id")) ? "CONTENT_CHANGED" : "POSITION_REUSED",
                    e.payloadHash(), have.get(0).get("payload_hash"), e.payload());
            return Outcome.QUARANTINED;
        }
        if (e.prevOutboxId() != last) {
            throw new Stopped("GAP", e.outboxId(), "expected prev " + last + ", got " + e.prevOutboxId());
        }
        Integer registered = db.queryForObject("SELECT COUNT(*) FROM installation_stores WHERE installation_id = ? AND store_id = ?",
                Integer.class, inst, e.storeId());
        if (registered == null || registered == 0) {
            throw new Stopped("STORE_NOT_REGISTERED", e.outboxId(), "store " + e.storeId() + " is not registered for this installation");
        }
        Long payloadStore = payloadStore(e);
        if (payloadStore != null && payloadStore != e.storeId()) {
            throw new Stopped("STORE_MISMATCH", e.outboxId(), "event store " + e.storeId() + ", payload store " + payloadStore);
        }
        Integer idUsed = db.queryForObject("SELECT COUNT(*) FROM ingested_events WHERE installation_id = ? AND event_id = ?",
                Integer.class, inst, e.eventId());
        if (idUsed != null && idUsed > 0) throw new Stopped("EVENT_ID_CONFLICT", e.outboxId(), "event id already used at another position");
        db.update("INSERT INTO ingested_events (installation_id, outbox_id, prev_outbox_id, event_id, store_id, entity_type, entity_id, "
                        + "event_type, origin, created_at, payload, payload_text, payload_hash, epoch) "
                        + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?::jsonb, ?, ?, ?)", inst, e.outboxId(), e.prevOutboxId(), e.eventId(),
                e.storeId(), e.entityType(), e.entityId(), e.eventType(), e.origin(), e.createdAt(), e.payload(), e.payload(),
                e.payloadHash(), epoch);
        if (ONCE.contains(e.eventType())) {
            int n = db.update("INSERT INTO financial_records (installation_id, store_id, event_type, entity_id, outbox_id, event_id, "
                            + "payload_hash, payload) VALUES (?, ?, ?, ?, ?, ?, ?, ?::jsonb) ON CONFLICT DO NOTHING", inst, e.storeId(),
                    e.eventType(), e.entityId(), e.outboxId(), e.eventId(), e.payloadHash(), e.payload());
            if (n == 0) {
                // the whole transaction (the ingested row too) is rolled back: nothing applied, position unchanged
                throw new Stopped("FINANCIAL_CONFLICT", e.outboxId(), e.eventType() + " " + e.entityId() + " of store "
                        + e.storeId() + " already recorded by another event");
            }
        } else {
            db.update("INSERT INTO entity_snapshots (installation_id, store_id, entity_type, entity_id, event_type, outbox_id, payload) "
                            + "VALUES (?, ?, ?, ?, ?, ?, ?::jsonb) ON CONFLICT (installation_id, store_id, entity_type, entity_id) DO UPDATE "
                            + "SET event_type = EXCLUDED.event_type, outbox_id = EXCLUDED.outbox_id, payload = EXCLUDED.payload, "
                            + "updated_at = now() WHERE entity_snapshots.outbox_id < EXCLUDED.outbox_id",
                    inst, e.storeId(), e.entityType(), e.entityId(), e.eventType(), e.outboxId(), e.payload());
        }
        db.update("UPDATE installations SET last_applied_outbox_id = ?, blocked_outbox_id = NULL, blocked_code = NULL, "
                + "blocked_detail = NULL, blocked_at = NULL WHERE installation_id = ?", e.outboxId(), inst);
        return Outcome.APPLIED;
    }

    private void validate(Event e) {
        String bad = null;
        if (e.outboxId() <= 0 || e.prevOutboxId() < 0 || e.prevOutboxId() >= e.outboxId()) bad = "positions";
        else if (e.eventId() == null || !HEX32.matcher(e.eventId()).matches()) bad = "event id";
        else if (e.storeId() <= 0) bad = "store id";
        else if (e.entityType() == null || !ENTITY_TYPES.contains(e.entityType())) bad = "entity type";
        else if (e.eventType() == null || !(ONCE.contains(e.eventType()) || SNAPSHOT.contains(e.eventType()))) bad = "event type";
        else if (!"BASELINE".equals(e.origin()) && !"LIVE".equals(e.origin())) bad = "origin";
        else if (e.createdAt() == null || e.createdAt().isBlank() || e.createdAt().length() > 40) bad = "created at";
        else if (e.payload() == null || e.payloadHash() == null || !HEX64.matcher(e.payloadHash()).matches()) bad = "payload missing";
        if (bad != null) throw new Stopped("INVALID_EVENT", e.outboxId(), bad);
        if (!Signatures.sha256Hex(e.payload().getBytes(StandardCharsets.UTF_8)).equals(e.payloadHash())) {
            throw new Stopped("HASH_MISMATCH", e.outboxId(), "payload does not match its hash");
        }
        try {
            if (!json.readTree(e.payload()).isObject()) throw new Stopped("INVALID_EVENT", e.outboxId(), "payload is not an object");
        } catch (Stopped s) {
            throw s;
        } catch (Exception ex) {
            throw new Stopped("INVALID_EVENT", e.outboxId(), "payload is not JSON");
        }
    }

    /** The store named inside the payload (top level, or the sale of a SALE_COMPLETED payload), if any. */
    private Long payloadStore(Event e) {
        try {
            JsonNode p = json.readTree(e.payload());
            JsonNode s = p.has("store_id") ? p.get("store_id") : p.path("sale").get("store_id");
            return s == null || s.isNull() ? null : s.asLong();
        } catch (Exception ex) {
            return null;
        }
    }

    private static String trim(String s) {
        return s == null ? null : s.length() > 500 ? s.substring(0, 500) : s;
    }
}
