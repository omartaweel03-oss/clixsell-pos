package com.clixsell.updater;

import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyPair;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.HashMap;
import java.util.Map;

/**
 * clixsell-updater command line.
 *
 * <pre>
 * Release side (owner / CI; no installation touched):
 *   keygen   --environment test|production --private FILE --trust FILE
 *   manifest --release-json FILE --package ZIP --url URL --environment E --channel C --sequence N
 *            [--valid-days 30] [--min-installed-build 1] [--min-server-build 1] --out FILE
 *   sign     --key PRIVATE --trust FILE --manifest FILE          (writes FILE.sig, then verifies it)
 *   verify   --manifest FILE --sig FILE --trust FILE --environment E --channel C
 *   verify-package  (verify's options) --package ZIP --work EMPTY-DIR
 *            the full check an installation makes: signature, package hash, extraction, every file in SHA256SUMS
 * Store computer (the ClixSellUpdater service runs "service"):
 *   service | status | recover | run-once   --app-dir DIR --data-dir DIR
 *   resolve  --app-dir DIR --data-dir DIR --action retry-new|restore-backup [--confirm RESTORE] [--health-seconds 600]
 *            ADMINISTRATOR, after FAILED_NEEDS_ATTENTION (stop the ClixSellUpdater service first; see status)
 *   selftest     proves this Java runtime has what the updater needs (Ed25519, HTTP client)
 * </pre>
 * Exit codes: 0 ok / nothing to do / repaired / resolved, 2 usage, 3 rejected or deferred, 4 needs attention, 5 error.
 */
public final class Main {

    public static void main(String[] args) {
        System.exit(run(args));
    }

    static int run(String[] args) {
        if (args.length == 0) return usage();
        Map<String, String> o = new HashMap<>();
        for (int i = 1; i < args.length; i++) {
            if (!args[i].startsWith("--") || i + 1 >= args.length) return usage();
            o.put(args[i].substring(2), args[++i]);
        }
        try {
            switch (args[0]) {
                case "keygen": return keygen(o);
                case "manifest": return manifest(o);
                case "sign": return sign(o);
                case "verify": return verify(o);
                case "verify-package": return verifyPackage(o);
                case "selftest": return selftest();
                case "service": return service(o);
                case "status":
                case "recover":
                case "run-once":
                case "resolve": return store(args[0], o);
                default: return usage();
            }
        } catch (UpdateRejected e) {
            System.err.println("REJECTED " + e.getMessage());
            return 3;
        } catch (IllegalArgumentException e) {
            System.err.println("ERROR " + e.getMessage());
            return 2;
        } catch (Exception e) {
            System.err.println("ERROR " + e.getClass().getSimpleName() + ": " + e.getMessage());
            return 5;
        }
    }

    private static String need(Map<String, String> o, String k) {
        String v = o.get(k);
        if (v == null) throw new IllegalArgumentException("--" + k + " is required");
        return v;
    }

    private static String environment(Map<String, String> o) {
        String e = need(o, "environment");
        if (!e.equals("test") && !e.equals("production")) throw new IllegalArgumentException("--environment must be test or production");
        return e;
    }

    private static int keygen(Map<String, String> o) throws Exception {
        String env = environment(o);
        Path priv = Path.of(need(o, "private")), trust = Path.of(need(o, "trust"));
        if (Files.exists(priv) || Files.exists(trust)) throw new IllegalArgumentException("refusing to overwrite an existing key or trust file");
        KeyPair kp = ReleaseSigning.newKeyPair();
        Files.createDirectories(priv.toAbsolutePath().getParent());
        Files.writeString(priv, ReleaseSigning.privateKeyBase64(kp.getPrivate()) + "\n", StandardCharsets.US_ASCII);
        Files2.writeAtomically(trust, ReleaseSigning.trustFile(env, kp));
        System.out.println("created " + env.toUpperCase() + " key " + TrustStore.keyId(kp.getPublic()));
        System.out.println("  private key: " + priv + "  (SECRET: never commit, upload or paste it)");
        System.out.println("  public trust file: " + trust);
        if (env.equals("production")) {
            System.out.println("  PRODUCTION: do this only on the offline signing computer; keep an offline backup of the private key.");
        }
        return 0;
    }

