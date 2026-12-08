package com.clixsell.updater;

import com.clixsell.updater.TestKit.Release;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.condition.EnabledOnOs;
import org.junit.jupiter.api.condition.OS;
import org.junit.jupiter.api.io.TempDir;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyPair;
import java.time.Duration;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

import static org.junit.jupiter.api.Assertions.*;

class SecurityChecksTest {

    @TempDir
    Path tmp;

    private static UpdateRejected.Code code(org.junit.jupiter.api.function.Executable e) {
        return assertThrows(UpdateRejected.class, e).code();
    }

    private record Signed(byte[] manifest, byte[] sig, TrustStore trust, KeyPair key) {
    }

    private Signed signed(String env, String channel, Instant released, Instant expires, java.util.function.UnaryOperator<String> edit)
            throws Exception {
        KeyPair kp = ReleaseSigning.newKeyPair();
        TrustStore t = new TrustStore();
        t.add(kp.getPublic(), env, null);
        Release r = Release.next(101, 10, 7);
        Path folder = tmp.resolve("rel-" + System.nanoTime());
        r.writeFolder(folder);
        Path zip = folder.resolveSibling(folder.getFileName() + ".zip");
        TestKit.zipFolder(folder, zip);
        String text = ReleaseSigning.manifest(Json.parseObject(Files.readString(folder.resolve("release.json"))),
                Files.readAllBytes(folder.resolve("release.json")), zip, "https://example.invalid/p.zip", env, channel, 7, released, expires, 1, 1);
        byte[] m = edit.apply(text).getBytes(StandardCharsets.UTF_8);
        return new Signed(m, ReleaseSigning.sign(m, kp.getPrivate(), TrustStore.keyId(kp.getPublic())), t, kp);
    }

    private Signed signed(String env) throws Exception {
        return signed(env, "stable", TestKit.NOW.minusSeconds(60), TestKit.NOW.plus(Duration.ofDays(30)), s -> s);
    }

    @Test
    void validManifestIsAccepted() throws Exception {
        Signed s = signed("production");
        ReleaseManifest m = new ManifestVerifier(s.trust, "production", "stable").verify(s.manifest, s.sig, TestKit.NOW);
        assertEquals(101, m.build());
        assertEquals("https", m.packageUrl().getScheme());
    }

    @Test
    void expiredNotYetValidWrongChannelAndWrongProductAreRejected() throws Exception {
        Signed s = signed("production");
        ManifestVerifier v = new ManifestVerifier(s.trust, "production", "stable");
        assertEquals(UpdateRejected.Code.EXPIRED, code(() -> v.verify(s.manifest, s.sig, TestKit.NOW.plus(Duration.ofDays(31)))));
        assertEquals(UpdateRejected.Code.NOT_YET_VALID, code(() -> v.verify(s.manifest, s.sig, TestKit.NOW.minus(Duration.ofHours(1)))));
        assertEquals(UpdateRejected.Code.WRONG_CHANNEL, code(() -> new ManifestVerifier(s.trust, "production", "beta").verify(s.manifest, s.sig, TestKit.NOW)));
        Signed other = signed("production", "stable", TestKit.NOW, TestKit.NOW.plusSeconds(3600), t -> t.replace("\"ClixSell POS\"", "\"Other POS\""));
        assertEquals(UpdateRejected.Code.WRONG_PRODUCT, code(() -> new ManifestVerifier(other.trust, "production", "stable").verify(other.manifest, other.sig, TestKit.NOW)));
    }

    @Test
    void unknownOrMissingFieldsAndHttpPackagesAreRejectedEvenWhenSigned() throws Exception {
        Signed extra = signed("production", "stable", TestKit.NOW, TestKit.NOW.plusSeconds(3600), t -> t.replace("\"format\": 1,", "\"format\": 1, \"run\": \"cmd\","));
        assertEquals(UpdateRejected.Code.BAD_MANIFEST, code(() -> new ManifestVerifier(extra.trust, "production", "stable").verify(extra.manifest, extra.sig, TestKit.NOW)));
        Signed http = signed("production", "stable", TestKit.NOW, TestKit.NOW.plusSeconds(3600), t -> t.replace("https://example.invalid", "http://example.invalid"));
        assertEquals(UpdateRejected.Code.BAD_MANIFEST, code(() -> new ManifestVerifier(http.trust, "production", "stable").verify(http.manifest, http.sig, TestKit.NOW)));
        Signed dup = signed("production", "stable", TestKit.NOW, TestKit.NOW.plusSeconds(3600), t -> t.replace("\"format\": 1,", "\"format\": 1, \"format\": 1,"));
        assertEquals(UpdateRejected.Code.BAD_MANIFEST, code(() -> new ManifestVerifier(dup.trust, "production", "stable").verify(dup.manifest, dup.sig, TestKit.NOW)));
    }

