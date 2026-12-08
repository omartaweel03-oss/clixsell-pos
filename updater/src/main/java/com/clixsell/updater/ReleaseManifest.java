package com.clixsell.updater;

import java.net.URI;
import java.time.Instant;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * The signed description of one approved release (clixsell-manifest.json). Every field is checked strictly; an
 * unknown or missing field makes the whole manifest invalid (fail closed).
 */
public record ReleaseManifest(
        int format, String product, String environment, String channel, long sequence,
        String version, int build, int schema, String sourceCommit, Instant releasedAt, Instant expiresAt,
        int minUpdaterVersion, int minInstalledBuild, int minServerBuildForClients, String versionDir,
        String packageFile, URI packageUrl, long packageSize, String packageSha256, String releaseJsonSha256) {

    public static final String PRODUCT = "ClixSell POS";
    private static final Pattern VERSION = Pattern.compile("^\\d+\\.\\d+\\.\\d+$");
    private static final Pattern VERSION_DIR = Pattern.compile("^\\d+\\.\\d+\\.\\d+-[0-9a-f]{7}$");
    private static final Pattern SHA = Pattern.compile("^[0-9a-f]{64}$");
    private static final Pattern COMMIT = Pattern.compile("^[0-9a-f]{40}$");
    private static final Pattern FILE = Pattern.compile("^[A-Za-z0-9._-]{1,120}\\.zip$");
    private static final java.util.Set<String> FIELDS = java.util.Set.of("format", "product", "environment", "channel",
            "sequence", "version", "build", "schema", "sourceCommit", "releasedAt", "expiresAt", "minUpdaterVersion",
            "minInstalledBuild", "minServerBuildForClients", "versionDir", "package");
    private static final java.util.Set<String> PACKAGE_FIELDS = java.util.Set.of("file", "url", "size", "sha256", "releaseJsonSha256");

    public static ReleaseManifest parse(byte[] bytes) throws UpdateRejected {
        try {
            Map<String, Object> m = Json.parseObject(new String(bytes, java.nio.charset.StandardCharsets.UTF_8));
            exactFields(m, FIELDS, "manifest");
            Object p = m.get("package");
            if (!(p instanceof Map)) throw new IllegalArgumentException("package must be an object");
            @SuppressWarnings("unchecked") Map<String, Object> pk = (Map<String, Object>) p;
            exactFields(pk, PACKAGE_FIELDS, "package");
            String environment = str(m, "environment");
            if (!environment.equals("production") && !environment.equals("test")) throw new IllegalArgumentException("environment");
            URI url = URI.create(str(pk, "url"));
            boolean localTest = environment.equals("test") && "http".equals(url.getScheme())
                    && ("127.0.0.1".equals(url.getHost()) || "localhost".equals(url.getHost()));
            if (!"https".equals(url.getScheme()) && !localTest) throw new IllegalArgumentException("package url must be https");
            ReleaseManifest r = new ReleaseManifest(
                    intv(m, "format"), str(m, "product"), environment, str(m, "channel"), longv(m, "sequence"),
                    match(str(m, "version"), VERSION, "version"), intv(m, "build"), intv(m, "schema"),
                    match(str(m, "sourceCommit"), COMMIT, "sourceCommit"),
                    Instant.parse(str(m, "releasedAt")), Instant.parse(str(m, "expiresAt")),
                    intv(m, "minUpdaterVersion"), intv(m, "minInstalledBuild"), intv(m, "minServerBuildForClients"),
                    match(str(m, "versionDir"), VERSION_DIR, "versionDir"),
                    match(str(pk, "file"), FILE, "package.file"), url, longv(pk, "size"),
                    match(str(pk, "sha256"), SHA, "package.sha256"), match(str(pk, "releaseJsonSha256"), SHA, "package.releaseJsonSha256"));
            if (r.format != 1) throw new IllegalArgumentException("unsupported manifest format " + r.format);
            if (r.sequence < 1 || r.build < 1 || r.schema < 1 || r.packageSize < 1) throw new IllegalArgumentException("numbers must be positive");
            if (!r.versionDir.startsWith(r.version + "-") || !r.sourceCommit.startsWith(r.versionDir.substring(r.version.length() + 1))) {
                throw new IllegalArgumentException("versionDir must be <version>-<first 7 of sourceCommit>");
            }
            return r;
        } catch (RuntimeException e) {
            throw new UpdateRejected(UpdateRejected.Code.BAD_MANIFEST, e.getMessage());
        }
    }

    private static void exactFields(Map<String, Object> m, java.util.Set<String> expected, String what) {
        if (!m.keySet().equals(expected)) {
            java.util.Set<String> extra = new java.util.TreeSet<>(m.keySet());
            extra.removeAll(expected);
            java.util.Set<String> missing = new java.util.TreeSet<>(expected);
            missing.removeAll(m.keySet());
            throw new IllegalArgumentException(what + " fields: unknown " + extra + ", missing " + missing);
        }
    }

    private static String str(Map<String, Object> m, String k) {
        Object v = m.get(k);
        if (!(v instanceof String) || ((String) v).isEmpty()) throw new IllegalArgumentException(k + " must be a text");
        return (String) v;
    }

    private static long longv(Map<String, Object> m, String k) {
        Object v = m.get(k);
        if (!(v instanceof Long)) throw new IllegalArgumentException(k + " must be a whole number");
        return (Long) v;
    }

    private static int intv(Map<String, Object> m, String k) {
        long v = longv(m, k);
        if (v < Integer.MIN_VALUE || v > Integer.MAX_VALUE) throw new IllegalArgumentException(k + " out of range");
        return (int) v;
    }

    private static String match(String v, Pattern p, String k) {
        if (!p.matcher(v).matches()) throw new IllegalArgumentException(k + " has an invalid value");
        return v;
    }
}
