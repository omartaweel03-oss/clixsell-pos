package com.clixsell.pos.receipt;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import java.nio.charset.StandardCharsets;
import java.nio.file.FileAlreadyExistsException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.PosixFileAttributeView;
import java.nio.file.attribute.PosixFilePermissions;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Public receipt links (approval A6): {@code /r/<saleId>.<mac>} where mac = the first 128 bits of
 * HMAC-SHA256(link key, sale id + receipt code), base64url. Without the key a link cannot be guessed or derived
 * from another one (changing the sale id needs a new mac); the receipt's printed QR code alone is not enough.
 * The key is 256 random bits in a file (clixsell.receipt.link-key-file), owner-only, created on first use; never
 * in the database, Git or logs. Replacing the file revokes every link at once.
 */
@Component
public class ReceiptLinks {

    private static final Pattern TOKEN = Pattern.compile("^([1-9][0-9]{0,17})\\.([A-Za-z0-9_-]{22})$");
    private final Path keyFile;
    private volatile byte[] key;

    public ReceiptLinks(@Value("${clixsell.receipt.link-key-file:receipt-link.key}") String keyFile) {
        this.keyFile = Path.of(keyFile);
    }

    public record Parsed(long saleId, String mac) {
    }

    public String token(long saleId, String receiptCode) {
        return saleId + "." + mac(saleId, receiptCode);
    }

    /** The sale id of a well-formed token (the mac is checked by {@link #matches}); null when malformed. */
    public static Parsed parse(String token) {
        if (token == null || token.length() > 64) return null;
        Matcher m = TOKEN.matcher(token);
        return m.matches() ? new Parsed(Long.parseLong(m.group(1)), m.group(2)) : null;
    }

    /** Constant-time comparison of the mac for this sale and receipt code. */
    public boolean matches(Parsed p, String receiptCode) {
        return MessageDigest.isEqual(mac(p.saleId(), receiptCode).getBytes(StandardCharsets.US_ASCII),
                p.mac().getBytes(StandardCharsets.US_ASCII));
    }

    private String mac(long saleId, String receiptCode) {
        try {
            Mac h = Mac.getInstance("HmacSHA256");
            h.init(new SecretKeySpec(key(), "HmacSHA256"));
            byte[] full = h.doFinal(("clixsell-receipt-v1|" + saleId + "|" + receiptCode).getBytes(StandardCharsets.UTF_8));
            byte[] first = new byte[16];
            System.arraycopy(full, 0, first, 0, 16);
            return Base64.getUrlEncoder().withoutPadding().encodeToString(first);
        } catch (Exception e) {
            throw new IllegalStateException("Receipt link key unavailable", e);
        }
    }

    private byte[] key() throws Exception {
        byte[] k = key;
        if (k != null) return k;
        synchronized (this) {
            if (key != null) return key;
            if (!Files.exists(keyFile)) {
                byte[] fresh = new byte[32];
                new SecureRandom().nextBytes(fresh);
                Path parent = keyFile.toAbsolutePath().getParent();
                if (parent != null) Files.createDirectories(parent);
                try {
                    if (Files.getFileAttributeView(parent, PosixFileAttributeView.class) != null) {
                        Files.createFile(keyFile, PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rw-------")));
                    } else {
                        Files.createFile(keyFile);
                    }
                    Files.writeString(keyFile, Base64.getEncoder().encodeToString(fresh) + "\n", StandardCharsets.US_ASCII);
                } catch (FileAlreadyExistsException race) {
                    // another thread or process created it: read that one
                }
            }
            byte[] read = Base64.getDecoder().decode(Files.readString(keyFile, StandardCharsets.US_ASCII).trim());
            if (read.length < 32) throw new IllegalStateException("Receipt link key file is too short");
            key = read;
            return read;
        }
    }
}
