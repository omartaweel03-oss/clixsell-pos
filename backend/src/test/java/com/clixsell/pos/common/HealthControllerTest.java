package com.clixsell.pos.common;

import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;

import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.verifyNoInteractions;
import static org.mockito.Mockito.when;

/**
 * Real Windows test 2026-12-14: the web server answers before the start-up tasks have finished. Health must say
 * STARTING (503) until the application is ready, UP only after that, and DOWN when the database does not answer.
 */
class HealthControllerTest {

    @Test
    void startingUntilTheApplicationIsReady_withoutTouchingTheDatabase() {
        JdbcTemplate db = mock(JdbcTemplate.class);
        HealthController health = new HealthController(db);

        var r = health.health();

        assertThat(r.getStatusCode().value()).isEqualTo(503);
        assertThat(r.getBody()).isEqualTo(Map.of("status", "STARTING"));
        verifyNoInteractions(db);
    }

    @Test
    void upOnceReady_andTheDatabaseAnswers() {
        JdbcTemplate db = mock(JdbcTemplate.class);
        when(db.queryForObject(anyString(), eq(Integer.class))).thenReturn(1);
        HealthController health = new HealthController(db);

        health.applicationReady();
        var r = health.health();

        assertThat(r.getStatusCode().value()).isEqualTo(200);
        assertThat(r.getBody()).isEqualTo(Map.of("status", "UP"));
    }

    @Test
    void downWhenReadyButTheDatabaseFails() {
        JdbcTemplate db = mock(JdbcTemplate.class);
        when(db.queryForObject(anyString(), eq(Integer.class))).thenThrow(new IllegalStateException("database is locked"));
        HealthController health = new HealthController(db);

        health.applicationReady();
        var r = health.health();

        assertThat(r.getStatusCode().value()).isEqualTo(503);
        assertThat(r.getBody()).isEqualTo(Map.of("status", "DOWN"));
    }
}
