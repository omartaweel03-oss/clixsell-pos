package com.clixsell.pos.system;

import jakarta.servlet.http.HttpServletRequest;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

import java.net.InetAddress;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * GET /api/system/update-readiness — for the automatic updater ON THIS COMPUTER only.
 *
 * <p>Answers only requests from the local machine (loopback); any other address gets 404, so cashier computers and
 * the store network learn nothing. No login is needed and no store data is returned: only counts and the versions
 * the updater must compare. It changes nothing.</p>
 *
 * <p>The store is reported safe to update only when ALL of these hold (fail closed otherwise):</p>
 * <ul>
 *   <li>no cash shift is OPEN in any store of this server — restarting under an open shift has not been verified as
 *       safe, so an open shift blocks updates;</li>
 *   <li>no write request (sale, return, payment, stock change, ...) is being processed;</li>
 *   <li>no write request finished during the last {@code clixsell.update.quiet-period-seconds} (default 600 s).</li>
 * </ul>
 * <p>An unfinished cart on a cashier computer lives only in that app (it is restored after a restart) and is not
 * visible here; the quiet period and the maintenance window of the updater cover it.</p>
 */
@RestController
public class UpdateReadinessController {

    private final JdbcTemplate db;
    private final WriteActivityTracker activity;
    private final long quietSeconds;

    public UpdateReadinessController(JdbcTemplate db, WriteActivityTracker activity,
                                     @Value("${clixsell.update.quiet-period-seconds:600}") long quietSeconds) {
        this.db = db;
        this.activity = activity;
        this.quietSeconds = Math.max(0, quietSeconds);
    }

    static boolean isLoopback(String address) {
        if (address == null || address.isBlank()) return false;
        try {
            // an IP literal: no name lookup happens
            return InetAddress.getByName(address).isLoopbackAddress();
        } catch (Exception e) {
            return false;
        }
    }

    @GetMapping("/api/system/update-readiness")
    public ResponseEntity<Map<String, Object>> readiness(HttpServletRequest request) {
        if (!isLoopback(request.getRemoteAddr())) return ResponseEntity.notFound().build();

        int openShifts = openShifts();
        int inFlight = activity.inFlight();
        Instant last = activity.lastFinished();
        Long secondsSinceLastWrite = last == null ? null : Duration.between(last, Instant.now()).toSeconds();

        List<String> reasons = new ArrayList<>();
        if (openShifts > 0) reasons.add("OPEN_SHIFTS");
        if (inFlight > 0) reasons.add("WRITE_IN_PROGRESS");
        if (secondsSinceLastWrite != null && secondsSinceLastWrite < quietSeconds) reasons.add("RECENT_ACTIVITY");

        Map<String, Object> body = new LinkedHashMap<>();
        body.put("safeToUpdate", reasons.isEmpty());
        body.put("reasons", reasons);
        body.put("openShifts", openShifts);
        body.put("writesInProgress", inFlight);
        body.put("secondsSinceLastWrite", secondsSinceLastWrite);
        body.put("quietPeriodSeconds", quietSeconds);
        body.put("gateClosed", activity.gateClosed());
        body.put("serverVersion", serverVersion());
        body.put("schemaVersion", schemaVersion());
        return ResponseEntity.ok(body);
    }

    int openShifts() {
        return db.queryForObject("SELECT COUNT(*) FROM cash_shifts WHERE status = 'OPEN'", Integer.class);
    }

    long quietSeconds() {
        return quietSeconds;
    }

    /** The backend's version from its JAR manifest (Implementation-Version), or "development" when run from sources. */
    static String serverVersion() {
        String v = UpdateReadinessController.class.getPackage().getImplementationVersion();
        return v == null ? "development" : v;
    }

    /** The newest successfully applied Flyway migration (e.g. 10), or null when it cannot be read. */
    Integer schemaVersion() {
        try {
            List<String> versions = db.queryForList(
                    "SELECT version FROM flyway_schema_history WHERE success = 1 AND version IS NOT NULL", String.class);
            Integer max = null;
            for (String v : versions) {
                try {
                    int n = Integer.parseInt(v.split("\\.")[0]);
                    if (max == null || n > max) max = n;
                } catch (NumberFormatException ignored) {
                    // not a numbered migration
                }
            }
            return max;
        } catch (Exception e) {
            return null;
        }
    }
}
