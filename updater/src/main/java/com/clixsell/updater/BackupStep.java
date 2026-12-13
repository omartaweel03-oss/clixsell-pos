package com.clixsell.updater;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.TimeUnit;
import java.util.zip.ZipFile;

/**
 * Copies the store database BEFORE the new version may migrate it. Runs only while the server is STOPPED.
 * <ul>
 *   <li>The database must have been closed cleanly: a non-empty {@code -journal} (rollback journal, the server's
 *       default mode) or {@code -wal} file means a transaction was cut short. Copying the database without it could
 *       give a damaged backup, so the update is refused instead (the previous version, restarted, repairs it).</li>
 *   <li>The copy is verified: same SHA-256 as the original, SQLite header, and a real SQLite
 *       {@code PRAGMA integrity_check} of the COPY ({@link IntegrityCheck}). Only then is the folder renamed from
 *       ".incomplete" to its final name: a folder without ".incomplete" is a verified backup.</li>
 * </ul>
 * Nothing is ever deleted or overwritten.
 */
public final class BackupStep {

    private static final byte[] SQLITE_HEADER = "SQLite format 3\0".getBytes(StandardCharsets.US_ASCII);

    /** Checks a database file with SQLite itself. Returns a short result ("ok ..."); throws when it is not sound. */
    public interface IntegrityCheck {
        String check(Path databaseCopy) throws IOException;
    }

    private BackupStep() {
    }

    public static Path run(Path database, Path backupsDir, String fromDir, String toDir, Instant now, IntegrityCheck integrity)
            throws IOException {
        if (!Files.isRegularFile(database)) throw new IOException("the store database was not found: " + database);
        if (!hasSqliteHeader(database)) throw new IOException("the store database does not look like SQLite: not backed up");
        for (String suffix : new String[]{"-journal", "-wal"}) {
            Path f = database.resolveSibling(database.getFileName() + suffix);
            if (Files.isRegularFile(f) && Files.size(f) > 0) {
                throw new IOException("the store database was not closed cleanly (" + f.getFileName() + " is not empty): not backed up; "
                        + "the previous version repairs it when it starts");
            }
        }
        long need = Files.size(database);
        Files.createDirectories(backupsDir);
        long free = Files.getFileStore(backupsDir).getUsableSpace();
        if (free < need * 2 + 100L * 1024 * 1024) throw new IOException("not enough free disk space for the backup");
        String name = "update-" + fromDir + "-to-" + toDir + "-" + now.toString().replace(":", "").replace(".", "");
        Path tmp = backupsDir.resolve(name + ".incomplete");
        Files.createDirectory(tmp);
        Map<String, Object> record = new LinkedHashMap<>();
        record.put("kind", "pre-update backup");
        record.put("from", fromDir);
        record.put("to", toDir);
        record.put("createdAt", now.toString());
        Path copy = tmp.resolve(database.getFileName().toString());
        Files.copy(database, copy, java.nio.file.StandardCopyOption.COPY_ATTRIBUTES);
        try (var ch = java.nio.channels.FileChannel.open(copy, java.nio.file.StandardOpenOption.WRITE)) {
            ch.force(true);
        }
        String a = Files2.sha256(database), b = Files2.sha256(copy);
        if (!a.equals(b)) throw new IOException("backup copy of " + database.getFileName() + " differs from the original");
        String check = integrity.check(copy);
        if (!Files2.sha256(copy).equals(a)) throw new IOException("the integrity check changed the backup copy");
        Map<String, Object> hashes = new LinkedHashMap<>();
        hashes.put(database.getFileName().toString(), a);
        record.put("sha256", hashes);
        record.put("integrityCheck", check);
        Files2.writeAtomically(tmp.resolve("BACKUP.json"), Json.write(record) + "\n");
        Path done = backupsDir.resolve(name);
        Files.move(tmp, done);
        return done;
    }

    static boolean hasSqliteHeader(Path f) throws IOException {
        try (InputStream in = Files.newInputStream(f)) {
            return java.util.Arrays.equals(in.readNBytes(SQLITE_HEADER.length), SQLITE_HEADER);
        }
    }

    /**
     * Production check: the store server program's own offline tool
     * ({@code java -jar clixsell-backend.jar db-check --database FILE}, read-only, no server started), run with the
     * Java runtime of the same release. The installed version is preferred; an installed version that is too old to
     * have the tool falls back to the new, already verified release. A release without the tool is never started
     * with that command (it would start a server): no tool = no backup = no update.
     */
    public static final class ServerTool implements IntegrityCheck {
        static final String TOOL_CLASS = "BOOT-INF/classes/com/clixsell/pos/backup/DatabaseCheckTool.class";
        private final List<Path> releaseDirs;
        private final Path tmpDir;

        public ServerTool(List<Path> releaseDirsInOrderOfPreference, Path tmpDir) {
            this.releaseDirs = releaseDirsInOrderOfPreference;
            this.tmpDir = tmpDir;
        }

        static Path java(Path releaseDir) {
            boolean win = System.getProperty("os.name", "").toLowerCase().startsWith("windows");
            return releaseDir.resolve("runtime").resolve("bin").resolve(win ? "java.exe" : "java");
        }

        static boolean hasTool(Path releaseDir) {
            Path jar = releaseDir.resolve("server").resolve("clixsell-backend.jar");
            if (!Files.isRegularFile(jar) || !Files.isRegularFile(java(releaseDir))) return false;
            try (ZipFile z = new ZipFile(jar.toFile())) {
                return z.getEntry(TOOL_CLASS) != null;
            } catch (IOException e) {
                return false;
            }
        }

        @Override
        public String check(Path databaseCopy) throws IOException {
            Path release = null;
            for (Path d : releaseDirs) {
                if (d != null && hasTool(d)) {
                    release = d;
                    break;
                }
            }
            if (release == null) throw new IOException("no database check tool is available in " + releaseDirs + ": not backed up");
            Files.createDirectories(tmpDir);
            List<String> cmd = new ArrayList<>(List.of(java(release).toString(), "-Xmx256m", "-Djava.io.tmpdir=" + tmpDir,
                    "-Dorg.sqlite.tmpdir=" + tmpDir, "-jar", release.resolve("server").resolve("clixsell-backend.jar").toString(),
                    "db-check", "--database", databaseCopy.toString()));
            String out = run(cmd, Duration.ofMinutes(10));
            String last = out.lines().reduce((x, y) -> y).orElse("").trim();
            if (!last.startsWith("OK ")) throw new IOException("the backup copy failed the SQLite integrity check: " + last);
            return last.substring(3) + " (checked with " + release.getFileName() + ")";
        }

        static String run(List<String> cmd, Duration timeout) throws IOException {
            Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
            try {
                byte[] out = p.getInputStream().readAllBytes();
                if (!p.waitFor(timeout.toSeconds(), TimeUnit.SECONDS)) {
                    p.destroyForcibly();
                    throw new IOException("the database check did not finish in time");
                }
                String text = new String(out, StandardCharsets.UTF_8);
                if (p.exitValue() != 0) {
                    String tail = text.length() > 400 ? text.substring(text.length() - 400) : text;
                    throw new IOException("the database check failed (exit " + p.exitValue() + "): " + tail.trim());
                }
                return text;
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                p.destroyForcibly();
                throw new IOException("interrupted");
            }
        }
    }
}
