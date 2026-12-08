package com.clixsell.updater;

import java.nio.charset.StandardCharsets;
import java.security.Signature;
import java.time.Duration;
import java.time.Instant;
import java.util.Base64;
import java.util.Map;

/**
 * Verifies a release manifest: Ed25519 signature over the EXACT manifest bytes by a trusted key, key environment =
 * manifest environment = installation environment, product, channel, and the validity window. Returns the parsed
 * manifest only when everything holds.
 *
 * <p>Signature file (clixsell-manifest.json.sig): {"algorithm":"Ed25519","keyId":"…","signature":"base64"}.</p>
 */
public final class ManifestVerifier {

    /** Clocks of store computers can be a little wrong; a release is accepted up to this much "early". */
    static final Duration CLOCK_SKEW = Duration.ofMinutes(10);

    private final TrustStore trust;
    private final String installationEnvironment;
    private final String channel;

    public ManifestVerifier(TrustStore trust, String installationEnvironment, String channel) {
        this.trust = trust;
        this.installationEnvironment = installationEnvironment;
        this.channel = channel;
    }

    public ReleaseManifest verify(byte[] manifestBytes, byte[] signatureFile, Instant now) throws UpdateRejected {
        Map<String, Object> sig;
        try {
            sig = Json.parseObject(new String(signatureFile, StandardCharsets.UTF_8));
        } catch (RuntimeException e) {
            throw new UpdateRejected(UpdateRejected.Code.BAD_SIGNATURE, "the signature file is not valid");
        }
        if (!"Ed25519".equals(sig.get("algorithm"))) throw new UpdateRejected(UpdateRejected.Code.BAD_SIGNATURE, "algorithm must be Ed25519");
        TrustStore.TrustedKey key = trust.find(String.valueOf(sig.get("keyId")));
        if (key == null) throw new UpdateRejected(UpdateRejected.Code.UNTRUSTED_KEY, "signed by an unknown key " + sig.get("keyId"));
        boolean ok;
        try {
            Signature v = Signature.getInstance("Ed25519");
            v.initVerify(key.key());
            v.update(manifestBytes);
            ok = v.verify(Base64.getDecoder().decode(String.valueOf(sig.get("signature"))));
        } catch (Exception e) {
            ok = false;
        }
        if (!ok) throw new UpdateRejected(UpdateRejected.Code.BAD_SIGNATURE, "the signature does not match the manifest");

        // only now is the content trusted enough to read; the environment is checked first
        Object declared;
        try {
            declared = Json.parseObject(new String(manifestBytes, StandardCharsets.UTF_8)).get("environment");
        } catch (RuntimeException e) {
            throw new UpdateRejected(UpdateRejected.Code.BAD_MANIFEST, e.getMessage());
        }
        if (!key.environment().equals(declared) || !installationEnvironment.equals(declared)) {
            throw new UpdateRejected(UpdateRejected.Code.ENVIRONMENT_MISMATCH, "key " + key.environment() + ", manifest "
                    + declared + ", installation " + installationEnvironment);
        }
        ReleaseManifest m = ReleaseManifest.parse(manifestBytes);
        if (!ReleaseManifest.PRODUCT.equals(m.product())) throw new UpdateRejected(UpdateRejected.Code.WRONG_PRODUCT, m.product());
        if (!channel.equals(m.channel())) throw new UpdateRejected(UpdateRejected.Code.WRONG_CHANNEL, m.channel() + " is not " + channel);
        if (!now.isBefore(m.expiresAt())) throw new UpdateRejected(UpdateRejected.Code.EXPIRED, "expired at " + m.expiresAt());
        if (m.releasedAt().isAfter(now.plus(CLOCK_SKEW))) throw new UpdateRejected(UpdateRejected.Code.NOT_YET_VALID, "released at " + m.releasedAt());
        return m;
    }
}
