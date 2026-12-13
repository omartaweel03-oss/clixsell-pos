package com.clixsell.updater;

import com.sun.net.httpserver.HttpServer;

import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyPair;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

/**
 * Test fixtures: a fake store computer (Program Files + ProgramData layout in a temporary folder), fake releases
 * and packages, THROW-AWAY test signing keys created per test (never stored), a local release server with fault
 * injection, and fakes for the Windows service and the server's health / readiness answers.
 */
final class TestKit implements AutoCloseable {

    static final Instant NOW = Instant.parse("2026-12-08T10:00:00Z");
    static final String OLD_DIR = "1.0.0-aaaaaaa";
    static final byte[] DB = dbBytes();

    final Path root;
    final Path appDir;
    final Path dataDir;
    final KeyPair testKey;
    final TrustStore trust = new TrustStore();
    final ReleaseServer server;
    final FakeService service = new FakeService();
    final FakeProbe probe;
    final CurrentPointer pointer;   // Windows: a real junction (as installed); elsewhere a symbolic link
    final List<String> log = Collections.synchronizedList(new ArrayList<>());
    Integer serverBuild;
    /** M-04 fake of SQLite's integrity_check: null = "ok", otherwise the failure message. */
    volatile String integrityFailure;
    final List<String> integrityChecked = Collections.synchronizedList(new ArrayList<>());
    final List<String> restores = Collections.synchronizedList(new ArrayList<>());
    final List<String> registry = Collections.synchronizedList(new ArrayList<>());
    boolean registryWritable = true;

    TestKit(Path root, String mode) throws Exception {
        this.root = root;
        appDir = root.resolve("Program Files/ClixSell");
        dataDir = root.resolve("ProgramData/ClixSell");
        testKey = ReleaseSigning.newKeyPair();
        trust.add(testKey.getPublic(), "test", null);
        pointer = CurrentPointer.forPlatform(appDir);
        probe = new FakeProbe(pointer, service);
        for (String d : List.of("data", "config", "backups", "logs", "keys")) Files.createDirectories(dataDir.resolve(d));
        Files.createDirectories(appDir.resolve("versions"));
        Release old = new Release("1.0.0", 100, 10, "aaaaaaa" + "0".repeat(33));
        old.writeFolder(appDir.resolve("versions").resolve(OLD_DIR));
        pointer.switchTo(OLD_DIR);
        Files.write(dataDir.resolve("data/clixsell.db"), DB);
        // a cleanly stopped server leaves no -journal / -wal content (M-04: anything else is refused, see m04 tests)
        Files.write(dataDir.resolve("data/clixsell.db-journal"), new byte[0]);
        Files.writeString(dataDir.resolve("keys/receipt-link.key"), "secret-test-value");
        Map<String, Object> st = new LinkedHashMap<>();
        st.put("mode", mode);
        st.put("version", "1.0.0");
        st.put("build", 100L);
        st.put("schema", 10L);
        st.put("versionDir", OLD_DIR);
        st.put("bindAddress", "127.0.0.1");
        Files.writeString(dataDir.resolve("config/install-state.json"), Json.write(st));
        probe.healthyDirs.add(OLD_DIR);
        server = new ReleaseServer();
    }

    static byte[] dbBytes() {
        byte[] b = new byte[8192];
        byte[] h = "SQLite format 3\0".getBytes(StandardCharsets.US_ASCII);
        System.arraycopy(h, 0, b, 0, h.length);
        for (int i = h.length; i < b.length; i++) b[i] = (byte) (i * 31);
        return b;
    }

    UpdateOrchestrator.Layout layout() {
        return new UpdateOrchestrator.Layout(appDir, dataDir);
    }

    UpdateOrchestrator orchestrator(String installationEnvironment) {
        return orchestrator(installationEnvironment, pointer, 3);
    }

    UpdateOrchestrator orchestrator(String installationEnvironment, CurrentPointer p, int attempts) {
        Downloader dl = new Downloader(Downloader.defaultClient(), attempts, Duration.ofMillis(1), d -> { });
        return new UpdateOrchestrator(layout(), new Feed.Url(server.base()), new ManifestVerifier(trust, installationEnvironment, "test"),
                dl, p, service, probe, () -> serverBuild, new InstallRegistry() {
                    @Override
                    public void recordSchema(int schema) throws IOException {
                        if (!registryWritable) throw new IOException("simulated: access denied");
                        registry.add("Schema=" + schema);
                    }

                    @Override
                    public void recordInstalled(String version, String versionDir, int build, int schema) throws IOException {
                        if (!registryWritable) throw new IOException("simulated: access denied");
                        registry.add("Installed=" + versionDir + "/" + build + "/V" + schema);
                    }
                }, Clock.fixed(NOW, ZoneOffset.UTC),
                new UpdateOrchestrator.Timeouts(Duration.ofSeconds(1), Duration.ofSeconds(1), Duration.ofMillis(50), Duration.ofMillis(10)),
                d -> { }, log::add, copy -> {
                    integrityChecked.add(copy.getFileName().toString());
                    if (integrityFailure != null) throw new IOException(integrityFailure);
                    return "ok (fake)";
                }, (db, backupDb, release) -> {
                    restores.add(release.getFileName().toString());
                    Files.copy(db, db.resolveSibling("clixsell-before-restore-test.db"));
                    Files.copy(backupDb, db, java.nio.file.StandardCopyOption.REPLACE_EXISTING);
                });
    }

