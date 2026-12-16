package com.clixsell.pos.system;

import jakarta.servlet.http.HttpServletRequest;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.Authentication;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;
import tools.jackson.databind.json.JsonMapper;

import java.io.File;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.regex.Pattern;

/**
 * The automatic update as the desktop app shows it (store server computer).
 *
 * <ul>
 *   <li>{@code GET /api/system/update-status} (System Admin, Store Admin): the release this server runs (its own
 *       release.json), what the installer/updater recorded (install-state.json: previous version, when and by whom it
 *       was updated, a server hold) and the LAST REAL report of the ClixSellUpdater service. Nothing is invented: no
 *       report yet = {@code updater: null}.</li>
 *   <li>{@code POST /api/system/update-status/check} and {@code /postpone} {@code {"hours":1..72}} and {@code /resume}
 *       (System Admin, Store Admin): requests the updater picks up within ~30 s. "Check now" does NOT bypass any
 *       check: the signed manifest, anti-downgrade, the update gate (no open shift, no sale in progress, quiet period)
 *       and the backup all apply as always. A postponement only delays; it is kept in memory (a server restart ends it).</li>
 *   <li>{@code POST /api/system/update-status/report}: only the updater on THIS computer (loopback + the same per-start
 *       token file as the update gate; others get 404/403). Strictly validated, display only.</li>
 * </ul>
 * <p>No secrets, keys, tokens, feed addresses or file paths are returned. Update sources and trust can NOT be changed
 * here (they live in the administrators-only config folder).</p>
 */
@RestController
public class UpdateStatusController {

    private static final Logger log = LoggerFactory.getLogger(UpdateStatusController.class);

    static final Set<String> STATES = Set.of("IDLE", "DISABLED", "CHECKING", "UP_TO_DATE", "AVAILABLE", "DOWNLOADING", "VERIFYING",
            "WAITING_FOR_SAFE_TIME", "POSTPONED", "INSTALLING", "INSTALLED", "ROLLED_BACK", "ABORTED", "REJECTED", "NEEDS_ATTENTION",
            "BUSY", "ERROR", "REPAIRED", "RESOLVED");
    private static final Set<String> FIELDS = Set.of("state", "detail", "fromVersionDir", "toVersion", "toBuild", "toVersionDir",
            "downloadedBytes", "totalBytes", "nextCheckAt", "environment", "enabled", "updaterVersion", "at");
    private static final Pattern VERSION_DIR = Pattern.compile("^\\d+\\.\\d+\\.\\d+-[0-9a-f]{7}$");
    private static final Pattern VERSION = Pattern.compile("^\\d+\\.\\d+\\.\\d+$");
    static final int MAX_POSTPONE_HOURS = 72;
    /** The updater reports at least every 30 s while it runs; older than this = "not reporting". */
    static final Duration LIVE = Duration.ofSeconds(120);

    private final UpdateGateController gate;
    private final Map<String, Object> release;
    private final Path installState;

    private volatile Map<String, Object> lastReport;
    private volatile Instant lastReportAt;
    private volatile Instant checkRequestedAt;
    private volatile String checkRequestedBy;
    private volatile Instant postponedUntil;
    private volatile String postponedBy;

    public UpdateStatusController(UpdateGateController gate,
                                  @Value("${clixsell.release-info-file:}") String releaseInfoFile,
                                  @Value("${clixsell.update.install-state-file:}") String installStateFile) {
        this.gate = gate;
        this.release = readRelease(releaseInfoFile.isBlank() ? CompatibilityController.defaultReleaseInfo() : new File(releaseInfoFile));
        this.installState = installStateFile.isBlank() ? null : Path.of(installStateFile);
    }

