package com.clixsell.updater;

import java.io.InputStream;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.List;
import java.util.Map;

/** The store server: health, the update gate, and (for cashier computers) its release build. Every doubt = "no". */
public interface ServerProbe {

    record Readiness(boolean safe, String detail) {
    }

    boolean healthy();

    /**
     * Atomically checks that the store is idle and, if so, makes the server refuse every NEW write for {@code lease}
     * (POST /api/system/update-gate). safe=true means the gate is closed and the server may be stopped now.
     */
    Readiness closeGate(Duration lease);

    /** Lets writes through again (the updater decided not to stop the server after all). Best effort. */
    void openGate();

    final class Http implements ServerProbe {
        private static final HttpClient HTTP = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5))
                .proxy(java.net.ProxySelector.of(null)).build();   // the local server: never through a proxy
        private final URI base;
        private final Path tokenFile;

        /**
         * @param base      e.g. http://127.0.0.1:8080/ (the gate answers only this computer)
         * @param tokenFile ProgramData\ClixSell\data/update-gate.token, written by the server at start-up
         */
        public Http(URI base, Path tokenFile) {
            this.base = base;
            this.tokenFile = tokenFile;
        }

        @Override
        public boolean healthy() {
            Map<String, Object> r = send(HttpRequest.newBuilder(base.resolve("api/health")).GET(), null);
            return r != null && "UP".equals(r.get("status"));
        }

        @Override
        public Readiness closeGate(Duration lease) {
            String token;
            try {
                token = Files.readString(tokenFile, StandardCharsets.US_ASCII).trim();
            } catch (Exception e) {
                return new Readiness(false, "the server's update gate is not available (" + e.getClass().getSimpleName() + ")");
            }
            int[] status = new int[1];
            Map<String, Object> r = send(HttpRequest.newBuilder(base.resolve("api/system/update-gate")).header("X-ClixSell-Update-Token", token)
                    .header("Content-Type", "application/json")
                    .POST(HttpRequest.BodyPublishers.ofString("{\"action\":\"close\",\"leaseSeconds\":" + lease.toSeconds() + "}")), status);
            if (r != null && status[0] == 200 && Boolean.TRUE.equals(r.get("closed"))) return new Readiness(true, "update gate closed");
            Object reasons = r == null ? null : r.get("reasons");
            return new Readiness(false, "not safe now: " + (reasons instanceof List ? reasons : "the server refused (HTTP " + status[0] + ")"));
        }

        @Override
        public void openGate() {
            try {
                String token = Files.readString(tokenFile, StandardCharsets.US_ASCII).trim();
                send(HttpRequest.newBuilder(base.resolve("api/system/update-gate")).header("X-ClixSell-Update-Token", token)
                        .header("Content-Type", "application/json").POST(HttpRequest.BodyPublishers.ofString("{\"action\":\"open\"}")), null);
            } catch (Exception ignored) {
                // the lease ends by itself; stopping the server also opens it
            }
        }

        /** Cashier computers: the release build of the store server at {@code serverApi} (http://host:port/api), or null. */
        public static Integer serverBuild(URI serverApi) {
            String s = serverApi.toString();
            Map<String, Object> r = send(HttpRequest.newBuilder(URI.create(s.endsWith("/") ? s : s + "/").resolve("system/compatibility")).GET(), null);
            if (r == null || !"ClixSell POS".equals(r.get("product"))) return null;
            return r.get("build") instanceof Long b && b > 0 && b < Integer.MAX_VALUE ? b.intValue() : null;
        }

        private static Map<String, Object> send(HttpRequest.Builder b, int[] status) {
            try {
                HttpResponse<InputStream> resp = HTTP.send(b.timeout(Duration.ofSeconds(15)).build(), HttpResponse.BodyHandlers.ofInputStream());
                if (status != null) status[0] = resp.statusCode();
                try (InputStream in = resp.body()) {
                    byte[] body = in.readNBytes(65536);
                    if (resp.statusCode() != 200 && resp.statusCode() != 409) return null;
                    return Json.parseObject(new String(body, StandardCharsets.UTF_8));
                }
            } catch (Exception e) {
                if (e instanceof InterruptedException) Thread.currentThread().interrupt();
                return null;
            }
        }
    }
}
