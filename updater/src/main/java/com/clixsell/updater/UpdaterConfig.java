package com.clixsell.updater;

import java.io.IOException;
import java.net.URI;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Map;

/**
 * Settings of the updater on one computer: ProgramData\ClixSell\config/updater.json (folder writable by
 * administrators only). Absent = production, channel "stable", the GitHub Releases feed of the ClixSell repository.
 * A TEST installation must say so explicitly AND name a test trust file; test keys can never be used by a
 * production installation (key, manifest and installation environments must all match).
 */
public record UpdaterConfig(String environment, String channel, Feed feed, TrustStore trust, URI localServer, URI storeServerApi,
                            java.time.Duration checkInterval, java.time.Duration initialDelay, java.time.Duration deferredRetry) {

    /**
     * Production installations stay switched off until an approved production public key is built into the updater
     * (trusted-keys.json): no network request is even made.
     */
    public boolean updatesEnabled() {
        return trust.count(environment) > 0;
    }

    public static final String DEFAULT_REPO = "omartaweel03-oss/clixsell-pos";

    public static UpdaterConfig read(Path dataDir) throws IOException {
        Path file = dataDir.resolve("config").resolve("updater.json");
        Map<String, Object> m = Files.exists(file) ? Json.parseObject(Files.readString(file)) : Map.of();
        String env = String.valueOf(m.getOrDefault("environment", "production"));
        if (!env.equals("production") && !env.equals("test")) throw new IOException("updater.json: unknown environment " + env);
        String channel = String.valueOf(m.getOrDefault("channel", env.equals("production") ? "stable" : "test"));
        TrustStore trust = TrustStore.builtIn();
        if (env.equals("test")) {
            Object t = m.get("testTrustFile");
            if (!(t instanceof String)) throw new IOException("a test installation needs testTrustFile in updater.json");
            trust.addTestKeysFrom(Path.of((String) t));
        }
        Feed feed;
        Object f = m.get("feedUrl");
        if (f instanceof String s) {
            URI u = URI.create(s.endsWith("/") ? s : s + "/");
            if (env.equals("production") && !"https".equals(u.getScheme())) throw new IOException("a production feed must use https");
            feed = new Feed.Url(u);
        } else {
            feed = new Feed.GitHubLatest(URI.create("https://api.github.com/"), String.valueOf(m.getOrDefault("repository", DEFAULT_REPO)));
        }
        return new UpdaterConfig(env, channel, feed, trust, localServer(dataDir), storeServerApi(dataDir),
                java.time.Duration.ofMinutes(Math.round(60 * number(m, "checkIntervalHours", 6, 1, 24))),
                java.time.Duration.ofSeconds(Math.round(number(m, "initialDelaySeconds", 300, 5, 3600))),
                java.time.Duration.ofMinutes(Math.round(number(m, "deferredRetryMinutes", 30, 5, 360))));
    }

    private static double number(Map<String, Object> m, String key, double dflt, double min, double max) throws IOException {
        Object v = m.get(key);
        if (v == null) return dflt;
        if (!(v instanceof Number n) || n.doubleValue() < min || n.doubleValue() > max) {
            throw new IOException("updater.json: " + key + " must be a number from " + min + " to " + max);
        }
        return n.doubleValue();
    }

    /** The store server's API as the app on this computer uses it (cashier computers: the server on the network). */
    static URI storeServerApi(Path dataDir) throws IOException {
        Path client = dataDir.resolve("config").resolve("clixsell-client.json");
        if (Files.exists(client) && Json.parseObject(Files.readString(client)).get("serverUrl") instanceof String s
                && s.matches("^https?://[A-Za-z0-9.:\\[\\]-]+(/[A-Za-z0-9._/-]*)?$")) {
            return URI.create(s);
        }
        return null;
    }

    /** The store server on THIS computer, from the app settings written by the installer (always 127.0.0.1). */
    static URI localServer(Path dataDir) throws IOException {
        Path client = dataDir.resolve("config").resolve("clixsell-client.json");
        String url = "http://127.0.0.1:8080/api";
        if (Files.exists(client)) {
            Object v = Json.parseObject(Files.readString(client)).get("serverUrl");
            if (v instanceof String s) url = s;
        }
        URI u = URI.create(url);
        return URI.create("http://127.0.0.1:" + (u.getPort() > 0 ? u.getPort() : 8080) + "/");
    }
}
