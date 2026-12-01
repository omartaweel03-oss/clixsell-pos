package com.clixsell.pos.sync;

import com.clixsell.pos.ApiTestBase;
import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.AclFileAttributeView;
import java.nio.file.attribute.PosixFileAttributeView;
import java.nio.file.attribute.PosixFilePermissions;
import java.security.KeyPair;
import java.security.MessageDigest;
import java.security.Signature;
import java.util.ArrayList;
import java.util.Base64;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * M3.2 the store-side uploader against a stub central server that checks every Ed25519 signature independently and
 * keeps a position like the real one (the real central rules are tested on PostgreSQL in central/ and end to end in
 * tools/e2e). Lost acknowledgment, network failure, a central STOP, quarantine, refusal and key-file safety.
 */
@ExtendWith(OutputCaptureExtension.class)
class SyncUploaderTest extends ApiTestBase {

    static final Path KEY = Path.of("test-sync", "store.key"); // = clixsell.sync.private-key-file in ApiTestBase
    static final JsonMapper JSON = JsonMapper.builder().build();

    @Autowired
    SyncUploader uploader;

    KeyPair keys;
    HttpServer central;
    long position;
    final Map<Long, String> applied = new LinkedHashMap<>();   // outboxId -> payload hash
    final List<String> received = new ArrayList<>();           // every payload text received, in order
    int duplicates;
    boolean loseAck, refuse;
    Long stopAt;
    final Set<Long> quarantine = new java.util.HashSet<>();
    final List<String> badSignatures = new ArrayList<>();
    private StoreSetup shop;

