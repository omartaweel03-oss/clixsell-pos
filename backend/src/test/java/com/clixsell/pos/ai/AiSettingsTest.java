package com.clixsell.pos.ai;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

import static org.assertj.core.api.Assertions.assertThat;

/** Configuration only: placeholder values, nothing is sent anywhere. */
class AiSettingsTest {

    static AiSettings of(String key, String file, String model) {
        return new AiSettings(true, key, file, model, "gemini-3.1-flash-lite",
                "https://generativelanguage.googleapis.com/v1beta/", 999, 1, 6, 30, 300);
    }

    @Test
    void keyFileIsReadTrimmedAndWithoutANotepadBom(@TempDir Path dir) throws Exception {
        Path f = dir.resolve("gemini-api-key.txt");
        Files.writeString(f, "﻿  placeholder-value-123 \r\n", StandardCharsets.UTF_8);
        AiSettings s = of("", f.toString(), null);
        assertThat(s.configured()).isTrue();
        assertThat(s.apiKey()).isEqualTo("placeholder-value-123");
        assertThat(s.toString()).doesNotContain("placeholder-value-123");
    }

    @Test
    void missingOrEmptyKeyFileMeansNotConfiguredAndNeverFailsStartup(@TempDir Path dir) throws Exception {
        assertThat(of("", dir.resolve("nope.txt").toString(), null).configured()).isFalse();
        Path empty = dir.resolve("empty.txt");
        Files.writeString(empty, "  \n");
        assertThat(of("", empty.toString(), null).configured()).isFalse();
        assertThat(of(null, null, null).configured()).isFalse();
    }

    @Test
    void unsafeModelNamesAndOutOfRangeLimitsAreCorrected() {
        AiSettings s = of("x", "", "../evil?model");
        assertThat(s.model()).isEqualTo("gemini-3.5-flash-lite");
        assertThat(s.timeout().getSeconds()).isEqualTo(60);
        assertThat(s.maxImageBytes()).isEqualTo(100_000);
        assertThat(s.endpoint()).doesNotEndWith("/");
    }
}