    private static int manifest(Map<String, String> o) throws Exception {
        Path rj = Path.of(need(o, "release-json"));
        byte[] rjBytes = Files.readAllBytes(rj);
        Instant now = Instant.now().truncatedTo(ChronoUnit.SECONDS);
        int days = Integer.parseInt(o.getOrDefault("valid-days", "30"));
        if (days < 1 || days > 365) throw new IllegalArgumentException("--valid-days must be 1..365");
        String text = ReleaseSigning.manifest(Json.parseObject(new String(rjBytes, StandardCharsets.UTF_8)), rjBytes,
                Path.of(need(o, "package")), need(o, "url"), environment(o), need(o, "channel"), Long.parseLong(need(o, "sequence")),
                now, now.plus(days, ChronoUnit.DAYS), Integer.parseInt(o.getOrDefault("min-installed-build", "1")),
                Integer.parseInt(o.getOrDefault("min-server-build", "1")));
        ReleaseManifest.parse(text.getBytes(StandardCharsets.UTF_8));   // the same strict rules the updater applies
        Path out = Path.of(need(o, "out"));
        Files2.writeAtomically(out, text);
        System.out.println("wrote " + out + " (UNSIGNED)");
        return 0;
    }

    private static int sign(Map<String, String> o) throws Exception {
        TrustStore trust = TrustStore.parse(Files.readString(Path.of(need(o, "trust"))));
        if (trust.size() != 1) throw new IllegalArgumentException("the trust file must hold exactly the signing key's public key");
        Path manifest = Path.of(need(o, "manifest"));
        byte[] bytes = Files.readAllBytes(manifest);
        ReleaseManifest m = ReleaseManifest.parse(bytes);
        String env = m.environment();
        if (trust.count(env) != 1) throw new IllegalArgumentException("a " + env + " manifest needs a " + env + " key");
        String keyId = TrustStore.keyId(trust.find(firstKeyId(trust)).key());
        byte[] sig = ReleaseSigning.sign(bytes, ReleaseSigning.readPrivateKey(Path.of(need(o, "key"))), keyId);
        new ManifestVerifier(trust, env, m.channel()).verify(bytes, sig, m.releasedAt());   // the key really matches
        Path out = manifest.resolveSibling(manifest.getFileName() + ".sig");
        Files2.writeAtomically(out, sig);
        System.out.println("signed " + m.versionDir() + " (" + env + ", sequence " + m.sequence() + ") with key " + keyId + " -> " + out);
        return 0;
    }

    private static String firstKeyId(TrustStore t) {
        return t.keyIds().get(0);
    }

    private static int verify(Map<String, String> o) throws Exception {
        TrustStore trust = TrustStore.parse(Files.readString(Path.of(need(o, "trust"))));
        ReleaseManifest m = new ManifestVerifier(trust, environment(o), need(o, "channel"))
                .verify(Files.readAllBytes(Path.of(need(o, "manifest"))), Files.readAllBytes(Path.of(need(o, "sig"))), Instant.now());
        System.out.println("VALID " + m.environment() + " " + m.versionDir() + " build " + m.build() + " schema V" + m.schema()
                + " sequence " + m.sequence() + " expires " + m.expiresAt());
        return 0;
    }

    private static int verifyPackage(Map<String, String> o) throws Exception {
        TrustStore trust = TrustStore.parse(Files.readString(Path.of(need(o, "trust"))));
        ReleaseManifest m = new ManifestVerifier(trust, environment(o), need(o, "channel"))
                .verify(Files.readAllBytes(Path.of(need(o, "manifest"))), Files.readAllBytes(Path.of(need(o, "sig"))), Instant.now());
        Path zip = Path.of(need(o, "package"));
        if (Files.size(zip) != m.packageSize() || !Files2.sha256(zip).equals(m.packageSha256())) {
            throw new UpdateRejected(UpdateRejected.Code.HASH_MISMATCH, "the package is not the signed one");
        }
        Path work = Path.of(need(o, "work"));
        Files.createDirectories(work);
        try (var l = Files.list(work)) {
            if (l.findAny().isPresent()) throw new IllegalArgumentException("--work must be an empty folder");
        }
        Path dir = PackageStager.stage(zip, work, m);
        System.out.println("PACKAGE VALID " + m.versionDir() + ": signature, package hash, release.json and every file in SHA256SUMS verified (" + dir + ")");
        return 0;
    }

    private static UpdateOrchestrator orchestrator(UpdateOrchestrator.Layout layout, UpdaterConfig cfg, java.util.function.Consumer<String> log) {
        Downloader dl = new Downloader(Downloader.defaultClient(), 5, Duration.ofSeconds(10), d -> Thread.sleep(d.toMillis()));
        return new UpdateOrchestrator(layout, cfg.feed(), new ManifestVerifier(cfg.trust(), cfg.environment(), cfg.channel()),
                dl, CurrentPointer.forPlatform(layout.appDir()), new ServiceControl.Sc("ClixSellServer"),
                new ServerProbe.Http(cfg.localServer(), layout.gateToken()),
                () -> cfg.storeServerApi() == null ? null : ServerProbe.Http.serverBuild(cfg.storeServerApi()),
                InstallRegistry.forPlatform(), Clock.systemUTC(), UpdateOrchestrator.Timeouts.production(),
                d -> Thread.sleep(d.toMillis()), log, integrityCheck(layout), restorer(layout));
    }