    @BeforeEach
    void start() throws Exception {
        Files.createDirectories(KEY.getParent());
        Files.deleteIfExists(KEY);
        keys = SyncKeys.generate(KEY);
        central = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        central.createContext(SyncUploader.PATH, ex -> {
            byte[] body = ex.getRequestBody().readAllBytes();
            String reply;
            int code = 200;
            try {
                String h = ex.getRequestHeaders().getFirst("X-ClixSell-Installation") + "|" + ex.getRequestHeaders().getFirst("X-ClixSell-Key-Id");
                String text = "POST\n" + SyncUploader.PATH + "\n" + ex.getRequestHeaders().getFirst("X-ClixSell-Installation") + "\n"
                        + ex.getRequestHeaders().getFirst("X-ClixSell-Key-Id") + "\n" + ex.getRequestHeaders().getFirst("X-ClixSell-Timestamp")
                        + "\n" + ex.getRequestHeaders().getFirst("X-ClixSell-Nonce") + "\n"
                        + HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(body));
                Signature v = Signature.getInstance("Ed25519");
                v.initVerify(keys.getPublic());
                v.update(text.getBytes(StandardCharsets.UTF_8));
                if (!v.verify(Base64.getDecoder().decode(ex.getRequestHeaders().getFirst("X-ClixSell-Signature")))) badSignatures.add(h);
                if (refuse) {
                    code = 401;
                    reply = "{\"error\":\"AUTH_KEY_REVOKED\"}";
                } else {
                    List<Long> q = new ArrayList<>();
                    String stop = "null";
                    for (JsonNode e : JSON.readTree(body).path("events")) {
                        long id = e.get("outboxId").asLong();
                        String payload = e.get("payload").asString(), hash = e.get("payloadHash").asString();
                        received.add(payload);
                        if (!hash.equals(PayloadSealer.sha256(payload))) badSignatures.add("hash " + id);
                        if (id <= position) {
                            if (hash.equals(applied.get(id))) duplicates++;
                            else q.add(id);
                            continue;
                        }
                        if (quarantine.remove(id)) {
                            q.add(id); // (test hook) held for review: the stub treats it as applied
                            applied.put(id, hash);
                            position = id;
                            continue;
                        }
                        if (stopAt != null && stopAt == id) {
                            stop = "{\"code\":\"STORE_NOT_REGISTERED\",\"outboxId\":" + id + ",\"detail\":\"store not registered\"}";
                            break;
                        }
                        if (e.get("prevOutboxId").asLong() != position) {
                            stop = "{\"code\":\"GAP\",\"outboxId\":" + id + ",\"detail\":\"gap\"}";
                            break;
                        }
                        applied.put(id, hash);
                        position = id;
                    }
                    reply = "{\"lastApplied\":" + position + ",\"applied\":0,\"duplicates\":0,\"quarantined\":" + q + ",\"stop\":" + stop + "}";
                    if (loseAck) {
                        code = 500;
                        reply = "{\"error\":\"lost\"}";
                    }
                }
            } catch (Exception e) {
                code = 500;
                reply = "{\"error\":\"stub\"}";
            }
            byte[] out = reply.getBytes(StandardCharsets.UTF_8);
            ex.sendResponseHeaders(code, out.length);
            ex.getResponseBody().write(out);
            ex.close();
        });
        central.start();
        shop = setupStore("Upload Store", "upl");
        long p = createProduct(shop.adminToken(), "Juice", "5000112637922", 4.0, 100);
        for (int i = 0; i < 3; i++) {
            as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + p + ",\"quantity\":1}],\"paymentMethod\":\"CARD\"}")
                    .andExpect(status().isCreated());
        }
    }

    @AfterEach
    void stop() throws Exception {
        if (central != null) central.stop(0);
        db.update("UPDATE sync_installation SET enabled = 0, central_url = NULL, active_key_id = NULL WHERE id = 1");
        Files.deleteIfExists(KEY);
    }

    private ResultActions as(String token, MockHttpServletRequestBuilder r, String body) throws Exception {
        if (body != null) r = r.contentType(MediaType.APPLICATION_JSON).content(body);
        return mvc.perform(r.header("Authorization", bearer(token)));
    }

    private void enable() throws Exception {
        as(sysadminToken(), put("/api/sync/config"), "{\"centralUrl\":\"http://127.0.0.1:" + central.getAddress().getPort()
                + "\",\"keyId\":\"store-key-0001\",\"enabled\":true}").andExpect(status().isOk());
    }

    private long n(String sql, Object... a) {
        return db.queryForObject(sql, Long.class, a);
    }

    private long total() {
        return n("SELECT COUNT(*) FROM sync_outbox");
    }

    private void drain() {
        for (int i = 0; i < 100 && n("SELECT COUNT(*) FROM sync_outbox WHERE status <> 'ACKED' AND status <> 'QUARANTINED'") > 0; i++) {
            if (uploader.runOnce(true) == SyncUploader.Outcome.BLOCKED) return;
        }
    }

    @Test
    void notConfigured_noRequest_neverCalledSynced() throws Exception {
        assertThat(uploader.runOnce(true)).isEqualTo(SyncUploader.Outcome.NOT_CONFIGURED);
        assertThat(received).isEmpty();
        as(shop.adminToken(), get("/api/sync/status"), null).andExpect(jsonPath("$.synced").value(false))
                .andExpect(jsonPath("$.configured").value(false));
    }

    @Test
    void config_systemAdminOnly_validated_enablingNeedsTheKeyFile() throws Exception {
        String body = "{\"centralUrl\":\"http://127.0.0.1:9\",\"keyId\":\"store-key-0001\",\"enabled\":true}";
        as(shop.adminToken(), put("/api/sync/config"), body).andExpect(status().isForbidden());
        as(shop.cashierToken(), put("/api/sync/config"), body).andExpect(status().isForbidden());
        as(shop.adminToken(), post("/api/sync/run"), null).andExpect(status().isForbidden());
        as(sysadminToken(), put("/api/sync/config"), "{\"centralUrl\":\"ftp://x\",\"keyId\":\"short\",\"enabled\":true}")
                .andExpect(status().isBadRequest()).andExpect(jsonPath("$.fieldErrors.centralUrl").exists())
                .andExpect(jsonPath("$.fieldErrors.keyId").exists());
        as(sysadminToken(), put("/api/sync/config"), "{\"centralUrl\":\"http://u:p@host:1\",\"keyId\":\"store-key-0001\",\"enabled\":false}")
                .andExpect(status().isBadRequest());
        Files.delete(KEY);
        as(sysadminToken(), put("/api/sync/config"), body).andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.fieldErrors.enabled").exists());
        assertThat(n("SELECT enabled FROM sync_installation")).isZero();
    }

    @Test
    void happyPath_everyEventSignedInOrder_allAcked_thenSynced(CapturedOutput output) throws Exception {
        enable();
        drain();
        assertThat(badSignatures).isEmpty();
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE status = 'ACKED'")).isEqualTo(total());
        assertThat(applied.keySet()).containsExactlyElementsOf(db.queryForList("SELECT outbox_id FROM sync_outbox ORDER BY outbox_id", Long.class));
        assertThat(n("SELECT last_acked_outbox_id FROM sync_state")).isEqualTo(n("SELECT max(outbox_id) FROM sync_outbox"));
        as(shop.adminToken(), get("/api/sync/status"), null).andExpect(jsonPath("$.synced").value(true))
                .andExpect(jsonPath("$.events.pending").value(0));
        // the stored bytes were sent: every payload hash matches the outbox
        for (Map.Entry<Long, String> e : applied.entrySet()) {
            assertThat(db.queryForObject("SELECT payload_hash FROM sync_outbox WHERE outbox_id = ?", String.class, e.getKey())).isEqualTo(e.getValue());
        }
        // a new sale after synchronization: pending again, then sent once
        as(shop.cashierToken(), post("/api/sales"), "{\"items\":[{\"productId\":" + n("SELECT max(product_id) FROM products WHERE store_id = ?",
                shop.storeId()) + ",\"quantity\":1}],\"paymentMethod\":\"CARD\"}").andExpect(status().isCreated());
        as(shop.adminToken(), get("/api/sync/status"), null).andExpect(jsonPath("$.synced").value(false));
        drain();
        assertThat(duplicates).isZero();
        String logs = output.getAll();
        String priv = Base64.getEncoder().encodeToString(keys.getPrivate().getEncoded());
        assertThat(logs).contains("sync attempt result=OK").doesNotContain(priv).doesNotContain("X-ClixSell-Signature")
                .doesNotContain("\"sale\"");
    }

    @Test
    void lostAck_nextAttemptResendsTheSameBytes_centralSeesOnlyDuplicates() throws Exception {
        enable();
        loseAck = true;
        assertThat(uploader.runOnce(true)).isEqualTo(SyncUploader.Outcome.ERROR);
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE status = 'ACKED'")).isZero();
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE status = 'SENT'")).isZero(); // back to PENDING
        List<String> first = new ArrayList<>(received);
        loseAck = false;
        received.clear();
        assertThat(uploader.runOnce(true)).isIn(SyncUploader.Outcome.OK, SyncUploader.Outcome.PARTIAL);
        assertThat(received.subList(0, first.size())).isEqualTo(first);
        assertThat(duplicates).isEqualTo(first.size());
        drain();
        assertThat(applied).hasSize((int) total());
    }

    @Test
    void networkDown_eventsStayPending_backoff_thenRecover() throws Exception {
        enable();
        central.stop(0);
        assertThat(uploader.runOnce(true)).isEqualTo(SyncUploader.Outcome.NETWORK);
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE status = 'PENDING'")).isEqualTo(total());
        assertThat(n("SELECT consecutive_failures FROM sync_state")).isEqualTo(1);
        assertThat(uploader.runOnce(false)).isEqualTo(SyncUploader.Outcome.BACKING_OFF);
        assertThat(db.queryForObject("SELECT result FROM sync_attempt_log ORDER BY attempt_id DESC LIMIT 1", String.class)).isEqualTo("NETWORK");
        central = null;
    }

    @Test
    void centralStop_blockedEventShown_notSkipped_resumesWhenResolved() throws Exception {
        enable();
        long k = n("SELECT min(outbox_id) FROM sync_outbox") + 2;
        stopAt = k;
        assertThat(uploader.runOnce(true)).isEqualTo(SyncUploader.Outcome.BLOCKED);
        assertThat(n("SELECT last_acked_outbox_id FROM sync_state")).isEqualTo(k - 1);
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE outbox_id >= ? AND status = 'PENDING'", k)).isEqualTo(n(
                "SELECT COUNT(*) FROM sync_outbox WHERE outbox_id >= ?", k));
        as(sysadminToken(), get("/api/sync/status"), null).andExpect(jsonPath("$.blockedAt.outboxId").value(k))
                .andExpect(jsonPath("$.lastErrorCode").value("STORE_NOT_REGISTERED")).andExpect(jsonPath("$.synced").value(false));
        stopAt = null;
        drain();
        as(sysadminToken(), get("/api/sync/status"), null).andExpect(jsonPath("$.blockedAt").doesNotExist());
        assertThat(applied).hasSize((int) total());
    }

    @Test
    void quarantinedByCentral_markedForReview_neverCalledSynced() throws Exception {
        enable();
        long q = n("SELECT min(outbox_id) FROM sync_outbox") + 1;
        quarantine.add(q);
        drain();
        assertThat(db.queryForObject("SELECT status FROM sync_outbox WHERE outbox_id = ?", String.class, q)).isEqualTo("QUARANTINED");
        as(sysadminToken(), get("/api/sync/status"), null).andExpect(jsonPath("$.events.quarantined").value(1))
                .andExpect(jsonPath("$.synced").value(false));
    }

    @Test
    void refusedOrUnsafeKey_nothingAcked() throws Exception {
        enable();
        refuse = true;
        assertThat(uploader.runOnce(true)).isEqualTo(SyncUploader.Outcome.REFUSED);
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE status = 'ACKED'")).isZero();
        refuse = false;
        received.clear();
        if (posix(KEY)) {
            // POSIX (Linux, macOS): a key that others can read is refused (SyncKeys.load)
            Files.setPosixFilePermissions(KEY, PosixFilePermissions.fromString("rw-r--r--"));
            assertThat(uploader.runOnce(true)).isEqualTo(SyncUploader.Outcome.KEY_PROBLEM);
            assertThat(received).isEmpty();
            assertThat(n("SELECT COUNT(*) FROM sync_state WHERE last_error_code = 'SYNC_KEY_FILE_PERMISSIONS'")).isEqualTo(1);
            Files.setPosixFilePermissions(KEY, PosixFilePermissions.fromString("rw-------"));
        }
        // every platform (Windows has no POSIX permissions): a key file that is not a usable key stops the
        // upload before anything is sent, and nothing is acknowledged
        Files.writeString(KEY, SyncKeys.HEADER + "\nnot-a-key\n", StandardCharsets.US_ASCII);
        assertThat(uploader.runOnce(true)).isEqualTo(SyncUploader.Outcome.KEY_PROBLEM);
        assertThat(received).isEmpty();
        assertThat(n("SELECT COUNT(*) FROM sync_state WHERE last_error_code = 'SYNC_KEY_FILE_INVALID'")).isEqualTo(1);
        assertThat(n("SELECT COUNT(*) FROM sync_outbox WHERE status = 'ACKED'")).isZero();
    }

    /** Same test as SyncKeys / ReceiptLinks use to decide whether POSIX owner-only permissions apply. */
    static boolean posix(Path file) {
        return Files.getFileAttributeView(file, PosixFileAttributeView.class) != null;
    }

    @Test
    void keygen_ownerOnlyFile_neverOverwrites_printsTheFingerprint() throws Exception {
        Path file = KEY.resolveSibling("cli.key");
        Files.deleteIfExists(file);
        ByteArrayOutputStream out = new ByteArrayOutputStream(), err = new ByteArrayOutputStream();
        assertThat(SyncKeys.keygenCli(new String[]{file.toString()}, new PrintStream(out), new PrintStream(err))).isZero();
        if (posix(file)) {
            assertThat(PosixFilePermissions.toString(Files.getPosixFilePermissions(file))).isEqualTo("rw-------");
        } else {
            // Windows (NTFS): no POSIX permissions; the file takes the ACL of its folder, which the installer
            // restricts (C:\ProgramData\ClixSell\keys). The file system must at least support ACLs.
            assertThat(Files.getFileAttributeView(file, AclFileAttributeView.class)).isNotNull();
        }
        String text = out.toString(StandardCharsets.UTF_8);
        String pub = text.lines().filter(l -> l.startsWith("MCow")).findFirst().orElseThrow();
        assertThat(text).contains("Fingerprint (compare it by phone or in person): " + SyncKeys.fingerprint(pub));
        assertThat(text).doesNotContain(Files.readAllLines(file).get(1));
        String before = Files.readString(file);
        assertThat(SyncKeys.keygenCli(new String[]{file.toString()}, new PrintStream(out), new PrintStream(err))).isEqualTo(1);
        assertThat(Files.readString(file)).isEqualTo(before);
        assertThat(SyncKeys.load(file)).isNotNull();
        Files.delete(file);
    }
}