    /** Publishes a signed release on the local server and returns it. */
    Release publish(Release r) throws Exception {
        return publish(r, testKey, "test");
    }

    Release publish(Release r, KeyPair key, String environment) throws Exception {
        Path folder = root.resolve("build").resolve(r.versionDir());
        r.writeFolder(folder);
        Path zip = root.resolve("build").resolve("ClixSell-" + r.versionDir() + ".zip");
        zipFolder(folder, zip);
        r.zip = zip;
        String url = server.base().resolve("pkg/" + zip.getFileName()).toString();
        Map<String, Object> info = Json.parseObject(Files.readString(folder.resolve("release.json")));
        String text = ReleaseSigning.manifest(info, Files.readAllBytes(folder.resolve("release.json")), zip, url, environment, "test",
                r.sequence, NOW.minusSeconds(3600), NOW.plus(Duration.ofDays(30)), r.minInstalledBuild, r.minServerBuild);
        r.manifest = text.getBytes(StandardCharsets.UTF_8);
        r.signature = ReleaseSigning.sign(r.manifest, key.getPrivate(), TrustStore.keyId(key.getPublic()));
        server.files.put("/clixsell-manifest.json", r.manifest);
        server.files.put("/clixsell-manifest.json.sig", r.signature);
        server.files.put("/pkg/" + zip.getFileName(), Files.readAllBytes(zip));
        return r;
    }

    static void zipFolder(Path folder, Path zip) throws IOException {
        Files.createDirectories(zip.getParent());
        try (ZipOutputStream z = new ZipOutputStream(Files.newOutputStream(zip)); var s = Files.walk(folder)) {
            for (Path f : (Iterable<Path>) s.filter(Files::isRegularFile).sorted()::iterator) {
                z.putNextEntry(new ZipEntry(folder.relativize(f).toString().replace('\\', '/')));
                z.write(Files.readAllBytes(f));
                z.closeEntry();
            }
        }
    }

    String current() throws IOException {
        return pointer.target();
    }

    InstalledState installed() throws IOException {
        return InstalledState.read(dataDir.resolve("config/install-state.json"));
    }

    @Override
    public void close() {
        server.close();
    }

    /** A fake release: folder content with release.json and a complete SHA256SUMS, like tools/windows_release builds. */
    static final class Release {
        final String version;
        final int build;
        final int schema;
        final String commit;
        long sequence = 1;
        int minInstalledBuild = 1;
        int minServerBuild = 1;
        Map<String, byte[]> extraFiles = new TreeMap<>();
        /** Written AFTER SHA256SUMS: simulates a file changed after the release was hashed. */
        Map<String, byte[]> tamperAfterSums = new TreeMap<>();
        Path zip;
        byte[] manifest;
        byte[] signature;

        Release(String version, int build, int schema, String commit) {
            this.version = version;
            this.build = build;
            this.schema = schema;
            this.commit = commit;
        }

        static Release next(int build, int schema, long sequence) {
            String c = String.format("%07x", build * 4099).substring(0, 7);
            Release r = new Release("1.0." + (build - 99), build, schema, c + "b".repeat(33));
            r.sequence = sequence;
            return r;
        }

        String versionDir() {
            return version + "-" + commit.substring(0, 7);
        }

        void writeFolder(Path dir) throws IOException {
            Map<String, byte[]> files = new TreeMap<>();
            files.put("VERSION", (version + "+" + build + "\n").getBytes(StandardCharsets.UTF_8));
            files.put("app/ClixSellPOS.exe", ("app " + versionDir()).getBytes(StandardCharsets.UTF_8));
            files.put("server/clixsell-backend.jar", ("server " + versionDir()).getBytes(StandardCharsets.UTF_8));
            files.put("runtime/bin/java.exe", "java".getBytes(StandardCharsets.UTF_8));
            files.put("updater/clixsell-updater.jar", ("updater " + versionDir()).getBytes(StandardCharsets.UTF_8));
            Map<String, Object> rj = new LinkedHashMap<>();
            rj.put("product", "ClixSell POS");
            rj.put("version", version);
            rj.put("build", (long) build);
            rj.put("sourceCommit", commit);
            rj.put("schemaLatest", "V" + schema);
            rj.put("layoutVersion", 2L);
            files.put("release.json", Json.write(rj).getBytes(StandardCharsets.UTF_8));
            files.putAll(extraFiles);
            StringBuilder sums = new StringBuilder();
            for (var e : files.entrySet()) {
                Path f = dir.resolve(e.getKey());
                Files.createDirectories(f.getParent());
                Files.write(f, e.getValue());
                sums.append(Files2.sha256(e.getValue())).append("  ").append(e.getKey()).append('\n');
            }
            Files.writeString(dir.resolve("SHA256SUMS"), sums.toString());
            for (var e : tamperAfterSums.entrySet()) {
                Files.createDirectories(dir.resolve(e.getKey()).getParent());
                Files.write(dir.resolve(e.getKey()), e.getValue());
            }
        }
    }

