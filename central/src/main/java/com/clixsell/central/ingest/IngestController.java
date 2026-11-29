package com.clixsell.central.ingest;

import com.clixsell.central.security.RequestVerifier;
import com.clixsell.central.security.Signatures;
import jakarta.servlet.http.HttpServletRequest;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;

/**
 * POST /api/sync/v1/events — a signed batch from one installation (an empty batch just asks for the position).
 * Logs and the audit table hold only: request id, installation, key id, result, error code and the outbox range;
 * never payloads, keys, signatures or the authentication headers.
 */
@RestController
public class IngestController {

    private static final Logger log = LoggerFactory.getLogger(IngestController.class);
    static final int MAX_BODY = 4 * 1024 * 1024;

    private final RequestVerifier verifier;
    private final IngestService ingest;
    private final JdbcTemplate db;
    private final JsonMapper json = JsonMapper.builder().build();

    public IngestController(RequestVerifier verifier, IngestService ingest, JdbcTemplate db) {
        this.verifier = verifier;
        this.ingest = ingest;
        this.db = db;
    }

    @GetMapping("/api/health")
    public Map<String, String> health() {
        return Map.of("status", "UP");
    }

    @PostMapping("/api/sync/v1/events")
    public ResponseEntity<Map<String, Object>> events(HttpServletRequest request, @RequestBody(required = false) byte[] body) {
        String requestId = UUID.randomUUID().toString();
        byte[] bytes = body == null ? new byte[0] : body;
        if (bytes.length > MAX_BODY) return refuse(413, requestId, null, null, "BODY_TOO_LARGE");
        Map<String, String> h = new LinkedHashMap<>();
        for (String n : List.of(Signatures.H_INSTALLATION, Signatures.H_KEY_ID, Signatures.H_TIMESTAMP, Signatures.H_NONCE,
                Signatures.H_SIGNATURE)) {
            if (request.getHeader(n) != null) h.put(n, request.getHeader(n));
        }
        RequestVerifier.Caller caller;
        try {
            caller = verifier.verify(request.getMethod(), request.getRequestURI(), h, bytes);
        } catch (RequestVerifier.Refused r) {
            String inst = h.get(Signatures.H_INSTALLATION);
            return refuse(401, requestId, inst != null && inst.matches("^[0-9a-f]{32}$") ? inst : null, null, r.code);
        }
        List<IngestService.Event> events = new ArrayList<>();
        int epoch;
        try {
            JsonNode root = json.readTree(bytes);
            if (!caller.installationId().equals(root.path("installationId").asString())) {
                return refuse(400, requestId, caller.installationId(), caller.keyId(), "INSTALLATION_MISMATCH");
            }
            epoch = root.path("epoch").asInt(0);
            for (JsonNode e : root.path("events")) {
                events.add(new IngestService.Event(e.path("outboxId").asLong(0), e.path("prevOutboxId").asLong(-1),
                        text(e, "eventId"), e.path("storeId").asLong(0), text(e, "entityType"), e.path("entityId").asLong(0),
                        text(e, "eventType"), text(e, "origin"), text(e, "createdAt"), text(e, "payload"), text(e, "payloadHash")));
            }
        } catch (Exception ex) {
            return refuse(400, requestId, caller.installationId(), caller.keyId(), "MALFORMED_BODY");
        }
        IngestService.Result r = ingest.ingest(caller.installationId(), epoch, events);
        Long first = events.isEmpty() ? null : events.get(0).outboxId(), lastSent = events.isEmpty() ? null : events.get(events.size() - 1).outboxId();
        String result = r.stop() == null ? (r.quarantined().isEmpty() ? "OK" : "QUARANTINE") : "STOPPED";
        db.update("INSERT INTO ingest_audit (request_id, installation_id, key_id, result, error_code, first_outbox_id, last_outbox_id, "
                        + "applied, duplicates, quarantined) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", requestId, caller.installationId(),
                caller.keyId(), result, r.stop() == null ? null : r.stop().code(), first, lastSent, r.applied(), r.duplicates(),
                r.quarantined().size());
        log.info("ingest request={} installation={} key={} result={} code={} range={}..{} applied={} duplicates={} quarantined={} lastApplied={}",
                requestId, caller.installationId(), caller.keyId(), result, r.stop() == null ? "-" : r.stop().code(), first, lastSent,
                r.applied(), r.duplicates(), r.quarantined().size(), r.lastApplied());
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("requestId", requestId);
        out.put("lastApplied", r.lastApplied());
        out.put("applied", r.applied());
        out.put("duplicates", r.duplicates());
        out.put("quarantined", r.quarantined());
        if (r.stop() != null) {
            Map<String, Object> s = new LinkedHashMap<>();
            s.put("code", r.stop().code());
            s.put("outboxId", r.stop().outboxId());
            s.put("detail", r.stop().detail());
            out.put("stop", s);
        } else {
            out.put("stop", null);
        }
        return ResponseEntity.ok(out);
    }

    private static String text(JsonNode n, String field) {
        JsonNode v = n.get(field);
        return v == null || v.isNull() ? null : v.asString();
    }

    private ResponseEntity<Map<String, Object>> refuse(int status, String requestId, String inst, String keyId, String code) {
        db.update("INSERT INTO ingest_audit (request_id, installation_id, key_id, result, error_code) VALUES (?, ?, ?, 'REFUSED', ?)",
                requestId, inst, keyId, code);
        log.warn("ingest request={} installation={} key={} result=REFUSED code={}", requestId, inst, keyId, code);
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("requestId", requestId);
        out.put("error", code);
        return ResponseEntity.status(status).body(out);
    }
}
