import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.Signature;
import java.text.NumberFormat;
import java.util.Arrays;
import java.util.Locale;
import javax.crypto.KeyAgreement;
import javax.net.ssl.SSLContext;

/**
 * Release build check (P-A2.1): what the ClixSell backend loads BY NAME at run time, which jdeps and
 * the HTTP smoke test cannot see. Run with the bundled runtime; exit code 1 if anything is missing.
 */
public class RuntimeProbe {
    private static int failures = 0;

    private interface Check { void run() throws Exception; }

    private static void check(String name, Check c) {
        try {
            c.run();
            System.out.println("OK   " + name);
        } catch (Throwable e) {
            failures++;
            System.out.println("FAIL " + name + " -> " + e);
        }
    }

    public static void main(String[] args) {
        check("Ed25519 sign/verify (central sync request signatures)", () -> {
            KeyPair k = KeyPairGenerator.getInstance("Ed25519").generateKeyPair();
            Signature s = Signature.getInstance("Ed25519");
            s.initSign(k.getPrivate());
            s.update(new byte[] {1, 2, 3});
            byte[] sig = s.sign();
            s.initVerify(k.getPublic());
            s.update(new byte[] {1, 2, 3});
            if (!s.verify(sig)) throw new IllegalStateException("signature does not verify");
        });
        check("EC P-256 key pair", () -> KeyPairGenerator.getInstance("EC").initialize(256));
        check("ECDH key agreement", () -> KeyAgreement.getInstance("ECDH"));
        check("X25519 key agreement", () -> KeyAgreement.getInstance("X25519"));
        check("TLS 1.3/1.2 with ECDHE cipher suites (HTTPS)", () -> {
            SSLContext c = SSLContext.getDefault();
            long ecdhe = Arrays.stream(c.getDefaultSSLParameters().getCipherSuites()).filter(x -> x.contains("ECDHE")).count();
            if (ecdhe == 0) throw new IllegalStateException("no ECDHE cipher suites");
            if (!Arrays.asList(c.getDefaultSSLParameters().getProtocols()).contains("TLSv1.3")) throw new IllegalStateException("no TLSv1.3");
        });
        check("Arabic locale data", () -> {
            if (!Arrays.asList(NumberFormat.getAvailableLocales()).contains(Locale.forLanguageTag("ar"))) {
                throw new IllegalStateException("no locale data for ar");
            }
        });
        check("windows-1256 charset", () -> java.nio.charset.Charset.forName("windows-1256"));
        System.exit(failures == 0 ? 0 : 1);
    }
}
