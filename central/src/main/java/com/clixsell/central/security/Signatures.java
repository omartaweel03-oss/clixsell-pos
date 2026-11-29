package com.clixsell.central.security;

import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.MessageDigest;
import java.security.PublicKey;
import java.security.Signature;
import java.security.spec.X509EncodedKeySpec;
import java.util.Base64;
import java.util.HexFormat;

/**
 * Ed25519 request signatures (approval A10). The store signs; the central server only holds PUBLIC keys.
 * Signed text (one field per line): method, path, installation id, key id, timestamp (UTC epoch seconds),
 * nonce (128-bit hex), SHA-256 hex of the exact request body bytes.
 */
public final class Signatures {

    public static final String H_INSTALLATION = "X-ClixSell-Installation";
    public static final String H_KEY_ID = "X-ClixSell-Key-Id";
    public static final String H_TIMESTAMP = "X-ClixSell-Timestamp";
    public static final String H_NONCE = "X-ClixSell-Nonce";
    public static final String H_SIGNATURE = "X-ClixSell-Signature";

    private Signatures() {
    }

    public static String canonical(String method, String path, String installationId, String keyId, long timestamp,
                                   String nonce, byte[] body) {
        return method + "\n" + path + "\n" + installationId + "\n" + keyId + "\n" + timestamp + "\n" + nonce + "\n"
                + sha256Hex(body);
    }

    public static PublicKey publicKey(String base64X509) throws Exception {
        return KeyFactory.getInstance("Ed25519").generatePublic(new X509EncodedKeySpec(Base64.getDecoder().decode(base64X509)));
    }

    /** SHA-256 hex of the encoded public key: compared by people over a separate channel when a key is registered. */
    public static String fingerprint(String base64X509) {
        return sha256Hex(Base64.getDecoder().decode(base64X509));
    }

    public static boolean verify(PublicKey key, String canonical, String signatureBase64) {
        try {
            byte[] sig = Base64.getDecoder().decode(signatureBase64);
            if (sig.length != 64) return false;
            Signature v = Signature.getInstance("Ed25519");
            v.initVerify(key);
            v.update(canonical.getBytes(StandardCharsets.UTF_8));
            return v.verify(sig);
        } catch (Exception e) {
            return false;
        }
    }

    public static String sha256Hex(byte[] data) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(data));
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }
}
