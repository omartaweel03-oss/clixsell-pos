package com.clixsell.updater;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.PrivateKey;
import java.security.Signature;
import java.security.spec.PKCS8EncodedKeySpec;
import java.time.Instant;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Release-side tools: key generation, manifest creation and signing. PRODUCTION keys are generated and used only
 * on the owner's offline signing computer; the private key never enters the repository, CI or any log. TEST keys are
 * throw-away keys created for one test run.
 */
public final class ReleaseSigning {

    private ReleaseSigning() {
    }

    public static KeyPair newKeyPair() throws Exception {
        return KeyPairGenerator.getInstance("Ed25519").generateKeyPair();
    }

    public static String publicKeyBase64(KeyPair kp) {
        return Base64.getEncoder().encodeToString(kp.getPublic().getEncoded());
    }

    public static String privateKeyBase64(PrivateKey k) {
        return Base64.getEncoder().encodeToString(k.getEncoded());
    }

    public static PrivateKey readPrivateKey(Path file) throws Exception {
        String b64 = Files.readString(file).trim();
        return KeyFactory.getInstance("Ed25519").generatePrivate(new PKCS8EncodedKeySpec(Base64.getDecoder().decode(b64)));
    }

    /** The signature file for the EXACT manifest bytes. */
    public static byte[] sign(byte[] manifest, PrivateKey key, String keyId) throws Exception {
        Signature s = Signature.getInstance("Ed25519");
        s.initSign(key);
        s.update(manifest);
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("algorithm", "Ed25519");
        m.put("keyId", keyId);
        m.put("signature", Base64.getEncoder().encodeToString(s.sign()));
        return (Json.write(m) + "\n").getBytes(StandardCharsets.UTF_8);
    }

    public static String trustFile(String environment, KeyPair kp) {
        Map<String, Object> k = new LinkedHashMap<>();
        k.put("keyId", TrustStore.keyId(kp.getPublic()));
        k.put("environment", environment);
        k.put("publicKey", publicKeyBase64(kp));
        Map<String, Object> root = new LinkedHashMap<>();
        root.put("keys", java.util.List.of(k));
        return Json.write(root) + "\n";
    }

    /** Manifest text for a release folder's release.json and its package zip. */
    public static String manifest(Map<String, Object> releaseJson, byte[] releaseJsonBytes, Path packageZip, String packageUrl,
                                  String environment, String channel, long sequence, Instant releasedAt, Instant expiresAt,
                                  int minInstalledBuild, int minServerBuildForClients) throws Exception {
        String version = String.valueOf(releaseJson.get("version"));
        String commit = String.valueOf(releaseJson.get("sourceCommit"));
        long build = (Long) releaseJson.get("build");
        long schema = Long.parseLong(String.valueOf(releaseJson.get("schemaLatest")).replaceAll("[^0-9]", ""));
        Map<String, Object> pkg = new LinkedHashMap<>();
        pkg.put("file", packageZip.getFileName().toString());
        pkg.put("url", packageUrl);
        pkg.put("size", Files.size(packageZip));
        pkg.put("sha256", Files2.sha256(packageZip));
        pkg.put("releaseJsonSha256", Files2.sha256(releaseJsonBytes));
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("format", 1L);
        m.put("product", ReleaseManifest.PRODUCT);
        m.put("environment", environment);
        m.put("channel", channel);
        m.put("sequence", sequence);
        m.put("version", version);
        m.put("build", build);
        m.put("schema", schema);
        m.put("sourceCommit", commit);
        m.put("releasedAt", releasedAt.toString());
        m.put("expiresAt", expiresAt.toString());
        m.put("minUpdaterVersion", (long) UpdatePolicy.UPDATER_VERSION);
        m.put("minInstalledBuild", (long) minInstalledBuild);
        m.put("minServerBuildForClients", (long) minServerBuildForClients);
        m.put("versionDir", version + "-" + commit.substring(0, 7));
        m.put("package", pkg);
        return Json.write(m) + "\n";
    }
}