    @Test
    void everyFlippedBitBreaksTheSignature() throws Exception {
        Signed s = signed("production");
        ManifestVerifier v = new ManifestVerifier(s.trust, "production", "stable");
        for (int i = 0; i < s.manifest.length; i += 7) {
            byte[] m = s.manifest.clone();
            m[i] ^= 0x01;
            UpdateRejected.Code c = code(() -> v.verify(m, s.sig, TestKit.NOW));
            assertEquals(UpdateRejected.Code.BAD_SIGNATURE, c, "byte " + i);
        }
    }

    @Test
    void productionTrustStoreIsEmpty_andTrustFilesMayAddOnlyTestKeys() throws Exception {
        TrustStore builtIn = TrustStore.builtIn();
        assertEquals(0, builtIn.size(), "no production key exists yet: production installations accept nothing (fail closed)");
        KeyPair kp = ReleaseSigning.newKeyPair();
        Path prodTrust = tmp.resolve("prod-trust.json");
        Files.writeString(prodTrust, ReleaseSigning.trustFile("production", kp));
        assertThrows(IllegalArgumentException.class, () -> builtIn.addTestKeysFrom(prodTrust));
        Path testTrust = tmp.resolve("test-trust.json");
        Files.writeString(testTrust, ReleaseSigning.trustFile("test", kp));
        builtIn.addTestKeysFrom(testTrust);
        assertEquals(1, builtIn.count("test"));
        assertEquals(0, builtIn.count("production"));
        // a keyId that does not belong to its public key is refused
        String forged = ReleaseSigning.trustFile("test", kp).replace(TrustStore.keyId(kp.getPublic()), "0123456789abcdef");
        assertThrows(IllegalArgumentException.class, () -> TrustStore.parse(forged));
    }

    @Test
    void updaterConfig_defaultsToProduction_andTestNeedsExplicitTrustFile() throws Exception {
        Path data = tmp.resolve("data");
        Files.createDirectories(data.resolve("config"));
        UpdaterConfig c = UpdaterConfig.read(data);
        assertEquals("production", c.environment());
        assertEquals("stable", c.channel());
        assertInstanceOf(Feed.GitHubLatest.class, c.feed());
        assertEquals(0, c.trust().size());
        Files.writeString(data.resolve("config/updater.json"), "{\"environment\":\"test\"}");
        assertThrows(java.io.IOException.class, () -> UpdaterConfig.read(data));
        Files.writeString(data.resolve("config/updater.json"), "{\"feedUrl\":\"http://mirror.example/\"}");
        assertThrows(java.io.IOException.class, () -> UpdaterConfig.read(data), "production feeds must use https");
        Files.writeString(data.resolve("config/clixsell-client.json"), "{\"serverUrl\":\"http://192.168.1.5:8181/api\"}");
        assertEquals("http://127.0.0.1:8181/", UpdaterConfig.localServer(data).toString(), "readiness is always asked on loopback");
    }

    @Test
    void zipSlipAbsolutePathsAndDuplicatesAreRejected() throws Exception {
        for (String evil : new String[]{"../evil.txt", "app/../../evil.txt", "/etc/evil", "C:/Windows/evil.dll", "app\\..\\..\\evil"}) {
            Path zip = tmp.resolve("evil-" + Math.abs(evil.hashCode()) + ".zip");
            try (ZipOutputStream z = new ZipOutputStream(Files.newOutputStream(zip))) {
                z.putNextEntry(new ZipEntry(evil));
                z.write(1);
                z.closeEntry();
            }
            Path dest = tmp.resolve("x-" + Math.abs(evil.hashCode()));
            Files.createDirectories(dest);
            assertEquals(UpdateRejected.Code.BAD_PACKAGE, code(() -> PackageStager.extract(zip, dest)), evil);
            assertFalse(Files.exists(tmp.resolve("evil.txt")));
        }
        Path dupZip = tmp.resolve("dup.zip");
        try (ZipOutputStream z = new ZipOutputStream(Files.newOutputStream(dupZip))) {
            z.putNextEntry(new ZipEntry("a.txt"));
            z.closeEntry();
            z.putNextEntry(new ZipEntry("b/../a.txt"));
            z.closeEntry();
        }
        Files.createDirectories(tmp.resolve("dup"));
        assertEquals(UpdateRejected.Code.BAD_PACKAGE, code(() -> PackageStager.extract(dupZip, tmp.resolve("dup"))));
    }