    /** M-04: the backup copy is checked by SQLite itself, with the installed version's tool (or the new release's). */
    static BackupStep.IntegrityCheck integrityCheck(UpdateOrchestrator.Layout layout) {
        return copy -> {
            java.util.List<Path> dirs = new java.util.ArrayList<>();
            try {
                InstalledState s = InstalledState.read(layout.installState(), layout.installStatePending());
                dirs.add(layout.versions().resolve(s.versionDir()));
                UpdateJournal.Entry j = new UpdateJournal(layout.journalFile()).read();
                if (j != null) dirs.add(layout.versions().resolve(j.toDir()));
            } catch (Exception e) {
                throw new java.io.IOException("cannot tell which release checks the backup: " + e.getMessage());
            }
            return new BackupStep.ServerTool(dirs, layout.tmp()).check(copy);
        };
    }

    /** The previous version's own offline restore tool (java -jar clixsell-backend.jar restore ... --yes). */
    static UpdateOrchestrator.DatabaseRestorer restorer(UpdateOrchestrator.Layout layout) {
        return (db, backupDb, release) -> {
            Files.createDirectories(layout.tmp());
            String out = BackupStep.ServerTool.run(java.util.List.of(BackupStep.ServerTool.java(release).toString(),
                    "-Djava.io.tmpdir=" + layout.tmp(), "-Dorg.sqlite.tmpdir=" + layout.tmp(), "-jar",
                    release.resolve("server").resolve("clixsell-backend.jar").toString(), "restore", "--database", db.toString(),
                    "--backup", backupDb.toString(), "--yes"), Duration.ofMinutes(30));
            System.out.println(out.trim());
        };
    }

    private static int store(String cmd, Map<String, String> o) throws Exception {
        UpdateOrchestrator.Layout layout = new UpdateOrchestrator.Layout(Path.of(need(o, "app-dir")), Path.of(need(o, "data-dir")));
        UpdaterConfig cfg = UpdaterConfig.read(layout.dataDir());
        if (cmd.equals("status")) {
            System.out.println("installation: " + Files.readString(layout.installState()).trim());
            System.out.println("updater: environment " + cfg.environment() + ", channel " + cfg.channel() + ", trusted keys "
                    + cfg.trust().count(cfg.environment()) + (cfg.updatesEnabled() ? "" : " (automatic updates DISABLED)")
                    + ", check every " + cfg.checkInterval().toMinutes() + " min");
            UpdateJournal.Entry j = new UpdateJournal(layout.journalFile()).read();
            System.out.println("last update: " + (j == null ? "none" : j.phase() + " " + j.fromDir() + " -> " + j.toDir() + ": " + j.message()));
            InstalledState st = InstalledState.read(layout.installState(), layout.installStatePending());
            if (st.serverHold() != null) System.out.println("SERVER HOLD: the store server refuses to start: " + st.serverHold().get("reason"));
            if (j != null && j.phase() == UpdateJournal.Phase.FAILED_NEEDS_ATTENTION) System.out.println(RESOLVE_HELP);
            else if (j != null && j.phase() == UpdateJournal.Phase.RESTARTING) {
                System.out.println("the previous version is being restarted; the updater retries every few minutes");
            }
            return 0;
        }
        UpdateOrchestrator u = orchestrator(layout, cfg, UpdaterLog.to(layout.dataDir()));
        if (cmd.equals("resolve")) {
            int secs = Integer.parseInt(o.getOrDefault("health-seconds", "600"));
            if (secs < 60 || secs > 3600) throw new IllegalArgumentException("--health-seconds must be 60..3600");
            UpdateOrchestrator.Result r = u.resolve(need(o, "action"), "RESTORE".equals(o.get("confirm")), Duration.ofSeconds(secs));
            grantUpdaterOnCurrentLink(layout.appDir());
            System.out.println(r.outcome() + ": " + r.detail());
            return exitCode(r.outcome());
        }
        UpdateOrchestrator.Result r = cmd.equals("recover") ? u.recover() : u.runOnce();
        System.out.println(r.outcome() + ": " + r.detail());
        return exitCode(r.outcome());
    }

