package com.clixsell.updater;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * What is installed, from ProgramData\ClixSell\config\install-state.json (written by the installer helper, then by
 * the updater after a VERIFIED update). Missing or unreadable = no automatic update (fail closed).
 */
public record InstalledState(String mode, String version, int build, int schema, String versionDir,
                             String previousVersionDir, Map<String, Object> raw) {

    public static InstalledState read(Path file) throws IOException {
        Map<String, Object> m = Json.parseObject(Files.readString(file));
        String mode = String.valueOf(m.get("mode"));
        if (!mode.equals("server") && !mode.equals("cashier")) throw new IOException("install-state.json: unknown mode " + mode);
        Object b = m.get("build"), s = m.get("schema");
        if (!(b instanceof Long) || !(s instanceof Long) || !(m.get("versionDir") instanceof String) || !(m.get("version") instanceof String)) {
            throw new IOException("install-state.json is incomplete");
        }
        Object prev = m.get("previousVersionDir");
        return new InstalledState(mode, (String) m.get("version"), ((Long) b).intValue(), ((Long) s).intValue(),
                (String) m.get("versionDir"), prev instanceof String ? (String) prev : null, m);
    }

    /** The state after a verified update; the installer's other fields (bindAddress, ...) are kept. */
    public InstalledState updatedTo(String newVersion, int newBuild, int newSchema, String newVersionDir, String sourceCommit,
                                    String updatedAt) {
        Map<String, Object> n = new LinkedHashMap<>(raw);
        n.put("version", newVersion);
        n.put("build", (long) newBuild);
        n.put("schema", (long) newSchema);
        n.put("versionDir", newVersionDir);
        n.put("previousVersionDir", versionDir);
        n.put("sourceCommit", sourceCommit);
        n.put("updatedAt", updatedAt);
        n.put("updatedBy", "clixsell-updater");
        return new InstalledState(mode, newVersion, newBuild, newSchema, newVersionDir, versionDir, n);
    }

    public void write(Path file) throws IOException {
        Files2.writeAtomically(file, Json.write(raw) + "\n");
    }
}
