package com.clixsell.updater;

import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Copies the store database (and its -wal / -shm companions when present) BEFORE the new version may migrate it.
 * Runs only while the server is STOPPED, so the files are consistent. The copy is verified (same SHA-256, SQLite
 * header) and only then renamed from ".incomplete" to its final name: a folder without ".incomplete" is a verified
 * backup. Nothing is ever deleted or overwritten.
 */
public final class BackupStep {

    private static final byte[] SQLITE_HEADER = "SQLite format 3\0".getBytes(java.nio.charset.StandardCharsets.US_ASCII);

    private BackupStep() {
    }

    public static Path run(Path database, Path backupsDir, String fromDir, String toDir, Instant now) throws IOException {
        if (!Files.isRegularFile(database)) throw new IOException("the store database was not found: " + database);
        if (!hasSqliteHeader(database)) throw new IOException("the store database does not look like SQLite: not backed up");
        long need = 0;
        List<Path> files = new java.util.ArrayList<>();
        for (String suffix : new String[]{"", "-wal", "-shm"}) {
            Path f = database.resolveSibling(database.getFileName() + suffix);
            if (Files.isRegularFile(f)) {
                files.add(f);
                need += Files.size(f);
            }
        }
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
        Map<String, Object> hashes = new LinkedHashMap<>();
        for (Path f : files) {
            Path copy = tmp.resolve(f.getFileName().toString());
            Files.copy(f, copy, java.nio.file.StandardCopyOption.COPY_ATTRIBUTES);
            try (var ch = java.nio.channels.FileChannel.open(copy, java.nio.file.StandardOpenOption.WRITE)) {
                ch.force(true);
            }
            String a = Files2.sha256(f), b = Files2.sha256(copy);
            if (!a.equals(b)) throw new IOException("backup copy of " + f.getFileName() + " differs from the original");
            hashes.put(f.getFileName().toString(), a);
        }
        record.put("sha256", hashes);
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
}
