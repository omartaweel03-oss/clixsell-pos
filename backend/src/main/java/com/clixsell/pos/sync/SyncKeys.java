package com.clixsell.pos.sync;

import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.FileAlreadyExistsException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.nio.file.attribute.PosixFileAttributeView;
import java.nio.file.attribute.PosixFilePermission;
import java.nio.file.attribute.PosixFilePermissions;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.security.Signature;
import java.security.spec.PKCS8EncodedKeySpec;
import java.util.Base64;
import java.util.HexFormat;
import java.util.Set;

/**
 * The store server's Ed25519 key (approval A10). The private key lives only in a file outside the database, Git and
 * the backup folder, readable by its owner only (POSIX 600; on Windows: restrict the file to the service account,
 * see the deployment guide). It is never logged, never sent and never stored in the database.
 * <pre>java -jar clixsell-backend.jar sync-keygen &lt;new key file&gt;</pre>
 * prints the public key and its SHA-256 fingerprint for the central administrator.
 */
public final class SyncKeys {

    static final String HEADER = "# ClixSell store server Ed25519 private key. Secret: never copy it into backups, Git or chats.";

    private SyncKeys() {
    }

    public static int keygenCli(String[] args, PrintStream out, PrintStream err) {
        if (args.length != 1) {
            err.println("usage: sync-keygen <path of the NEW private key file>");
            return 2;
        }
        try {
            KeyPair kp = generate(Path.of(args[0]));
            String pub = Base64.getEncoder().encodeToString(kp.getPublic().getEncoded());
            out.println("Private key written to " + Path.of(args[0]).toAbsolutePath() + " (owner-only).");
            out.println("Public key (give it to the central administrator):");
            out.println(pub);
            out.println("Fingerprint (compare it by phone or in person): " + fingerprint(pub));
            return 0;
        } catch (Exception e) {
            err.println("refused: " + e.getMessage());
            return 1;
        }
    }

    /** Writes a new key file (never overwrites one) with owner-only permissions where the system supports them. */
    public static KeyPair generate(Path file) throws Exception {
        KeyPair kp = KeyPairGenerator.getInstance("Ed25519").generateKeyPair();
        String text = HEADER + "\n" + Base64.getEncoder().encodeToString(kp.getPrivate().getEncoded()) + "\n";
        Path parent = file.toAbsolutePath().getParent();
        if (parent != null) Files.createDirectories(parent);
        boolean posix = Files.getFileAttributeView(parent == null ? Path.of(".") : parent, PosixFileAttributeView.class) != null;
        if (Files.exists(file)) throw new FileAlreadyExistsException(file + " already exists (a key is never overwritten)");
        if (posix) {
            Files.createFile(file, PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rw-------")));
        } else {
            Files.createFile(file);
        }
        Files.writeString(file, text, StandardCharsets.US_ASCII, StandardOpenOption.TRUNCATE_EXISTING);
        return kp;
    }

    /** Reads the private key; refuses a file that others can read (POSIX) or that is not a key file. */
    public static PrivateKey load(Path file) throws Exception {
        if (!Files.isRegularFile(file)) throw new IllegalStateException("SYNC_KEY_FILE_MISSING");
        PosixFileAttributeView view = Files.getFileAttributeView(file, PosixFileAttributeView.class);
        if (view != null) {
            Set<PosixFilePermission> p = view.readAttributes().permissions();
            if (p.contains(PosixFilePermission.GROUP_READ) || p.contains(PosixFilePermission.OTHERS_READ)
                    || p.contains(PosixFilePermission.GROUP_WRITE) || p.contains(PosixFilePermission.OTHERS_WRITE)) {
                throw new IllegalStateException("SYNC_KEY_FILE_PERMISSIONS");
            }
        }
        String b64 = null;
        for (String line : Files.readAllLines(file, StandardCharsets.US_ASCII)) {
            if (!line.isBlank() && !line.startsWith("#")) b64 = line.trim();
        }
        if (b64 == null) throw new IllegalStateException("SYNC_KEY_FILE_INVALID");
        try {
            return KeyFactory.getInstance("Ed25519").generatePrivate(new PKCS8EncodedKeySpec(Base64.getDecoder().decode(b64)));
        } catch (Exception e) {
            throw new IllegalStateException("SYNC_KEY_FILE_INVALID");
        }
    }

    public static String sign(PrivateKey key, String canonical) throws Exception {
        Signature s = Signature.getInstance("Ed25519");
        s.initSign(key);
        s.update(canonical.getBytes(StandardCharsets.UTF_8));
        return Base64.getEncoder().encodeToString(s.sign());
    }

    /** The same signed text as the central server's Signatures.canonical. */
    public static String canonical(String method, String path, String installationId, String keyId, long timestamp,
                                   String nonce, byte[] body) {
        return method + "\n" + path + "\n" + installationId + "\n" + keyId + "\n" + timestamp + "\n" + nonce + "\n"
                + sha256Hex(body);
    }

    static String sha256Hex(byte[] data) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(data));
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }

    public static String fingerprint(String base64X509) throws Exception {
        return sha256Hex(Base64.getDecoder().decode(base64X509));
    }
}
