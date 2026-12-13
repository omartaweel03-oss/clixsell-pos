package com.clixsell.pos.system;

import tools.jackson.databind.json.JsonMapper;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Map;

/**
 * The "server hold" (review H-02). When an automatic update that changes the database schema fails, the updater
 * leaves the server stopped and writes {@code serverHold} into ProgramData\ClixSell\config\install-state.json.
 * The Windows service passes that file as {@code --clixsell.update.install-state-file=...}; while the hold is there
 * the server refuses to start (before Spring, before the database is opened), so neither the automatic start with
 * Windows nor the service's restart-on-failure nor a person clicking "Start" runs a possibly half-migrated database.
 * An administrator resolves it (clixsell-updater status / resolve, or setup of a fixed release).
 * <p>A missing or unreadable file never blocks the store (the hold is only a safety net).</p>
 */
public final class UpdateHold {

    /** Process exit code when held (service recovery stops after its few bounded restarts). */
    public static final int EXIT_CODE = 78;
    static final String ARG = "--clixsell.update.install-state-file=";

    private UpdateHold() {
    }

    /** The refusal message, or null when the server may start. */
    public static String check(String[] args) {
        String file = null;
        for (String a : args) if (a.startsWith(ARG)) file = a.substring(ARG.length());
        if (file == null || file.isBlank()) file = System.getenv("CLIXSELL_UPDATE_INSTALL_STATE_FILE");
        return file == null || file.isBlank() ? null : heldReason(Path.of(file));
    }

    static String heldReason(Path installState) {
        try {
            if (!Files.isRegularFile(installState)) return null;
            Object hold = JsonMapper.builder().build().readValue(Files.readString(installState), Map.class).get("serverHold");
            if (!(hold instanceof Map<?, ?> h)) return null;
            return "ClixSell store server is ON HOLD and will not start: " + h.get("reason")
                    + System.lineSeparator() + "An administrator must resolve it first: run \"clixsell-updater status\" (see docs/AUTO_UPDATE.md, "
                    + "\"Failed update that changed the database\"). Store data and backups are untouched.";
        } catch (Exception e) {
            System.err.println("WARNING: " + installState + " could not be read (" + e.getClass().getSimpleName() + "); starting normally");
            return null;
        }
    }
}
