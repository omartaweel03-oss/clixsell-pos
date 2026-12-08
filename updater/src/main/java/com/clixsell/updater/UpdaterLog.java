package com.clixsell.updater;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.time.Instant;
import java.util.function.Consumer;

/** One line per event in ProgramData/ClixSell/updates/updater.log (no secrets are ever passed to it). */
final class UpdaterLog {

    private UpdaterLog() {
    }

    static Consumer<String> to(Path dataDir) {
        Path file = dataDir.resolve("updates").resolve("updater.log");
        return line -> {
            String l = Instant.now() + " " + line;
            System.out.println(l);
            try {
                Files.createDirectories(file.getParent());
                Files.writeString(file, l + System.lineSeparator(), StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.APPEND);
            } catch (IOException ignored) {
                // logging must never stop an update step half-way
            }
        };
    }
}
