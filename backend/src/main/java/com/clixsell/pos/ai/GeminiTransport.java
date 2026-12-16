package com.clixsell.pos.ai;

import org.springframework.stereotype.Component;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.HttpTimeoutException;
import java.nio.charset.StandardCharsets;
import java.time.Duration;

/**
 * The single place that talks HTTP to Gemini, so tests replace it and never reach the internet. The key goes
 * in the {@code x-goog-api-key} header (never in the URL, so it cannot end up in an access log).
 */
public interface GeminiTransport {

    record Response(int status, String body) {
    }

    Response post(URI uri, String apiKey, String jsonBody, Duration timeout) throws IOException, InterruptedException;

    /** The real transport (java.net.http, system proxy settings, HTTPS only). */
    @Component
    class Http implements GeminiTransport {
        private final HttpClient client = HttpClient.newBuilder()
                .connectTimeout(Duration.ofSeconds(5))
                .followRedirects(HttpClient.Redirect.NEVER)
                .build();

        @Override
        public Response post(URI uri, String apiKey, String jsonBody, Duration timeout)
                throws IOException, InterruptedException {
            if (!"https".equals(uri.getScheme())) throw new IOException("Gemini endpoint must use HTTPS");
            HttpRequest req = HttpRequest.newBuilder(uri)
                    .timeout(timeout)
                    .header("Content-Type", "application/json")
                    .header("x-goog-api-key", apiKey)
                    .POST(HttpRequest.BodyPublishers.ofString(jsonBody, StandardCharsets.UTF_8))
                    .build();
            try {
                HttpResponse<String> r = client.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8));
                String body = r.body();
                if (body != null && body.length() > 200_000) body = body.substring(0, 200_000);
                return new Response(r.statusCode(), body);
            } catch (HttpTimeoutException e) {
                throw new java.net.SocketTimeoutException("timeout");
            }
        }
    }
}
