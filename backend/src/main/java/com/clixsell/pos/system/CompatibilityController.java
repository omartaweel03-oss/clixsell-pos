package com.clixsell.pos.system;

import com.clixsell.pos.ClixsellBackendApplication;
import tools.jackson.databind.json.JsonMapper;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.system.ApplicationHome;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

import java.io.File;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * GET /api/system/compatibility (no login) — which release this store server runs, so the updater of a CASHIER
 * computer installs a new app only once the server it talks to is new enough (manifest minServerBuildForClients).
 *
 * <p>Reveals only the product, the release build number and the API level — no data, path, schema or host
 * information. The build comes from release.json of the release folder the server JAR runs from
 * (versions\&lt;dir&gt;\server\clixsell-backend.jar -> versions\&lt;dir&gt;\release.json); null when run from
 * sources, so cashier updates then wait (fail closed).</p>
 */
@RestController
public class CompatibilityController {

    /** Raised only when the app/server API changes incompatibly. */
    public static final int API_LEVEL = 1;

    private final Integer build;

    public CompatibilityController(@Value("${clixsell.release-info-file:}") String releaseInfoFile) {
        this.build = readBuild(releaseInfoFile.isBlank() ? defaultReleaseInfo() : new File(releaseInfoFile));
    }

    static File defaultReleaseInfo() {
        try {
            File jar = new ApplicationHome(ClixsellBackendApplication.class).getSource();
            if (jar == null || !jar.isFile()) return null;
            File serverDir = jar.getParentFile();
            return serverDir == null || serverDir.getParentFile() == null ? null : new File(serverDir.getParentFile(), "release.json");
        } catch (RuntimeException e) {
            return null;
        }
    }

    static Integer readBuild(File releaseJson) {
        try {
            if (releaseJson == null || !releaseJson.isFile() || releaseJson.length() > 1_000_000) return null;
            Object b = JsonMapper.builder().build().readValue(releaseJson, Map.class).get("build");
            return b instanceof Number n && n.intValue() > 0 ? n.intValue() : null;
        } catch (Exception e) {
            return null;
        }
    }

    @GetMapping("/api/system/compatibility")
    public Map<String, Object> compatibility() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("product", "ClixSell POS");
        m.put("build", build);
        m.put("apiLevel", API_LEVEL);
        return m;
    }
}
