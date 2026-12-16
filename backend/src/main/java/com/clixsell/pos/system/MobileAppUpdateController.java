package com.clixsell.pos.system;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.core.io.FileSystemResource;
import org.springframework.core.io.Resource;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Android companion update NOTICE (no silent installation, no database change).
 *
 * <p>The store owner copies the DEMO APK and its description {@code clixsell-mobile-update.json} (both produced by the
 * Android CI build) into {@code clixsell.mobile.update-dir} (default {@code mobile-update} next to the database,
 * i.e. {@code C:\ProgramData\ClixSell\data\mobile-update}). The phone asks {@code GET /api/mobile/app-update}
 * (signed-in users), compares the versionCode with its own and, if newer, offers a download link. The APK is then
 * installed only through Android's normal installer, after the user's explicit confirmation; Android itself refuses
 * an APK signed with a different key or with a lower versionCode.
 *
 * <p>The APK is served only when the file's SHA-256 equals the one in the description, the file name and
 * application id are the expected ones, and the versionCode is a positive number. The download
 * ({@code /api/mobile/app-update/apk}) is public on the store network on purpose (a phone browser has no login
 * token); the APK contains no secrets (checked by CI) and is useless without a store account.
 */
@RestController
public class MobileAppUpdateController {

    private static final Logger log = LoggerFactory.getLogger(MobileAppUpdateController.class);
    static final String DESCRIPTION = "clixsell-mobile-update.json";
    private static final Pattern APP_ID = Pattern.compile("com\\.clixsell\\.clixsell_pos(\\.demo)?");
    private static final Pattern FILE = Pattern.compile("[A-Za-z0-9][A-Za-z0-9._-]{0,100}\\.apk");
    private static final Pattern SHA = Pattern.compile("[0-9a-f]{64}");
    private static final Pattern VERSION_NAME = Pattern.compile("[0-9A-Za-z.+-]{1,40}");
    private static final long MAX_APK_BYTES = 300L * 1024 * 1024;

    private final Path dir;
    private final JsonMapper json = JsonMapper.builder().build();
    /** Cache of the last verified package, keyed by file size + modification time. */
    private volatile Verified cache;

    record Verified(long size, long modified, Path apk, Map<String, Object> info) {}

    public MobileAppUpdateController(@Value("${clixsell.mobile.update-dir:mobile-update}") String dir) {
        this.dir = Path.of(dir).toAbsolutePath().normalize();
    }

    /** What the phone needs to decide whether to offer an update. Never an error page: {available:false, reason}. */
    @GetMapping("/api/mobile/app-update")
    public Map<String, Object> info() {
        Object v = verify();
        if (v instanceof Verified ok) {
            Map<String, Object> m = new LinkedHashMap<>(ok.info());
            m.put("available", true);
            m.put("downloadPath", "/api/mobile/app-update/apk");
            return m;
        }
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("available", false);
        m.put("reason", v);
        return m;
    }

    @GetMapping("/api/mobile/app-update/apk")
    public ResponseEntity<Resource> apk() {
        if (!(verify() instanceof Verified ok)) return ResponseEntity.notFound().build();
        return ResponseEntity.ok()
                .contentType(MediaType.parseMediaType("application/vnd.android.package-archive"))
                .header(HttpHeaders.CONTENT_DISPOSITION, "attachment; filename=\"" + ok.apk().getFileName() + "\"")
                .header("X-Content-SHA256", (String) ok.info().get("sha256"))
                .contentLength(ok.size())
                .body(new FileSystemResource(ok.apk()));
    }

    /** Returns a {@link Verified} package or a short reason string (NOT_CONFIGURED, INVALID_DESCRIPTION, ...). */
    synchronized Object verify() {
        Path desc = dir.resolve(DESCRIPTION);
        if (!Files.isRegularFile(desc)) return "NOT_CONFIGURED";
        try {
            JsonNode d = json.readTree(Files.readString(desc));
            String file = text(d, "file");
            String appId = text(d, "applicationId");
            String name = text(d, "versionName");
            String sha = text(d, "sha256");
            long code = d.path("versionCode").asLong(-1);
            if (!FILE.matcher(file).matches() || !APP_ID.matcher(appId).matches() || !SHA.matcher(sha).matches()
                    || !VERSION_NAME.matcher(name).matches() || code < 1 || code > 2_100_000_000L) {
                return "INVALID_DESCRIPTION";
            }
            Path apk = dir.resolve(file).normalize();
            if (!apk.getParent().equals(dir) || !Files.isRegularFile(apk)) return "APK_MISSING";
            long size = Files.size(apk);
            long modified = Files.getLastModifiedTime(apk).toMillis();
            if (size <= 0 || size > MAX_APK_BYTES) return "APK_SIZE";
            Verified c = cache;
            if (c != null && c.size() == size && c.modified() == modified && c.apk().equals(apk)
                    && sha.equals(c.info().get("sha256")) && code == ((Number) c.info().get("versionCode")).longValue()) {
                return c;
            }
            String actual = sha256(apk);
            if (!actual.equals(sha)) {
                log.warn("mobile update: {} SHA-256 {} is not the described {}; not offered", file, actual, sha);
                return "HASH_MISMATCH";
            }
            Map<String, Object> info = new LinkedHashMap<>();
            info.put("applicationId", appId);
            info.put("versionName", name);
            info.put("versionCode", code);
            info.put("sha256", sha);
            info.put("size", size);
            String cert = text(d, "certificateSha256");
            if (SHA.matcher(cert).matches()) info.put("certificateSha256", cert);
            Verified v = new Verified(size, modified, apk, Map.copyOf(info));
            cache = v;
            return v;
        } catch (Exception e) {
            return "INVALID_DESCRIPTION";
        }
    }

    private static String text(JsonNode d, String field) {
        JsonNode n = d.get(field);
        return n != null && n.isString() ? n.asString() : "";
    }

    private static String sha256(Path p) throws Exception {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        try (InputStream in = Files.newInputStream(p)) {
            byte[] buf = new byte[1 << 16];
            for (int r; (r = in.read(buf)) > 0; ) md.update(buf, 0, r);
        }
        return HexFormat.of().formatHex(md.digest());
    }
}
