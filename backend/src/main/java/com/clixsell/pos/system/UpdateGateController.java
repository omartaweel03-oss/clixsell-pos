package com.clixsell.pos.system;

import jakarta.servlet.http.HttpServletRequest;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.time.Duration;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * POST /api/system/update-gate — the automatic updater ON THIS COMPUTER closes the update gate (see
 * {@link WriteActivityTracker}) before it stops the server, and opens it again if it decides not to stop it.
 *
 * <p>Guarded twice: only loopback callers (others get 404), and only callers that can READ the token file the server
 * writes at start-up ({@code clixsell.update.gate-token-file}; in the Windows service:
 * ProgramData\ClixSell\data/update-gate.token, a folder readable only by administrators, the server and the
 * updater). So a cashier logged into the server computer cannot block sales. Without a configured token file the
 * gate does not exist (404) and the updater does not update (fail closed).</p>
 *
 * <pre>{"action":"close","leaseSeconds":900}  -> 200 {"closed":true}  | 409 {"closed":false,"reasons":[...]}
 * {"action":"open"}                        -> 200 {"closed":false}</pre>
 */
@RestController
public class UpdateGateController {

    private static final Logger log = LoggerFactory.getLogger(UpdateGateController.class);
    static final long MAX_LEASE_SECONDS = 1800;

    private final WriteActivityTracker activity;
    private final UpdateReadinessController readiness;
    private final byte[] token;

    public UpdateGateController(WriteActivityTracker activity, UpdateReadinessController readiness,
                                @Value("${clixsell.update.gate-token-file:}") String tokenFile) {
        this.activity = activity;
        this.readiness = readiness;
        this.token = tokenFile.isBlank() ? null : writeToken(Path.of(tokenFile));
    }

    /** Tests only: several test application contexts can share one token file, each holds its own token. */
    String tokenForTests() {
        return token == null ? null : new String(token, StandardCharsets.US_ASCII);
    }

    /** A new random token for every server start; null (gate disabled) when the file cannot be written. */
    private static byte[] writeToken(Path file) {
        byte[] raw = new byte[32];
        new SecureRandom().nextBytes(raw);
        String hex = HexFormat.of().formatHex(raw);
        try {
            Path dir = file.toAbsolutePath().getParent();
            Files.createDirectories(dir);
            Path tmp = Files.createTempFile(dir, "update-gate", ".tmp");
            Files.writeString(tmp, hex, StandardCharsets.US_ASCII);
            Files.move(tmp, file, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
            return hex.getBytes(StandardCharsets.US_ASCII);
        } catch (IOException | RuntimeException e) {
            log.warn("update gate disabled: the token file {} could not be written ({})", file, e.getMessage());
            return null;
        }
    }

    @PostMapping("/api/system/update-gate")
    public ResponseEntity<Map<String, Object>> gate(HttpServletRequest request,
                                                    @RequestHeader(value = "X-ClixSell-Update-Token", required = false) String given,
                                                    @RequestBody(required = false) Map<String, Object> body) {
        if (token == null || !UpdateReadinessController.isLoopback(request.getRemoteAddr())) return ResponseEntity.notFound().build();
        if (given == null || !MessageDigest.isEqual(token, given.trim().getBytes(StandardCharsets.US_ASCII))) {
            return ResponseEntity.status(403).build();
        }
        Object action = body == null ? null : body.get("action");
        Map<String, Object> out = new LinkedHashMap<>();
        if ("open".equals(action)) {
            activity.openGate();
            log.info("update gate opened by the updater");
            out.put("closed", false);
            return ResponseEntity.ok(out);
        }
        if (!"close".equals(action)) return ResponseEntity.badRequest().build();
        long lease = body.get("leaseSeconds") instanceof Number n ? n.longValue() : 900;
        lease = Math.max(60, Math.min(MAX_LEASE_SECONDS, lease));
        List<String> reasons = activity.tryCloseGate(Duration.ofSeconds(lease), Duration.ofSeconds(readiness.quietSeconds()),
                readiness::openShifts);
        out.put("closed", reasons.isEmpty());
        out.put("reasons", reasons);
        out.put("leaseSeconds", lease);
        if (reasons.isEmpty()) log.info("update gate CLOSED for {} s: new writes are refused until the update ends", lease);
        return reasons.isEmpty() ? ResponseEntity.ok(out) : ResponseEntity.status(409).body(out);
    }
}
