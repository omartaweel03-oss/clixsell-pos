package com.clixsell.updater;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyFactory;
import java.security.PublicKey;
import java.security.spec.X509EncodedKeySpec;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Release-signing public keys the updater trusts. Each key belongs to ONE environment: "production" or "test".
 * A manifest is accepted only when it is signed by a key of the SAME environment as the manifest AND the
 * installation. The production keys are built into the updater (resource trusted-keys.json, owner-controlled);
 * test keys can be added only to a TEST installation. Private keys never appear here.
 */
public final class TrustStore {

    public record TrustedKey(String keyId, PublicKey key, String environment) {
    }

    private final Map<String, TrustedKey> keys = new LinkedHashMap<>();

    public static TrustStore builtIn() throws IOException {
        try (InputStream in = TrustStore.class.getResourceAsStream("/trusted-keys.json")) {
            if (in == null) throw new IOException("trusted-keys.json missing from the updater");
            return parse(new String(in.readAllBytes(), StandardCharsets.UTF_8));
        }
    }

    public static TrustStore parse(String json) {
        TrustStore t = new TrustStore();
        Map<String, Object> root = Json.parseObject(json);
        Object list = root.get("keys");
        if (!(list instanceof List)) throw new IllegalArgumentException("\"keys\" must be a list");
        for (Object o : (List<?>) list) {
            if (!(o instanceof Map)) throw new IllegalArgumentException("a key entry must be an object");
            Map<?, ?> m = (Map<?, ?>) o;
            String env = String.valueOf(m.get("environment"));
            if (!env.equals("production") && !env.equals("test")) throw new IllegalArgumentException("unknown environment " + env);
            t.add(decodePublicKey(String.valueOf(m.get("publicKey"))), env, String.valueOf(m.get("keyId")));
        }
        return t;
    }

    /** Adds the keys of a TEST trust file; refused for anything but test keys. */
    public void addTestKeysFrom(Path file) throws IOException {
        TrustStore extra = parse(Files.readString(file));
        for (TrustedKey k : extra.keys.values()) {
            if (!k.environment().equals("test")) throw new IllegalArgumentException("a trust file may add TEST keys only");
            keys.put(k.keyId(), k);
        }
    }

    public void add(PublicKey key, String environment, String expectedKeyId) {
        String id = keyId(key);
        if (expectedKeyId != null && !expectedKeyId.equals("null") && !expectedKeyId.equals(id)) {
            throw new IllegalArgumentException("keyId " + expectedKeyId + " does not match its public key (" + id + ")");
        }
        keys.put(id, new TrustedKey(id, key, environment));
    }

    public TrustedKey find(String keyId) {
        return keys.get(keyId);
    }

    public java.util.List<String> keyIds() {
        return java.util.List.copyOf(keys.keySet());
    }

    public int size() {
        return keys.size();
    }

    public long count(String environment) {
        return keys.values().stream().filter(k -> k.environment().equals(environment)).count();
    }

    /** First 16 hex characters of SHA-256 over the X.509 public key. */
    public static String keyId(PublicKey key) {
        return Files2.sha256(key.getEncoded()).substring(0, 16);
    }

    public static PublicKey decodePublicKey(String base64) {
        try {
            return KeyFactory.getInstance("Ed25519").generatePublic(new X509EncodedKeySpec(Base64.getDecoder().decode(base64)));
        } catch (Exception e) {
            throw new IllegalArgumentException("not an Ed25519 public key");
        }
    }
}