    /**
     * An administrator's resolve may re-create the "current" link (owned by Administrators): the updater gets back the
     * one right setup gives it on that link (delete the LINK, /L = not its target), so later updates can switch it.
     */
    static void grantUpdaterOnCurrentLink(Path appDir) {
        if (!System.getProperty("os.name", "").toLowerCase().startsWith("windows")) return;
        Path c = appDir.resolve("current");
        if (!Files.exists(c, java.nio.file.LinkOption.NOFOLLOW_LINKS)) return;
        try {
            Process p = new ProcessBuilder("icacls.exe", c.toString(), "/grant", "NT SERVICE\\ClixSellUpdater:(D)", "/L").redirectErrorStream(true).start();
            p.getInputStream().readAllBytes();
            if (!p.waitFor(60, java.util.concurrent.TimeUnit.SECONDS) || p.exitValue() != 0) System.err.println("WARNING: could not grant the updater its right on " + c);
        } catch (Exception e) {
            System.err.println("WARNING: could not grant the updater its right on " + c + ": " + e.getMessage());
        }
    }

    static final String RESOLVE_HELP = String.join(System.lineSeparator(),
            "WHAT TO DO (administrator, elevated PowerShell; nothing below happens automatically):",
            "  1. Stop-Service ClixSellUpdater",
            "  2. Keep a copy of the backup folder named above (never delete it).",
            "  3a. The computer was only slow / the cause is fixed:",
            "        clixsell-updater resolve --action retry-new --app-dir <AppDir> --data-dir <DataDir>",
            "  3b. Back to the previous version WITH the pre-update database (the migrated one is kept as a copy):",
            "        clixsell-updater resolve --action restore-backup --confirm RESTORE --app-dir <AppDir> --data-dir <DataDir>",
            "  3c. Or install a newer, fixed ClixSell_Setup.exe (setup clears the hold when it succeeds).",
            "  4. Start-Service ClixSellUpdater");

    static int exitCode(UpdateOrchestrator.Outcome o) {
        switch (o) {
            case NO_UPDATE:
            case INSTALLED:
            case REPAIRED:
            case RESOLVED:
            case ROLLED_BACK: return 0;
            case FAILED_NEEDS_ATTENTION: return 4;
            case ERROR: return 5;
            default: return 3;
        }
    }

    /** Exit code that asks Windows (service recovery) to start the updater again: used to load a newly installed updater. */
    static final int RESTART_FOR_NEW_UPDATER = 75;

    /**
     * The ClixSellUpdater service: repairs an interrupted update, then checks every checkIntervalHours (default 6,
     * with up to 10 % random spread so the stores do not all ask at once); a deferred update (open shift, recent
     * sales) is retried after deferredRetryMinutes. Production stays idle while no production key is approved.
     */
    private static int service(Map<String, String> o) throws Exception {
        UpdateOrchestrator.Layout layout = new UpdateOrchestrator.Layout(Path.of(need(o, "app-dir")), Path.of(need(o, "data-dir")));
        java.util.function.Consumer<String> log = UpdaterLog.to(layout.dataDir());
        ServiceLoop loop = new ServiceLoop(() -> {
            UpdaterConfig cfg = UpdaterConfig.read(layout.dataDir());
            return new ServiceLoop.Settings(cfg.updatesEnabled(), cfg.environment(), cfg.checkInterval(), cfg.initialDelay(), cfg.deferredRetry(),
                    () -> orchestrator(layout, cfg, log), new StatusReporter.Http(cfg.localServer(), layout.gateToken()));
        }, log, new java.util.Random());
        Thread main = Thread.currentThread();
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            loop.stop();
            try {
                main.join(100_000);   // let a running step finish (the journal repairs anything cut short)
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }));
        return loop.run();
    }

    /** Fails (exit 5) when the runtime lacks a module the updater needs. */
    private static int selftest() throws Exception {
        KeyPair kp = ReleaseSigning.newKeyPair();
        TrustStore t = new TrustStore();
        t.add(kp.getPublic(), "test", null);
        byte[] data = "selftest".getBytes(StandardCharsets.UTF_8);
        byte[] sig = ReleaseSigning.sign(data, kp.getPrivate(), TrustStore.keyId(kp.getPublic()));
        java.security.Signature v = java.security.Signature.getInstance("Ed25519");
        v.initVerify(kp.getPublic());
        v.update(data);
        if (!v.verify(java.util.Base64.getDecoder().decode((String) Json.parseObject(new String(sig, StandardCharsets.UTF_8)).get("signature")))) {
            throw new IllegalStateException("Ed25519 verification failed");
        }
        java.net.http.HttpClient.newHttpClient();
        java.util.zip.ZipInputStream.class.getName();
        System.out.println("OK updater " + UpdatePolicy.UPDATER_VERSION + " on Java " + Runtime.version() + ": Ed25519, SHA-256, HTTP client, ZIP");
        return 0;
    }

    private static int usage() {
        System.err.println("usage: clixsell-updater keygen|manifest|sign|verify|verify-package|selftest|service|status|recover|run-once|resolve [--option value ...]");
        return 2;
    }

}
