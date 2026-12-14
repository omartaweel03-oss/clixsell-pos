package com.clixsell.pos.common;

import org.springframework.boot.context.event.ApplicationReadyEvent;
import org.springframework.context.event.EventListener;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * GET /api/health (no login): whether THIS local backend and its database answer (Offline & Sync M1).
 * It says nothing about the internet or any cloud — there is no cloud synchronisation yet — and it
 * reveals no data, path or version: only {"status":"UP"} (200), {"status":"STARTING"} (503) or
 * {"status":"DOWN"} (503).
 *
 * <p>STARTING: the web server already accepts requests while the start-up tasks (application runners,
 * e.g. the System Admin check) are still running. Only once the application is READY does health say
 * UP, so the desktop app, setup and the updater never treat a half-started server as ready (real
 * Windows test 2026-12-14: the first sign-in right after the server came up failed with a connection
 * error).
 */
@RestController
public class HealthController {

    private final JdbcTemplate db;
    private final AtomicBoolean ready = new AtomicBoolean(false);

    public HealthController(JdbcTemplate db) {
        this.db = db;
    }

    /** Spring Boot publishes this after every start-up task has finished. */
    @EventListener(ApplicationReadyEvent.class)
    public void applicationReady() {
        ready.set(true);
    }

    @GetMapping("/api/health")
    public ResponseEntity<Map<String, String>> health() {
        if (!ready.get()) {
            return ResponseEntity.status(HttpStatus.SERVICE_UNAVAILABLE).body(Map.of("status", "STARTING"));
        }
        try {
            Integer one = db.queryForObject("SELECT 1", Integer.class);
            if (one != null && one == 1) return ResponseEntity.ok(Map.of("status", "UP"));
        } catch (RuntimeException e) {
            // the database did not answer: reported as DOWN, without details
        }
        return ResponseEntity.status(HttpStatus.SERVICE_UNAVAILABLE).body(Map.of("status", "DOWN"));
    }
}