    @Test
    void packagesWithDatabasesKeysOrUnlistedFilesAreRejected() throws Exception {
        for (String bad : new String[]{"data/clixsell.db", "keys/receipt-link.key", "config/clixsell-client.json", "server/x.pfx"}) {
            Release r = Release.next(101, 10, 2);
            r.extraFiles.put(bad, "x".getBytes());
            Path folder = tmp.resolve("f-" + Math.abs(bad.hashCode()));
            r.writeFolder(folder);
            Path zip = folder.resolveSibling(folder.getFileName() + ".zip");
            TestKit.zipFolder(folder, zip);
            Map<String, Object> rj = Json.parseObject(Files.readString(folder.resolve("release.json")));
            ReleaseManifest m = ReleaseManifest.parse(ReleaseSigning.manifest(rj, Files.readAllBytes(folder.resolve("release.json")), zip,
                    "https://x.invalid/p.zip", "test", "test", 2, TestKit.NOW, TestKit.NOW.plusSeconds(60), 1, 1).getBytes(StandardCharsets.UTF_8));
            Path versions = tmp.resolve("v-" + Math.abs(bad.hashCode()));
            Files.createDirectories(versions);
            assertEquals(UpdateRejected.Code.BAD_PACKAGE, code(() -> PackageStager.stage(zip, versions, m)), bad);
            try (var l = Files.list(versions)) {
                assertEquals(0, l.count(), "nothing is left behind");
            }
        }
    }

    @Test
    void strictJsonParser() {
        assertThrows(Json.JsonException.class, () -> Json.parse("{\"a\":1,\"a\":2}"));
        assertThrows(Json.JsonException.class, () -> Json.parse("{\"a\":1} x"));
        assertThrows(Json.JsonException.class, () -> Json.parse("[".repeat(40) + "]".repeat(40)));
        assertThrows(Json.JsonException.class, () -> Json.parse("\"\\q\""));
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("t", "a\"b\\c\n\u0001");
        m.put("n", 5L);
        assertEquals(m, Json.parse(Json.write(m)));
        assertEquals(Map.of("a", 1L), Json.parse("\uFEFF{\"a\":1}"));
    }

    @Test
    void cli_keygenManifestSignVerify_roundTrip_andRefusesOverwrite() throws Exception {
        Release r = Release.next(101, 10, 2);
        Path folder = tmp.resolve("rel");
        r.writeFolder(folder);
        Path zip = tmp.resolve("ClixSell-" + r.versionDir() + ".zip");
        TestKit.zipFolder(folder, zip);
        Path priv = tmp.resolve("keys/test.key"), trust = tmp.resolve("keys/test-trust.json");
        assertEquals(0, Main.run(new String[]{"keygen", "--environment", "test", "--private", priv.toString(), "--trust", trust.toString()}));
        assertEquals(2, Main.run(new String[]{"keygen", "--environment", "test", "--private", priv.toString(), "--trust", trust.toString()}));
        Path man = tmp.resolve("out/clixsell-manifest.json");
        assertEquals(0, Main.run(new String[]{"manifest", "--release-json", folder.resolve("release.json").toString(), "--package", zip.toString(),
                "--url", "https://example.invalid/" + zip.getFileName(), "--environment", "test", "--channel", "test", "--sequence", "2",
                "--out", man.toString()}));
        assertEquals(0, Main.run(new String[]{"sign", "--key", priv.toString(), "--trust", trust.toString(), "--manifest", man.toString()}));
        assertEquals(0, Main.run(new String[]{"verify", "--manifest", man.toString(), "--sig", man + ".sig", "--trust", trust.toString(),
                "--environment", "test", "--channel", "test"}));
        assertEquals(3, Main.run(new String[]{"verify", "--manifest", man.toString(), "--sig", man + ".sig", "--trust", trust.toString(),
                "--environment", "production", "--channel", "test"}), "a test signature never verifies as production");
        // a test key cannot sign a production manifest
        Path prodMan = tmp.resolve("out/prod.json");
        Main.run(new String[]{"manifest", "--release-json", folder.resolve("release.json").toString(), "--package", zip.toString(),
                "--url", "https://example.invalid/x.zip", "--environment", "production", "--channel", "stable", "--sequence", "2", "--out", prodMan.toString()});
        assertEquals(2, Main.run(new String[]{"sign", "--key", priv.toString(), "--trust", trust.toString(), "--manifest", prodMan.toString()}));
        assertFalse(Files.exists(Path.of(prodMan + ".sig")));
    }