    /** Local release server: exact files, HTTP Range, and faults (cut after N bytes, corrupt, offline). */
    static final class ReleaseServer implements AutoCloseable {
        final Map<String, byte[]> files = new java.util.concurrent.ConcurrentHashMap<>();
        final List<String> rangeHeaders = Collections.synchronizedList(new ArrayList<>());
        final AtomicInteger packageRequests = new AtomicInteger();
        volatile long cutAfterBytes = -1;     // >0: the next package response stops after this many bytes
        volatile boolean corrupt;             // flip one byte of the package
        volatile boolean ignoreRange;
        private final HttpServer http;

        ReleaseServer() throws IOException {
            http = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
            http.createContext("/", ex -> {
                try (ex) {
                    String path = ex.getRequestURI().getPath();
                    byte[] body = files.get(path);
                    if (body == null) {
                        ex.sendResponseHeaders(404, -1);
                        return;
                    }
                    if (path.startsWith("/pkg/")) {
                        packageRequests.incrementAndGet();
                        if (corrupt) {
                            body = body.clone();
                            body[body.length / 2] ^= 0x5a;
                        }
                    }
                    String range = ex.getRequestHeaders().getFirst("Range");
                    rangeHeaders.add(path + " " + range);
                    long from = 0;
                    if (range != null && !ignoreRange) {
                        from = Long.parseLong(range.replaceAll("^bytes=(\\d+)-$", "$1"));
                        ex.getResponseHeaders().set("Content-Range", "bytes " + from + "-" + (body.length - 1) + "/" + body.length);
                        ex.sendResponseHeaders(206, body.length - from);
                    } else {
                        ex.sendResponseHeaders(200, body.length);
                    }
                    OutputStream out = ex.getResponseBody();
                    long cut = cutAfterBytes;
                    if (path.startsWith("/pkg/") && cut > 0) {
                        cutAfterBytes = -1;
                        out.write(body, (int) from, (int) Math.min(cut, body.length - from));
                        out.flush();
                        throw new IOException("simulated connection loss");
                    }
                    out.write(body, (int) from, (int) (body.length - from));
                }
            });
            http.start();
        }

        URI base() {
            return URI.create("http://127.0.0.1:" + http.getAddress().getPort() + "/");
        }

        @Override
        public void close() {
            http.stop(0);
        }
    }

    static final class FakeService implements ServiceControl {
        volatile State state = State.RUNNING;
        boolean stopWorks = true;
        boolean startWorks = true;
        /** M-05: an unexpected exception (not a "false") from the service control. */
        RuntimeException stopThrows;
        final List<String> calls = Collections.synchronizedList(new ArrayList<>());

        @Override
        public State state() {
            return state;
        }

        @Override
        public boolean stop(Duration timeout) {
            calls.add("stop");
            if (stopThrows != null) {
                RuntimeException x = stopThrows;
                stopThrows = null;
                throw x;
            }
            if (stopWorks) state = State.STOPPED;
            return state == State.STOPPED;
        }

        @Override
        public boolean start(Duration timeout) {
            calls.add("start");
            if (startWorks) state = State.RUNNING;
            return state == State.RUNNING;
        }
    }

    /** Health = the service runs AND "current" points to a version that is healthy. */
    static final class FakeProbe implements ServerProbe {
        final Set<String> healthyDirs = new HashSet<>();
        volatile Readiness readiness = new Readiness(true, "safe");
        private final CurrentPointer pointer;
        private final FakeService service;

        FakeProbe(CurrentPointer pointer, FakeService service) {
            this.pointer = pointer;
            this.service = service;
        }

        @Override
        public boolean healthy() {
            try {
                return service.state == ServiceControl.State.RUNNING && healthyDirs.contains(pointer.target());
            } catch (IOException e) {
                return false;
            }
        }

        final List<String> gateCalls = Collections.synchronizedList(new ArrayList<>());

        @Override
        public Readiness closeGate(Duration lease) {
            gateCalls.add("close " + lease.toMinutes() + "m");
            return readiness;
        }

        @Override
        public void openGate() {
            gateCalls.add("open");
        }
    }
}
