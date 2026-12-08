package com.clixsell.updater;

import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.stream.Stream;
import java.util.zip.ZipEntry;
import java.util.zip.ZipInputStream;

/**
 * Turns a verified package (zip of a release folder) into versions\&lt;versionDir&gt;: extracts into a staging folder
 * next to it (zip-slip, size and file-count limits), checks release.json against the signed manifest, checks EVERY
 * file against SHA256SUMS (no missing, no extra, no forbidden file such as a database or key), then renames the
 * staging folder into place. The running version is never touched.
 */
public final class PackageStager {

    static final long MAX_TOTAL_BYTES = 2L * 1024 * 1024 * 1024;
    static final int MAX_FILES = 20_000;
    private static final Pattern SUM_LINE = Pattern.compile("^([0-9a-f]{64})  (.+)$");
    /** Same list as tools/windows_release ForbiddenReleasePatterns: data, keys, logs and local settings. */
    static final List<String> FORBIDDEN = List.of("*.db", "*.db-journal", "*.db-wal", "*.db-shm", "*.server-lock", "*.key",
            "*.pem", "*.p12", "*.pfx", "*.jks", "receipt-link.key", "shared_preferences.json", "*.log", ".env", "settings.xml",
            "ClixSellServer.xml", "clixsell-client.json", "installation.json");
    static final List<String> REQUIRED = List.of("release.json", "SHA256SUMS", "VERSION", "app/ClixSellPOS.exe",
            "server/clixsell-backend.jar", "runtime/bin/java.exe",
            "updater/clixsell-updater.jar");   // the updater service runs current/updater: a release without it is refused

    private PackageStager() {
    }

    public static Path stage(Path packageZip, Path versionsDir, ReleaseManifest m) throws UpdateRejected, IOException {
        Path target = versionsDir.resolve(m.versionDir());
        if (Files.exists(target)) {
            // left by an earlier attempt (power failure after the rename): only reused if it verifies completely
            verifyFolder(target, m);
            return target;
        }
        Path staging = versionsDir.resolve(m.versionDir() + ".staging");
        deleteTree(staging);
        Files.createDirectories(staging);
        try {
            extract(packageZip, staging);
            verifyFolder(staging, m);
            Files.move(staging, target);
            return target;
        } catch (UpdateRejected | IOException | RuntimeException e) {
            deleteTree(staging);
            throw e;
        }
    }

    static void extract(Path zip, Path dest) throws IOException, UpdateRejected {
        Path root = dest.toAbsolutePath().normalize();
        long total = 0;
        int files = 0;
        try (ZipInputStream in = new ZipInputStream(Files.newInputStream(zip), StandardCharsets.UTF_8)) {
            ZipEntry e;
            byte[] buf = new byte[64 * 1024];
            while ((e = in.getNextEntry()) != null) {
                String name = e.getName().replace('\\', '/');
                if (name.startsWith("/") || name.contains("..") || name.contains(":") || name.isEmpty()) {
                    throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "unsafe path in the package: " + e.getName());
                }
                Path out = root.resolve(name).normalize();
                if (!out.startsWith(root) || out.equals(root)) {
                    throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "path escapes the version folder: " + e.getName());
                }
                if (e.isDirectory()) {
                    Files.createDirectories(out);
                    continue;
                }
                if (++files > MAX_FILES) throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "too many files");
                Files.createDirectories(out.getParent());
                try (OutputStream o = Files.newOutputStream(out, java.nio.file.StandardOpenOption.CREATE_NEW)) {
                    int n;
                    while ((n = in.read(buf)) > 0) {
                        total += n;
                        if (total > MAX_TOTAL_BYTES) throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "package expands beyond the limit");
                        o.write(buf, 0, n);
                    }
                } catch (java.nio.file.FileAlreadyExistsException dup) {
                    throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "duplicate entry " + e.getName());
                }
            }
        }
    }

    static void verifyFolder(Path dir, ReleaseManifest m) throws IOException, UpdateRejected {
        for (String r : REQUIRED) {
            if (!Files.isRegularFile(dir.resolve(r))) throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "missing " + r);
        }
        Path releaseJson = dir.resolve("release.json");
        if (!Files2.sha256(releaseJson).equals(m.releaseJsonSha256())) {
            throw new UpdateRejected(UpdateRejected.Code.HASH_MISMATCH, "release.json is not the signed one");
        }
        Map<String, Object> info = Json.parseObject(Files.readString(releaseJson));
        if (!m.version().equals(info.get("version")) || !Long.valueOf(m.build()).equals(info.get("build"))
                || !m.sourceCommit().equals(info.get("sourceCommit"))) {
            throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "release.json does not describe the signed release");
        }
        Map<String, String> listed = new HashMap<>();
        for (String line : Files.readAllLines(dir.resolve("SHA256SUMS"), StandardCharsets.UTF_8)) {
            Matcher x = SUM_LINE.matcher(line);
            if (!x.matches()) throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "bad SHA256SUMS line");
            listed.put(x.group(2), x.group(1));
        }
        try (Stream<Path> all = Files.walk(dir)) {
            for (Path f : (Iterable<Path>) all.filter(Files::isRegularFile)::iterator) {
                String rel = dir.relativize(f).toString().replace('\\', '/');
                for (String p : FORBIDDEN) {
                    if (globMatch(p, f.getFileName().toString())) throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "forbidden file " + rel);
                }
                if (rel.equals("SHA256SUMS")) continue;
                String want = listed.remove(rel);
                if (want == null) throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "not in SHA256SUMS: " + rel);
                if (!Files2.sha256(f).equals(want)) throw new UpdateRejected(UpdateRejected.Code.HASH_MISMATCH, "hash mismatch: " + rel);
            }
        }
        if (!listed.isEmpty()) throw new UpdateRejected(UpdateRejected.Code.BAD_PACKAGE, "listed but missing: " + listed.keySet());
    }

    /** Windows-style wildcard match, case-insensitive (only '*' is used). */
    static boolean globMatch(String pattern, String name) {
        String rx = Pattern.quote(pattern.toLowerCase(Locale.ROOT)).replace("*", "\\E.*\\Q");
        return name.toLowerCase(Locale.ROOT).matches(rx);
    }

    static void deleteTree(Path p) throws IOException {
        if (!Files.exists(p, java.nio.file.LinkOption.NOFOLLOW_LINKS)) return;
        try (Stream<Path> s = Files.walk(p)) {
            for (Path x : (Iterable<Path>) s.sorted(java.util.Comparator.reverseOrder())::iterator) Files.delete(x);
        }
    }
}
