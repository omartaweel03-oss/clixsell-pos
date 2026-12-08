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
public record UpdaterConfig(String environment, String channel, Feed feed, TrustStore trust, URI localServer) {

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
        return new UpdaterConfig(env, channel, feed, trust, localServer(dataDir));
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
