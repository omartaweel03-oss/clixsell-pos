package com.clixsell.updater;

import java.io.InputStream;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.List;
import java.util.Map;

/** The local store server: is it healthy, and is it safe to update now. Every doubt answers "no" (fail closed). */
public interface ServerProbe {

    record Readiness(boolean safe, String detail) {
    }

    boolean healthy();

    Readiness readiness();

    final class Http implements ServerProbe {
        private final HttpClient http = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build();
        private final URI base;

        /** @param base e.g. http://127.0.0.1:8080 (loopback: the readiness endpoint answers only this computer) */
        public Http(URI base) {
            this.base = base;
        }

        @Override
        public boolean healthy() {
            Map<String, Object> r = get("/api/health");
            return r != null && "UP".equals(r.get("status"));
        }

        @Override
        public Readiness readiness() {
            Map<String, Object> r = get("/api/system/update-readiness");
            if (r == null) return new Readiness(false, "the store server did not answer the readiness check");
            boolean safe = Boolean.TRUE.equals(r.get("safeToUpdate"));
            Object reasons = r.get("reasons");
            return new Readiness(safe, safe ? "safe" : "not safe now: " + (reasons instanceof List ? reasons : "unknown"));
        }

        private Map<String, Object> get(String path) {
            try {
                HttpResponse<InputStream> resp = http.send(HttpRequest.newBuilder(base.resolve(path)).timeout(Duration.ofSeconds(10)).build(),
                        HttpResponse.BodyHandlers.ofInputStream());
                try (InputStream in = resp.body()) {
                    byte[] b = in.readNBytes(65536);
                    if (resp.statusCode() != 200) return null;
                    return Json.parseObject(new String(b, java.nio.charset.StandardCharsets.UTF_8));
                }
            } catch (Exception e) {
                if (e instanceof InterruptedException) Thread.currentThread().interrupt();
                return null;
            }
        }
    }
}
