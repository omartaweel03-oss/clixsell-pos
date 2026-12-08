package com.clixsell.updater;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The updater's own memory (updates/updater-state.json): the highest manifest sequence installed (anti-replay) and
 * the releases that already failed here (never retried automatically, so a bad release cannot loop).
 */
public record UpdaterState(long lastSequence, List<String> failedVersionDirs) {

    public static UpdaterState read(Path file) throws IOException {
        if (!Files.exists(file)) return new UpdaterState(0, List.of());
        Map<String, Object> m = Json.parseObject(Files.readString(file));
        List<String> failed = new ArrayList<>();
        if (m.get("failedVersionDirs") instanceof List<?> l) for (Object o : l) failed.add(String.valueOf(o));
        if (!(m.get("lastSequence") instanceof Long seq)) throw new IOException("updater-state.json is damaged");
        return new UpdaterState(seq, List.copyOf(failed));
    }

    public UpdaterState installed(long sequence) {
        return new UpdaterState(Math.max(lastSequence, sequence), failedVersionDirs);
    }

    public UpdaterState failed(String versionDir) {
        List<String> f = new ArrayList<>(failedVersionDirs);
        if (!f.contains(versionDir)) f.add(versionDir);
        return new UpdaterState(lastSequence, List.copyOf(f));
    }

    public void write(Path file) throws IOException {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("lastSequence", lastSequence);
        m.put("failedVersionDirs", new ArrayList<Object>(failedVersionDirs));
        Files2.writeAtomically(file, Json.write(m) + "\n");
    }
}
