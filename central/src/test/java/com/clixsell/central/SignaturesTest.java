package com.clixsell.central;

import com.clixsell.central.security.Signatures;
import org.junit.jupiter.api.Test;

import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.Signature;
import java.util.Base64;

import static org.assertj.core.api.Assertions.assertThat;

/** Logic only (no database): Ed25519 signature over the canonical request text. */
class SignaturesTest {

    static String sign(KeyPair kp, String text) throws Exception {
        Signature s = Signature.getInstance("Ed25519");
        s.initSign(kp.getPrivate());
        s.update(text.getBytes(StandardCharsets.UTF_8));
        return Base64.getEncoder().encodeToString(s.sign());
    }

    @Test
    void aValidSignatureVerifies_anyChangedFieldOrBodyOrKeyFails() throws Exception {
        KeyPair kp = KeyPairGenerator.getInstance("Ed25519").generateKeyPair();
        KeyPair other = KeyPairGenerator.getInstance("Ed25519").generateKeyPair();
        String pub = Base64.getEncoder().encodeToString(kp.getPublic().getEncoded());
        byte[] body = "{\"events\":[]}".getBytes(StandardCharsets.UTF_8);
        String text = Signatures.canonical("POST", "/api/sync/v1/events", "a".repeat(32), "key-0001", 1_800_000_000L, "b".repeat(32), body);
        String sig = sign(kp, text);
        assertThat(Signatures.verify(Signatures.publicKey(pub), text, sig)).isTrue();
        assertThat(Signatures.verify(Signatures.publicKey(pub), Signatures.canonical("POST", "/api/sync/v1/events", "a".repeat(32),
                "key-0001", 1_800_000_000L, "b".repeat(32), "{\"events\":[1]}".getBytes(StandardCharsets.UTF_8)), sig)).isFalse();
        assertThat(Signatures.verify(Signatures.publicKey(pub), text.replace("1800000000", "1800000001"), sig)).isFalse();
        assertThat(Signatures.verify(Signatures.publicKey(pub), text, sign(other, text))).isFalse();
        assertThat(Signatures.verify(Signatures.publicKey(pub), text, "not-base64!")).isFalse();
        assertThat(Signatures.fingerprint(pub)).hasSize(64).isEqualTo(Signatures.sha256Hex(kp.getPublic().getEncoded()));
    }
}
