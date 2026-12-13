package com.clixsell.updater;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * The one record of an update in progress (updates\journal.json), written atomically BEFORE each risky step, so
 * that after a power failure the next start knows exactly where it stopped and repairs it (see recover()).
 */
public final class UpdateJournal {

    public enum Phase {
        STAGED, STOPPING, BACKED_UP, SWITCHING, SWITCHED, ROLLING_BACK,
        /** The update was abandoned (database unchanged or same schema) but the previous version is not healthy yet:
         *  the updater retries starting it every few minutes (not only at the next 6-hour check). */
        RESTARTING,
        // final phases
        DONE, ABORTED, ROLLED_BACK, FAILED_NEEDS_ATTENTION,
        /** A FAILED_NEEDS_ATTENTION update that an administrator resolved (clixsell-updater resolve, or setup). */
        RESOLVED;

        public boolean isFinal() {
            return ordinal() >= DONE.ordinal();
        }
    }

    public record Entry(Phase phase, String fromDir, String toDir, int fromBuild, int toBuild, int fromSchema, int toSchema,
                        long sequence, String backup, String message, String at) {

        Entry with(Phase p, String msg, String at) {
            return new Entry(p, fromDir, toDir, fromBuild, toBuild, fromSchema, toSchema, sequence, backup, msg, at);
        }

        Entry withBackup(String b) {
            return new Entry(phase, fromDir, toDir, fromBuild, toBuild, fromSchema, toSchema, sequence, b, message, at);
        }

        public boolean schemaChanges() {
            return toSchema != fromSchema;
        }
    }

    private final Path file;

    public UpdateJournal(Path file) {
        this.file = file;
    }

    public Entry read() throws IOException {
        if (!Files.exists(file)) return null;
        Map<String, Object> m = Json.parseObject(Files.readString(file));
        return new Entry(Phase.valueOf((String) m.get("phase")), (String) m.get("fromDir"), (String) m.get("toDir"),
                ((Long) m.get("fromBuild")).intValue(), ((Long) m.get("toBuild")).intValue(),
                ((Long) m.get("fromSchema")).intValue(), ((Long) m.get("toSchema")).intValue(), (Long) m.get("sequence"),
                (String) m.get("backup"), (String) m.get("message"), (String) m.get("at"));
    }

    public void write(Entry e) throws IOException {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("phase", e.phase().name());
        m.put("fromDir", e.fromDir());
        m.put("toDir", e.toDir());
        m.put("fromBuild", (long) e.fromBuild());
        m.put("toBuild", (long) e.toBuild());
        m.put("fromSchema", (long) e.fromSchema());
        m.put("toSchema", (long) e.toSchema());
        m.put("sequence", e.sequence());
        m.put("backup", e.backup());
        m.put("message", e.message());
        m.put("at", e.at());
        Files2.writeAtomically(file, Json.write(m) + "\n");
    }
}