    /** version, build, sourceCommit, schema of the running release; empty when run from sources (development). */
    static Map<String, Object> readRelease(File releaseJson) {
        Map<String, Object> out = new LinkedHashMap<>();
        try {
            if (releaseJson == null || !releaseJson.isFile() || releaseJson.length() > 1_000_000) return out;
            Map<?, ?> m = JsonMapper.builder().build().readValue(releaseJson, Map.class);
            if (m.get("version") instanceof String v && VERSION.matcher(v).matches()) out.put("version", v);
            if (m.get("build") instanceof Number b && b.intValue() > 0) out.put("build", b.intValue());
            if (m.get("sourceCommit") instanceof String c && c.matches("^[0-9a-f]{7,40}$")) out.put("sourceCommit", c);
            if (m.get("schemaLatest") instanceof String s && s.matches("^V\\d+$")) out.put("schema", s);
            if (m.get("channel") instanceof String ch && ch.matches("^[a-z-]{1,30}$")) out.put("channel", ch);
            if (out.get("version") != null && out.get("sourceCommit") instanceof String c) {
                out.put("versionDir", out.get("version") + "-" + c.substring(0, 7));
            }
        } catch (Exception e) {
            out.clear();
        }
        return out;
    }

    /** Tests only (one controller per cached test context). */
    void resetForTests() {
        lastReport = null;
        lastReportAt = null;
        checkRequestedAt = null;
        checkRequestedBy = null;
        postponedUntil = null;
        postponedBy = null;
    }

    @GetMapping("/api/system/update-status")
    public Map<String, Object> status() {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("running", release.isEmpty() ? null : release);
        out.put("installation", installation());
        Map<String, Object> r = lastReport;
        Instant at = lastReportAt;
        if (r != null && at != null) {
            Map<String, Object> u = new LinkedHashMap<>(r);
            long age = Math.max(0, Duration.between(at, Instant.now()).toSeconds());
            u.put("receivedAt", at.toString());
            u.put("ageSeconds", age);
            u.put("live", age <= LIVE.toSeconds());
            out.put("updater", u);
        } else {
            out.put("updater", null);
        }
        out.put("requests", requests(true));
        return out;
    }

    private Map<String, Object> installation() {
        if (installState == null) return null;
        try {
            if (!Files.isRegularFile(installState) || Files.size(installState) > 1_000_000) return null;
            Map<?, ?> m = JsonMapper.builder().build().readValue(Files.readString(installState), Map.class);
            Map<String, Object> out = new LinkedHashMap<>();
            for (String k : new String[] {"mode", "version", "versionDir", "previousVersionDir", "updatedAt", "updatedBy", "installedAt"}) {
                if (m.get(k) instanceof String s && s.length() <= 100) out.put(k, s);
            }
            if (m.get("build") instanceof Number b) out.put("build", b.intValue());
            if (m.get("schema") instanceof Number s) out.put("schema", s.intValue());
            out.put("serverHold", m.get("serverHold") instanceof Map);
            return out;
        } catch (Exception e) {
            return null;
        }
    }

    private Map<String, Object> requests(boolean withWho) {
        Map<String, Object> q = new LinkedHashMap<>();
        Instant until = postponedUntil;
        if (until != null && !until.isAfter(Instant.now())) until = null;
        q.put("checkRequestedAt", checkRequestedAt == null ? null : checkRequestedAt.toString());
        q.put("postponedUntil", until == null ? null : until.toString());
        if (withWho) {
            q.put("checkRequestedBy", checkRequestedAt == null ? null : checkRequestedBy);
            q.put("postponedBy", until == null ? null : postponedBy);
        }
        return q;
    }

    @PostMapping("/api/system/update-status/check")
    public ResponseEntity<Map<String, Object>> checkNow(Authentication auth) {
        checkRequestedAt = Instant.now();
        checkRequestedBy = who(auth);
        postponedUntil = null;            // an explicit "check now" ends a postponement
        log.info("update check requested in the app by {}", checkRequestedBy);
        return ResponseEntity.accepted().body(requests(true));
    }

