package com.clixsell.pos.sync;

import com.clixsell.pos.common.ValidationException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

import java.net.URI;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * System Admin only (SecurityConfig): where the central server is, which registered key id this store server uses,
 * and whether synchronization is on. The private key itself is never sent here: only the key FILE path, set in the
 * server's configuration (clixsell.sync.private-key-file), is used.
 */
@RestController
public class SyncConfigController {

    public record ConfigRequest(String centralUrl, String keyId, Boolean enabled) {
    }

    private final JdbcTemplate db;
    private final SyncUploader uploader;

    public SyncConfigController(JdbcTemplate db, SyncUploader uploader) {
        this.db = db;
        this.uploader = uploader;
    }

    @PutMapping("/api/sync/config")
    public Map<String, Object> configure(@RequestBody ConfigRequest r) {
        Map<String, String> errors = new LinkedHashMap<>();
        String url = r.centralUrl() == null ? null : r.centralUrl().trim();
        if (url != null && !url.isEmpty()) {
            try {
                URI u = URI.create(url);
                if (!("https".equals(u.getScheme()) || "http".equals(u.getScheme())) || u.getHost() == null || url.length() > 300
                        || u.getUserInfo() != null || u.getQuery() != null) {
                    errors.put("centralUrl", "Use http(s)://host[:port] without user, password or query");
                }
            } catch (Exception e) {
                errors.put("centralUrl", "Not a valid address");
            }
        }
        String keyId = r.keyId() == null ? null : r.keyId().trim();
        if (keyId != null && !keyId.isEmpty() && !keyId.matches("^[A-Za-z0-9._-]{8,64}$")) {
            errors.put("keyId", "8–64 letters, digits, dot, dash or underscore");
        }
        boolean enable = Boolean.TRUE.equals(r.enabled());
        if (enable && (url == null || url.isEmpty())) errors.put("centralUrl", "Required to enable synchronization");
        if (enable && (keyId == null || keyId.isEmpty())) errors.put("keyId", "Required to enable synchronization");
        if (enable && !uploader.keyFileConfigured()) {
            errors.put("enabled", "The server has no usable key file (clixsell.sync.private-key-file)");
        }
        if (!errors.isEmpty()) throw new ValidationException(errors);
        db.update("UPDATE sync_installation SET central_url = ?, active_key_id = ?, enabled = ? WHERE id = 1",
                url == null || url.isEmpty() ? null : url, keyId == null || keyId.isEmpty() ? null : keyId, enable ? 1 : 0);
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("centralUrl", url);
        out.put("keyId", keyId);
        out.put("enabled", enable);
        return out;
    }

    /** One attempt now (ignores the backoff); answers the outcome. */
    @PostMapping("/api/sync/run")
    public Map<String, Object> runNow() {
        return Map.of("outcome", uploader.runOnce(true).name());
    }
}