    @Test
    void githubLatestFeed_usesOnlyThePublishedLatestRelease() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            Release r = k.publish(Release.next(101, 10, 2));
            String assets = "[{\"name\":\"clixsell-manifest.json\",\"browser_download_url\":\"" + k.server.base() + "clixsell-manifest.json\"},"
                    + "{\"name\":\"clixsell-manifest.json.sig\",\"browser_download_url\":\"" + k.server.base() + "clixsell-manifest.json.sig\"}]";
            k.server.files.put("/repos/o/r/releases/latest", ("{\"tag_name\":\"v1\",\"draft\":false,\"prerelease\":false,\"assets\":" + assets + "}").getBytes());
            Downloader dl = new Downloader(Downloader.defaultClient(), 1, Duration.ofMillis(1), d -> { });
            Feed.Announcement a = new Feed.GitHubLatest(k.server.base(), "o/r").latest(dl);
            assertArrayEquals(r.manifest, a.manifest());
            k.server.files.put("/repos/o/r/releases/latest", ("{\"draft\":false,\"prerelease\":true,\"assets\":" + assets + "}").getBytes());
            assertEquals(UpdateRejected.Code.WRONG_CHANNEL, code(() -> new Feed.GitHubLatest(k.server.base(), "o/r").latest(dl)));
            k.server.files.put("/repos/o/r/releases/latest", "{\"draft\":false,\"prerelease\":false,\"assets\":[]}".getBytes());
            assertEquals(UpdateRejected.Code.BAD_MANIFEST, code(() -> new Feed.GitHubLatest(k.server.base(), "o/r").latest(dl)));
            assertThrows(IllegalArgumentException.class, () -> new Feed.GitHubLatest(k.server.base(), "../x"));
        }
    }

    @Test
    void downloaderNeverAcceptsMoreBytesThanSigned() throws Exception {
        try (TestKit k = new TestKit(tmp.resolve("k"), "server")) {
            k.server.files.put("/pkg/big.zip", new byte[5000]);
            Downloader dl = new Downloader(Downloader.defaultClient(), 2, Duration.ofMillis(1), d -> { });
            Path target = tmp.resolve("dl/big.zip");
            assertEquals(UpdateRejected.Code.SIZE_MISMATCH, code(() -> dl.download(k.server.base().resolve("pkg/big.zip"), target, 1000, "0".repeat(64))));
            assertFalse(Files.exists(target));
            assertFalse(Files.exists(Path.of(target + ".partial")));
        }
    }

    /** The real Windows directory junction, the same kind the installer creates (runs in GitHub Actions on Windows). */
    @Test
    @EnabledOnOs(OS.WINDOWS)
    void windowsJunctionSwitchesAndNeverDeletesTheTarget() throws Exception {
        Path app = tmp.resolve("app");
        Files.createDirectories(app.resolve("versions/1.0.0-aaaaaaa"));
        Files.createDirectories(app.resolve("versions/1.0.1-bbbbbbb"));
        Files.writeString(app.resolve("versions/1.0.0-aaaaaaa/keep.txt"), "old");
        CurrentPointer.Junction j = new CurrentPointer.Junction(app);
        assertNull(j.target());
        j.switchTo("1.0.0-aaaaaaa");
        assertEquals("1.0.0-aaaaaaa", j.target());
        assertEquals("old", Files.readString(app.resolve("current/keep.txt")));
        j.switchTo("1.0.1-bbbbbbb");
        assertEquals("1.0.1-bbbbbbb", j.target());
        assertEquals("old", Files.readString(app.resolve("versions/1.0.0-aaaaaaa/keep.txt")), "switching never deletes the old version");
        assertThrows(java.io.IOException.class, () -> j.switchTo("missing-version"));
    }
}
