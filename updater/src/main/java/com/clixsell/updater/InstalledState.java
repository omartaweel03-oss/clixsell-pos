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

    /** The installer's file; if a power failure left it unreadable, the copy the updater wrote just before. */
    public static InstalledState read(Path file, Path pendingCopy) throws IOException {
        try {
            return read(file);
        } catch (IOException | RuntimeException e) {
            if (pendingCopy == null || !Files.exists(pendingCopy)) throw e;
            return read(pendingCopy);
        }
    }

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

    /**
     * The "server hold" (H-02): set when a schema-changing update failed. The store server (from this release on)
     * refuses to start while it is present, so neither Windows (automatic start, service recovery) nor anyone else
     * runs a possibly half-migrated database by accident. Only an administrator removes it
     * (clixsell-updater resolve, or running setup).
     */
    @SuppressWarnings("unchecked")
    public Map<String, Object> serverHold() {
        return raw.get("serverHold") instanceof Map<?, ?> m ? (Map<String, Object>) m : null;
    }

    public InstalledState withServerHold(String reason, String versionDir, String backup, String at) {
        Map<String, Object> n = new LinkedHashMap<>(raw);
        Map<String, Object> h = new LinkedHashMap<>();
        h.put("reason", reason);
        h.put("versionDir", versionDir);
        h.put("backup", backup);
        h.put("since", at);
        h.put("resolveWith", "clixsell-updater resolve --action retry-new | restore-backup (see docs/AUTO_UPDATE.md)");
        n.put("serverHold", h);
        return new InstalledState(mode, version, build, schema, versionDir(), previousVersionDir, n);
    }

    public InstalledState withoutServerHold() {
        Map<String, Object> n = new LinkedHashMap<>(raw);
        n.remove("serverHold");
        return new InstalledState(mode, version, build, schema, versionDir, previousVersionDir, n);
    }

    /**
     * The updater may change ONLY this file in the administrators-only config folder (least privilege: no right to
     * create or rename files there), so it is rewritten in place; the complete new content is first saved atomically
     * as {@code pendingCopy} in the updater's own folder, from which {@link #read(Path, Path)} recovers it.
     */
    public void write(Path file, Path pendingCopy) throws IOException {
        byte[] text = (Json.write(raw) + "\n").getBytes(java.nio.charset.StandardCharsets.UTF_8);
        Files2.writeAtomically(pendingCopy, text);
        try (java.nio.channels.FileChannel ch = java.nio.channels.FileChannel.open(file, java.nio.file.StandardOpenOption.CREATE,
                java.nio.file.StandardOpenOption.WRITE, java.nio.file.StandardOpenOption.TRUNCATE_EXISTING)) {
            java.nio.ByteBuffer b = java.nio.ByteBuffer.wrap(text);
            while (b.hasRemaining()) ch.write(b);
            ch.force(true);
        }
    }
}
