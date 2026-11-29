package com.clixsell.pos.sync;

import com.clixsell.pos.auth.CurrentUser;
import com.clixsell.pos.user.Role;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * GET /api/sync/status (Store Admin: own store's events + the installation's state; System Admin: every store).
 * Says only what is true: "configured" is false until a central server and key are set up (Phase 3); "synced" is
 * true only when no event is pending, sent-unacknowledged or quarantined. Head-of-line blocking is visible: the
 * blocking event's id and whether it belongs to the caller's own store — never another store's data.
 */
@RestController
public class SyncStatusController {

    private final JdbcTemplate db;
    private final SyncUploader uploader;

    public SyncStatusController(JdbcTemplate db, SyncUploader uploader) {
        this.db = db;
        this.uploader = uploader;
    }

    @GetMapping("/api/sync/status")
    public Map<String, Object> status(@AuthenticationPrincipal CurrentUser user) {
        boolean all = user.role() == Role.SYSTEM_ADMIN;
        Long store = all ? null : user.requireStoreId();
        Map<String, Object> inst = db.queryForMap("SELECT installation_id, epoch, enabled, central_url, active_key_id, baseline_at, "
                + "baseline_last_outbox_id FROM sync_installation WHERE id = 1");
        Map<String, Object> st = db.queryForMap("SELECT last_acked_outbox_id, last_success_at, last_attempt_at, last_error_code, "
                + "consecutive_failures, blocked_outbox_id FROM sync_state WHERE id = 1");
        String where = all ? "" : " WHERE store_id = " + store;
        Map<String, Object> counts = new LinkedHashMap<>();
        for (String s : new String[]{"PENDING", "SENT", "ACKED", "QUARANTINED"}) {
            counts.put(s.toLowerCase(), db.queryForObject("SELECT COUNT(*) FROM sync_outbox" + (all ? " WHERE" : where + " AND")
                    + " status = ?", Long.class, s));
        }
        long unresolved = (Long) counts.get("pending") + (Long) counts.get("sent") + (Long) counts.get("quarantined");
        Map<String, Object> out = new LinkedHashMap<>();
        boolean configured = ((Number) inst.get("enabled")).intValue() == 1 && inst.get("central_url") != null && inst.get("active_key_id") != null;
        out.put("configured", configured);
        out.put("keyFileConfigured", uploader.keyFileConfigured());
        out.put("synced", configured && unresolved == 0);
        out.put("installationId", inst.get("installation_id"));
        out.put("epoch", inst.get("epoch"));
        out.put("baselineAt", inst.get("baseline_at"));
        out.put("events", counts);
        out.put("lastAckedOutboxId", st.get("last_acked_outbox_id"));
        out.put("lastSuccessAt", st.get("last_success_at"));
        out.put("lastAttemptAt", st.get("last_attempt_at"));
        out.put("lastErrorCode", st.get("last_error_code"));
        out.put("consecutiveFailures", st.get("consecutive_failures"));
        Object blocked = st.get("blocked_outbox_id");
        if (blocked != null) {
            Long owner = db.queryForObject("SELECT store_id FROM sync_outbox WHERE outbox_id = ?", Long.class, blocked);
            Map<String, Object> b = new LinkedHashMap<>();
            b.put("outboxId", blocked);
            b.put("ownStore", all || (owner != null && owner.equals(store)));
            out.put("blockedAt", b);
        } else {
            out.put("blockedAt", null);
        }
        return out;
    }
}
