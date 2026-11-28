package com.clixsell.pos.common;

import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

import java.util.Map;

/**
 * GET /api/health (no login): whether THIS local backend and its database answer (Offline & Sync M1).
 * It says nothing about the internet or any cloud — there is no cloud synchronisation yet — and it
 * reveals no data, path or version: only {"status":"UP"} (200) or {"status":"DOWN"} (503).
 */
@RestController
public class HealthController {

    private final JdbcTemplate db;

    public HealthController(JdbcTemplate db) {
        this.db = db;
    }

    @GetMapping("/api/health")
    public ResponseEntity<Map<String, String>> health() {
        try {
            Integer one = db.queryForObject("SELECT 1", Integer.class);
            if (one != null && one == 1) return ResponseEntity.ok(Map.of("status", "UP"));
        } catch (RuntimeException e) {
            // the database did not answer: reported as DOWN, without details
        }
        return ResponseEntity.status(HttpStatus.SERVICE_UNAVAILABLE).body(Map.of("status", "DOWN"));
    }
}