    @PostMapping("/api/system/update-status/postpone")
    public ResponseEntity<Map<String, Object>> postpone(Authentication auth, @RequestBody(required = false) Map<String, Object> body) {
        Object h = body == null ? null : body.get("hours");
        if (!(h instanceof Integer || h instanceof Long) || ((Number) h).longValue() < 1 || ((Number) h).longValue() > MAX_POSTPONE_HOURS) {
            Map<String, Object> err = new LinkedHashMap<>();
            err.put("status", 400);
            err.put("code", "INVALID_POSTPONE");
            err.put("message", "hours must be a whole number from 1 to " + MAX_POSTPONE_HOURS);
            return ResponseEntity.badRequest().body(err);
        }
        postponedUntil = Instant.now().plus(Duration.ofHours(((Number) h).longValue()));
        postponedBy = who(auth);
        log.info("automatic updates postponed until {} by {}", postponedUntil, postponedBy);
        return ResponseEntity.ok(requests(true));
    }

    @PostMapping("/api/system/update-status/resume")
    public Map<String, Object> resume(Authentication auth) {
        if (postponedUntil != null) log.info("automatic update postponement ended by {}", who(auth));
        postponedUntil = null;
        return requests(true);
    }

    @PostMapping("/api/system/update-status/report")
    public ResponseEntity<Map<String, Object>> report(HttpServletRequest request,
                                                      @RequestHeader(value = "X-ClixSell-Update-Token", required = false) String given,
                                                      @RequestBody(required = false) Map<String, Object> body) {
        if (!gate.enabled() || !UpdateReadinessController.isLoopback(request.getRemoteAddr())) return ResponseEntity.notFound().build();
        if (!gate.tokenMatches(given)) return ResponseEntity.status(403).build();
        Map<String, Object> clean = validate(body);
        if (clean == null) return ResponseEntity.badRequest().build();
        Map<String, Object> prev = lastReport;
        lastReport = clean;
        lastReportAt = Instant.now();
        if (prev == null || !String.valueOf(prev.get("state")).equals(clean.get("state"))) {
            log.info("updater: {} {}", clean.get("state"), clean.getOrDefault("detail", ""));
        }
        return ResponseEntity.ok(requests(false));
    }

    /** The report with only known fields of the right type and size, or null (rejected). */
    static Map<String, Object> validate(Map<String, Object> body) {
        if (body == null || !FIELDS.containsAll(body.keySet())) return null;
        Map<String, Object> out = new LinkedHashMap<>();
        if (!(body.get("state") instanceof String s) || !STATES.contains(s)) return null;
        out.put("state", s);
        if (!text(body, out, "detail", 300) || !text(body, out, "environment", 20) || !text(body, out, "toVersion", 20)
                || !text(body, out, "at", 40) || !text(body, out, "nextCheckAt", 40)) return null;
        for (String k : new String[] {"fromVersionDir", "toVersionDir"}) {
            Object v = body.get(k);
            if (v == null) continue;
            if (!(v instanceof String d) || !VERSION_DIR.matcher(d).matches()) return null;
            out.put(k, d);
        }
        if (out.get("toVersion") instanceof String v && !VERSION.matcher(v).matches()) return null;
        if (out.get("environment") instanceof String e && !e.equals("test") && !e.equals("production")) return null;
        for (String k : new String[] {"toBuild", "downloadedBytes", "totalBytes", "updaterVersion"}) {
            Object v = body.get(k);
            if (v == null) continue;
            if (!(v instanceof Integer || v instanceof Long) || ((Number) v).longValue() < 0) return null;
            out.put(k, ((Number) v).longValue());
        }
        if (out.get("downloadedBytes") instanceof Long d && out.get("totalBytes") instanceof Long t && d > t) return null;
        Object en = body.get("enabled");
        if (en != null) {
            if (!(en instanceof Boolean)) return null;
            out.put("enabled", en);
        }
        return out;
    }

    private static boolean text(Map<String, Object> in, Map<String, Object> out, String key, int max) {
        Object v = in.get(key);
        if (v == null) return true;
        if (!(v instanceof String s) || s.length() > max || s.chars().anyMatch(c -> c < 0x20)) return false;
        out.put(key, s);
        return true;
    }

    private static String who(Authentication auth) {
        if (auth == null) return "unknown";
        return auth.getPrincipal() instanceof com.clixsell.pos.auth.CurrentUser u ? u.username() : "unknown";
    }
}
