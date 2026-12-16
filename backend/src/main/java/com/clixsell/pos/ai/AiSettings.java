package com.clixsell.pos.ai;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;

/**
 * Server-side AI configuration. The Gemini API key lives ONLY here, on the store server: from the environment
 * variable {@code CLIXSELL_GEMINI_API_KEY} or from a file named by {@code CLIXSELL_GEMINI_API_KEY_FILE}
 * (readable by the service account only). It is never sent to a client, never logged and never returned by any
 * endpoint. Without a key the AI feature reports "not configured" and everything else works as before.
 */
@Component
public class AiSettings {

    private final boolean enabled;
    private final String apiKey;
    private final String model;
    private final String fallbackModel;
    private final String endpoint;
    private final Duration timeout;
    private final int maxImageBytes;
    private final int userPerMinute;
    private final int storePerMinute;
    private final int storePerDay;

    public AiSettings(@Value("${clixsell.ai.enabled:true}") boolean enabled,
                      @Value("${clixsell.ai.gemini.api-key:}") String apiKey,
                      @Value("${clixsell.ai.gemini.api-key-file:}") String apiKeyFile,
                      @Value("${clixsell.ai.model:gemini-3.5-flash-lite}") String model,
                      @Value("${clixsell.ai.fallback-model:gemini-3.1-flash-lite}") String fallbackModel,
                      @Value("${clixsell.ai.gemini.endpoint:https://generativelanguage.googleapis.com/v1beta}") String endpoint,
                      @Value("${clixsell.ai.timeout-seconds:15}") int timeoutSeconds,
                      @Value("${clixsell.ai.max-image-bytes:2000000}") int maxImageBytes,
                      @Value("${clixsell.ai.limit.user-per-minute:6}") int userPerMinute,
                      @Value("${clixsell.ai.limit.store-per-minute:30}") int storePerMinute,
                      @Value("${clixsell.ai.limit.store-per-day:300}") int storePerDay) {
        this.enabled = enabled;
        this.apiKey = resolveKey(apiKey, apiKeyFile);
        this.model = safeModel(model, "gemini-3.5-flash-lite");
        this.fallbackModel = fallbackModel == null || fallbackModel.isBlank() ? null : safeModel(fallbackModel, null);
        this.endpoint = endpoint.endsWith("/") ? endpoint.substring(0, endpoint.length() - 1) : endpoint;
        this.timeout = Duration.ofSeconds(Math.max(3, Math.min(timeoutSeconds, 60)));
        this.maxImageBytes = Math.max(100_000, Math.min(maxImageBytes, 4_000_000));
        this.userPerMinute = Math.max(1, userPerMinute);
        this.storePerMinute = Math.max(1, storePerMinute);
        this.storePerDay = Math.max(1, storePerDay);
    }

    private static String resolveKey(String key, String file) {
        if (key != null && !key.isBlank()) return key.trim();
        if (file != null && !file.isBlank()) {
            try {
                String k = Files.readString(Path.of(file.trim()), StandardCharsets.UTF_8).replace("\uFEFF", "").trim(); // Notepad may add a BOM
                return k.isEmpty() ? null : k;
            } catch (IOException | RuntimeException e) {
                return null; // reported as "not configured"; the path and the reason are not logged with a key
            }
        }
        return null;
    }

    /** Model names are configuration, but only plain identifiers are accepted (they become part of a URL). */
    static String safeModel(String m, String fallback) {
        if (m != null && m.trim().matches("[A-Za-z0-9._-]{1,80}")) return m.trim();
        return fallback;
    }

    public boolean enabled() { return enabled; }
    public boolean configured() { return apiKey != null && !apiKey.isBlank(); }
    String apiKey() { return apiKey; }
    public String model() { return model; }
    public String fallbackModel() { return fallbackModel; }
    public String endpoint() { return endpoint; }
    public Duration timeout() { return timeout; }
    public int maxImageBytes() { return maxImageBytes; }
    public int userPerMinute() { return userPerMinute; }
    public int storePerMinute() { return storePerMinute; }
    public int storePerDay() { return storePerDay; }

    @Override
    public String toString() { // never prints the key
        return "AiSettings{enabled=" + enabled + ", configured=" + configured() + ", model=" + model + "}";
    }
}
