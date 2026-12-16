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
import java.time.Instant;
import java.util.Map;

/**
 * Tells the store server ON THIS COMPUTER what the updater is doing, so the desktop app can show the REAL update
 * state (POST /api/system/update-status/report: loopback only, the same per-start token as the update gate).
 * The answer carries the two requests a store administrator can make in the app: "check now" and "postpone".
 *
 * <p>Purely informational and best effort: a failed report (server stopped while it is being updated, older server
 * without the endpoint) changes nothing and is never retried in a loop. Reports contain no secrets, paths or store
 * data: a state, version names, byte counts and a short message.</p>
 */
public interface StatusReporter {

    /** What a store administrator asked for in the app (null = nothing asked). */
    record Requests(Instant checkRequestedAt, Instant postponedUntil) {
        public static final Requests NONE = new Requests(null, null);

        boolean postponedAt(Instant now) {
            return postponedUntil != null && postponedUntil.isAfter(now);
        }

        boolean checkRequestedAfter(Instant since) {
            return checkRequestedAt != null && (since == null || checkRequestedAt.isAfter(since));
        }
    }

    /** Never throws; {@link Requests#NONE} when the server could not be told. */
    Requests report(Map<String, Object> status);

    /** Tests, cashier computers without a local server: reports go nowhere. */
    StatusReporter NONE = s -> Requests.NONE;

    final class Http implements StatusReporter {
        private static final HttpClient HTTP = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(3))
                .proxy(java.net.ProxySelector.of(null)).build();   // the local server: never through a proxy
        private final URI base;
        private final Path tokenFile;

        public Http(URI base, Path tokenFile) {
            this.base = base;
            this.tokenFile = tokenFile;
        }

        @Override
        public Requests report(Map<String, Object> status) {
            try {
                String token = Files.readString(tokenFile, StandardCharsets.US_ASCII).trim();
                HttpRequest req = HttpRequest.newBuilder(base.resolve("api/system/update-status/report"))
                        .header("X-ClixSell-Update-Token", token).header("Content-Type", "application/json")
                        .timeout(Duration.ofSeconds(5)).POST(HttpRequest.BodyPublishers.ofString(Json.write(status))).build();
                HttpResponse<InputStream> resp = HTTP.send(req, HttpResponse.BodyHandlers.ofInputStream());
                try (InputStream in = resp.body()) {
                    byte[] body = in.readNBytes(8192);
                    if (resp.statusCode() != 200) return Requests.NONE;
                    return parse(new String(body, StandardCharsets.UTF_8));
                }
            } catch (Exception e) {
                if (e instanceof InterruptedException) Thread.currentThread().interrupt();
                return Requests.NONE;
            }
        }

        static Requests parse(String json) {
            try {
                Map<String, Object> m = Json.parseObject(json);
                return new Requests(instant(m.get("checkRequestedAt")), instant(m.get("postponedUntil")));
            } catch (RuntimeException e) {
                return Requests.NONE;
            }
        }

        private static Instant instant(Object o) {
            if (!(o instanceof String s) || s.isBlank()) return null;
            try {
                return Instant.parse(s);
            } catch (RuntimeException e) {
                return null;
            }
        }
    }
}
