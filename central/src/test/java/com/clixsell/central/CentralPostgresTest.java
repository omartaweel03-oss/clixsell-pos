package com.clixsell.central;

import com.clixsell.central.admin.CentralAdmin;
import com.clixsell.central.db.SchemaMigrator;
import com.clixsell.central.security.Signatures;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.MvcResult;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import javax.sql.DataSource;
import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.SecureRandom;
import java.time.Instant;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;

/**
 * The central service on a REAL PostgreSQL 16 server (disposable cluster from tools/central/pg_disposable.sh;
 * run with -Ppostgres and CLIXSELL_PG_URL / _USER / _PASSWORD set). Not a skip-when-missing test: without the
 * variables the context cannot start and the run fails.
 * Ordering T-O1…T-O6 (PLAN §3), financial conflict rules, Ed25519 / window / nonce / rotation / revocation,
 * concurrency, append-only history, and that no key material reaches the logs.
 */
@Tag("postgres")
@SpringBootTest
@AutoConfigureMockMvc
@ExtendWith(OutputCaptureExtension.class)
class CentralPostgresTest {

    @DynamicPropertySource
    static void pg(DynamicPropertyRegistry r) {
        r.add("spring.datasource.url", () -> System.getenv("CLIXSELL_PG_URL"));
        r.add("spring.datasource.username", () -> System.getenv("CLIXSELL_PG_USER"));
        r.add("spring.datasource.password", () -> System.getenv("CLIXSELL_PG_PASSWORD"));
    }

    @Autowired
    MockMvc mvc;
    @Autowired
    JdbcTemplate db;
    @Autowired
    DataSource ds;

    static final JsonMapper JSON = JsonMapper.builder().build();
    static final SecureRandom RND = new SecureRandom();
    static final String PATH = "/api/sync/v1/events";

    String inst;
    KeyPair key;
    String keyId = "store-key-0001";

    static String hex(int bytes) {
        byte[] b = new byte[bytes];
        RND.nextBytes(b);
        return HexFormat.of().formatHex(b);
    }

    @BeforeEach
    void freshInstallation() throws Exception {
        db.execute("TRUNCATE fx_sale_payments, ingest_audit, quarantined_events, entity_snapshots, financial_records, ingested_events, used_nonces, "
                + "installation_keys, installation_stores, installations");
        inst = hex(16);
        key = KeyPairGenerator.getInstance("Ed25519").generateKeyPair();
        assertThat(admin("register-installation", "--installation", inst, "--name", "Shared server")).isZero();
        assertThat(admin("add-store", "--installation", inst, "--store-id", "1", "--name", "Shini")).isZero();
        assertThat(admin("add-key", "--installation", inst, "--key-id", keyId, "--public-key", pub(key))).isZero();
    }

    static String pub(KeyPair kp) {
        return java.util.Base64.getEncoder().encodeToString(kp.getPublic().getEncoded());
    }

    int admin(String... args) {
        return CentralAdmin.run(ds, args, new PrintStream(new ByteArrayOutputStream()), new PrintStream(new ByteArrayOutputStream()));
    }

    String adminOut(String... args) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        CentralAdmin.run(ds, args, new PrintStream(out), new PrintStream(out));
        return out.toString(StandardCharsets.UTF_8);
    }

    // ── events ───────────────────────────────────────────────────────────────────────────────────
    record Ev(long outboxId, long prev, String eventId, long storeId, String entityType, long entityId, String eventType, String payload) {
        Map<String, Object> json() {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("outboxId", outboxId);
            m.put("prevOutboxId", prev);
            m.put("eventId", eventId);
            m.put("storeId", storeId);
            m.put("entityType", entityType);
            m.put("entityId", entityId);
            m.put("eventType", eventType);
            m.put("origin", "LIVE");
            m.put("createdAt", "2026-11-29T10:00:00Z");
            m.put("payload", payload);
            m.put("payloadHash", Signatures.sha256Hex(payload.getBytes(StandardCharsets.UTF_8)));
            return m;
        }

        Ev withPayload(String p) {
            return new Ev(outboxId, prev, eventId, storeId, entityType, entityId, eventType, p);
        }
    }

    static Ev sale(long id, long store, long saleId) {
        return new Ev(id, id - 1, hex(16), store, "SALE", saleId, "SALE_COMPLETED",
                "{\"schema\":1,\"sale\":{\"sale_id\":" + saleId + ",\"store_id\":" + store + ",\"total_minor\":1000}}");
    }

    static Ev product(long id, long store, long productId, int qty) {
        return new Ev(id, id - 1, hex(16), store, "PRODUCT", productId, "PRODUCT_UPSERT",
                "{\"product_id\":" + productId + ",\"store_id\":" + store + ",\"quantity\":" + qty + "}");
    }

    JsonNode send(List<Ev> events) throws Exception {
        return send(events, key, keyId, Instant.now().getEpochSecond(), hex(16), 200);
    }

    JsonNode send(List<Ev> events, KeyPair k, String kid, long ts, String nonce, int expect) throws Exception {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("installationId", inst);
        body.put("epoch", 1);
        List<Object> list = new ArrayList<>();
        for (Ev e : events) list.add(e.json());
        body.put("events", list);
        byte[] bytes = JSON.writeValueAsBytes(body);
        String sig = SignaturesTest.sign(k, Signatures.canonical("POST", PATH, inst, kid, ts, nonce, bytes));
        MvcResult r = mvc.perform(post(PATH).contentType(MediaType.APPLICATION_JSON).content(bytes)
                .header(Signatures.H_INSTALLATION, inst).header(Signatures.H_KEY_ID, kid)
                .header(Signatures.H_TIMESTAMP, String.valueOf(ts)).header(Signatures.H_NONCE, nonce)
                .header(Signatures.H_SIGNATURE, sig)).andReturn();
        assertThat(r.getResponse().getStatus()).as(r.getResponse().getContentAsString()).isEqualTo(expect);
        return JSON.readTree(r.getResponse().getContentAsByteArray());
    }

    long applied() {
        return db.queryForObject("SELECT last_applied_outbox_id FROM installations WHERE installation_id = ?", Long.class, inst);
    }

    long count(String table) {
        return db.queryForObject("SELECT COUNT(*) FROM " + table + " WHERE installation_id = ?", Long.class, inst);
    }

    // ── T-O1 … T-O6 ─────────────────────────────────────────────────────────────────────────────
    @Test
    void TO1_twoStoresInterleaved_appliedInOrder_storeKeptPerEvent() throws Exception {
        admin("add-store", "--installation", inst, "--store-id", "2", "--name", "Neshan");
        JsonNode r = send(List.of(sale(1, 1, 10), sale(2, 2, 10), sale(3, 1, 11), sale(4, 2, 11)));
        assertThat(r.get("lastApplied").asLong()).isEqualTo(4);
        assertThat(r.get("applied").asInt()).isEqualTo(4);
        assertThat(r.get("stop").isNull()).isTrue();
        assertThat(db.queryForList("SELECT store_id FROM ingested_events WHERE installation_id = ? ORDER BY outbox_id", Long.class, inst))
                .containsExactly(1L, 2L, 1L, 2L);
        // the same sale number in two stores: two different financial records, no cross-store collision
        assertThat(db.queryForObject("SELECT COUNT(*) FROM financial_records WHERE installation_id = ? AND entity_id = 10", Long.class, inst))
                .isEqualTo(2);
    }

    @Test
    void TO2_lostAck_resendOfTheSameBatch_onlyDuplicates_nothingTwice() throws Exception {
        List<Ev> batch = List.of(sale(1, 1, 10), product(2, 1, 5, 9), sale(3, 1, 11), product(4, 1, 5, 8));
        send(batch);
        for (int i = 0; i < 10; i++) {
            JsonNode r = send(batch);
            assertThat(r.get("duplicates").asInt()).isEqualTo(4);
            assertThat(r.get("applied").asInt()).isZero();
            assertThat(r.get("lastApplied").asLong()).isEqualTo(4);
        }
        assertThat(count("ingested_events")).isEqualTo(4);
        assertThat(count("financial_records")).isEqualTo(2);
        assertThat(db.queryForObject("SELECT payload->>'quantity' FROM entity_snapshots WHERE installation_id = ? AND entity_id = 5",
                String.class, inst)).isEqualTo("8");
    }

    @Test
    void TO3_eventsDuringAnOutage_continueFromTheAck() throws Exception {
        send(List.of(sale(1, 1, 10), sale(2, 1, 11), sale(3, 1, 12), sale(4, 1, 13)));
        JsonNode r = send(List.of(sale(5, 1, 14), sale(6, 1, 15), sale(7, 1, 16)));
        assertThat(r.get("lastApplied").asLong()).isEqualTo(7);
        assertThat(count("financial_records")).isEqualTo(7);
    }

    @Test
    void TO4_gap_stopsWithoutSkipping_storeResendsFromThePosition() throws Exception {
        send(List.of(sale(1, 1, 10), sale(2, 1, 11), sale(3, 1, 12), sale(4, 1, 13)));
        Ev five = sale(5, 1, 14), six = sale(6, 1, 15), seven = sale(7, 1, 16);
        JsonNode r = send(List.of(six, seven));
        assertThat(r.get("stop").get("code").asString()).isEqualTo("GAP");
        assertThat(r.get("lastApplied").asLong()).isEqualTo(4);
        assertThat(count("ingested_events")).isEqualTo(4);
        assertThat(send(List.of(five, six, seven)).get("lastApplied").asLong()).isEqualTo(7);
    }

    @Test
    void TO5_unregisteredStore_stopsTheWholeInstallationVisibly_resumesAfterRegistration() throws Exception {
        List<Ev> batch = List.of(sale(1, 1, 10), sale(2, 2, 10), sale(3, 1, 11), sale(4, 2, 11));
        JsonNode r = send(batch);
        assertThat(r.get("lastApplied").asLong()).isEqualTo(1);
        assertThat(r.get("stop").get("code").asString()).isEqualTo("STORE_NOT_REGISTERED");
        assertThat(r.get("stop").get("outboxId").asLong()).isEqualTo(2);
        // head-of-line block: store 1's event 3 waits too (never skipped), and the block is visible and audited
        assertThat(count("ingested_events")).isEqualTo(1);
        assertThat(adminOut("status", "--installation", inst)).contains("BLOCKED at outbox 2: STORE_NOT_REGISTERED");
        assertThat(db.queryForObject("SELECT error_code FROM ingest_audit WHERE installation_id = ? ORDER BY audit_id DESC LIMIT 1",
                String.class, inst)).isEqualTo("STORE_NOT_REGISTERED");
        admin("add-store", "--installation", inst, "--store-id", "2", "--name", "Neshan");
        r = send(batch.subList(1, 4));
        assertThat(r.get("lastApplied").asLong()).isEqualTo(4);
        assertThat(adminOut("status", "--installation", inst)).contains("not blocked");
    }

    @Test
    void TO6_knownEventWithChangedContent_quarantined_acceptedRecordUnchanged() throws Exception {
        Ev three = sale(3, 1, 12);
        send(List.of(sale(1, 1, 10), sale(2, 1, 11), three, sale(4, 1, 13)));
        String before = db.queryForObject("SELECT payload_hash FROM financial_records WHERE installation_id = ? AND entity_id = 12",
                String.class, inst);
        JsonNode r = send(List.of(three.withPayload("{\"schema\":1,\"sale\":{\"sale_id\":12,\"store_id\":1,\"total_minor\":1}}")));
        assertThat(r.get("quarantined").get(0).asLong()).isEqualTo(3);
        assertThat(r.get("lastApplied").asLong()).isEqualTo(4);
        assertThat(db.queryForObject("SELECT payload_hash FROM financial_records WHERE installation_id = ? AND entity_id = 12",
                String.class, inst)).isEqualTo(before);
        assertThat(count("quarantined_events")).isEqualTo(1);
        assertThat(adminOut("status", "--installation", inst)).contains("quarantined for review: 1");
    }

    // ── financial conflicts ─────────────────────────────────────────────────────────────────────
    @Test
    void aNewEventForAnAlreadyRecordedSale_notApplied_notAcknowledged_positionUnchanged() throws Exception {
        send(List.of(sale(1, 1, 10)));
        Ev conflicting = new Ev(2, 1, hex(16), 1, "SALE", 10, "SALE_COMPLETED",
                "{\"schema\":1,\"sale\":{\"sale_id\":10,\"store_id\":1,\"total_minor\":999}}");
        JsonNode r = send(List.of(conflicting, sale(3, 1, 11)));
        assertThat(r.get("stop").get("code").asString()).isEqualTo("FINANCIAL_CONFLICT");
        assertThat(r.get("lastApplied").asLong()).isEqualTo(1);
        assertThat(count("ingested_events")).isEqualTo(1);
        assertThat(db.queryForObject("SELECT payload->'sale'->>'total_minor' FROM financial_records WHERE installation_id = ?",
                String.class, inst)).isEqualTo("1000");
    }

    @Test
    void invalidOrTamperedEvents_stopTheStream_nothingApplied() throws Exception {
        Ev good = sale(1, 1, 10);
        // a hash that does not belong to the payload: HASH_MISMATCH
        JsonNode r = sendRaw(List.of(withHash(good, "0".repeat(64))));
        assertThat(r.get("stop").get("code").asString()).isEqualTo("HASH_MISMATCH");
        r = send(List.of(new Ev(1, 0, hex(16), 1, "SALE", 10, "NOT_A_TYPE", "{}")));
        assertThat(r.get("stop").get("code").asString()).isEqualTo("INVALID_EVENT");
        r = send(List.of(new Ev(1, 0, hex(16), 1, "SALE", 10, "SALE_COMPLETED", "[1,2]")));
        assertThat(r.get("stop").get("code").asString()).isEqualTo("INVALID_EVENT");
        // the event claims store 1 but its payload is store 2's sale
        r = send(List.of(new Ev(1, 0, hex(16), 1, "SALE", 10, "SALE_COMPLETED", "{\"sale\":{\"sale_id\":10,\"store_id\":2}}")));
        assertThat(r.get("stop").get("code").asString()).isEqualTo("STORE_MISMATCH");
        assertThat(count("ingested_events")).isZero();
        assertThat(applied()).isZero();
        assertThat(send(List.of(good)).get("lastApplied").asLong()).isEqualTo(1);
    }

    Map<String, Object> withHash(Ev e, String hash) {
        Map<String, Object> m = e.json();
        m.put("payloadHash", hash);
        return m;
    }

    JsonNode sendRaw(List<Map<String, Object>> events) throws Exception {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("installationId", inst);
        body.put("epoch", 1);
        body.put("events", events);
        byte[] bytes = JSON.writeValueAsBytes(body);
        long ts = Instant.now().getEpochSecond();
        String nonce = hex(16);
        String sig = SignaturesTest.sign(key, Signatures.canonical("POST", PATH, inst, keyId, ts, nonce, bytes));
        MvcResult r = mvc.perform(post(PATH).contentType(MediaType.APPLICATION_JSON).content(bytes)
                .header(Signatures.H_INSTALLATION, inst).header(Signatures.H_KEY_ID, keyId)
                .header(Signatures.H_TIMESTAMP, String.valueOf(ts)).header(Signatures.H_NONCE, nonce)
                .header(Signatures.H_SIGNATURE, sig)).andReturn();
        return JSON.readTree(r.getResponse().getContentAsByteArray());
    }

    // ── security ────────────────────────────────────────────────────────────────────────────────
    @Test
    void signatureWindowNonceRotationRevocation(CapturedOutput output) throws Exception {
        long now = Instant.now().getEpochSecond();
        KeyPair stranger = KeyPairGenerator.getInstance("Ed25519").generateKeyPair();
        assertThat(send(List.of(), stranger, keyId, now, hex(16), 401).get("error").asString()).isEqualTo("AUTH_BAD_SIGNATURE");
        assertThat(send(List.of(), key, "unknown-key-9", now, hex(16), 401).get("error").asString()).isEqualTo("AUTH_UNKNOWN_KEY");
        assertThat(send(List.of(), key, keyId, now - 301, hex(16), 401).get("error").asString()).isEqualTo("AUTH_CLOCK_WINDOW");
        assertThat(send(List.of(), key, keyId, now + 301, hex(16), 401).get("error").asString()).isEqualTo("AUTH_CLOCK_WINDOW");
        String nonce = hex(16);
        send(List.of(sale(1, 1, 10)), key, keyId, now, nonce, 200);
        assertThat(send(List.of(sale(1, 1, 10)), key, keyId, now, nonce, 401).get("error").asString()).isEqualTo("AUTH_REPLAY");
        assertThat(db.queryForObject("SELECT COUNT(*) FROM used_nonces WHERE installation_id = ? AND nonce = ?", Long.class, inst, nonce))
                .isEqualTo(1);
        // rotation: new key registered as ROTATING; the first good request with it retires the old key
        KeyPair next = KeyPairGenerator.getInstance("Ed25519").generateKeyPair();
        assertThat(adminOut("add-key", "--installation", inst, "--key-id", "store-key-0002", "--public-key", pub(next), "--rotating"))
                .contains(Signatures.fingerprint(pub(next)));
        send(List.of(), key, keyId, now, hex(16), 200); // the old key still works during rotation
        send(List.of(sale(2, 1, 11)), next, "store-key-0002", now, hex(16), 200);
        assertThat(db.queryForObject("SELECT status FROM installation_keys WHERE installation_id = ? AND key_id = ?", String.class, inst, keyId))
                .isEqualTo("REVOKED");
        assertThat(send(List.of(), key, keyId, now, hex(16), 401).get("error").asString()).isEqualTo("AUTH_KEY_REVOKED");
        // revoking the installation stops every key
        admin("revoke-installation", "--installation", inst);
        assertThat(send(List.of(), next, "store-key-0002", now, hex(16), 401).get("error").asString()).isEqualTo("AUTH_INSTALLATION_REVOKED");
        assertThat(applied()).isEqualTo(2);
        // logs: request ids, codes, ranges — never keys, signatures or payloads
        String logs = output.getAll();
        assertThat(logs).contains("AUTH_REPLAY").contains("installation=" + inst);
        assertThat(logs).doesNotContain(pub(key)).doesNotContain(pub(next)).doesNotContain("total_minor")
                .doesNotContain(java.util.Base64.getEncoder().encodeToString(key.getPrivate().getEncoded()))
                .doesNotContain(Signatures.H_SIGNATURE);
        assertThat(db.queryForObject("SELECT COUNT(*) FROM ingest_audit WHERE installation_id = ? AND result = 'REFUSED'", Long.class, inst))
                .isGreaterThanOrEqualTo(7);
    }

    @Test
    void concurrentSendersOfTheSameBatch_eachEventAppliedExactlyOnce() throws Exception {
        List<Ev> batch = new ArrayList<>();
        for (int i = 1; i <= 40; i++) batch.add(i % 2 == 0 ? sale(i, 1, i) : product(i, 1, 7, 100 - i));
        ExecutorService pool = Executors.newFixedThreadPool(8);
        try {
            List<Future<JsonNode>> all = new ArrayList<>();
            for (int t = 0; t < 8; t++) all.add(pool.submit((Callable<JsonNode>) () -> send(batch)));
            int applied = 0;
            for (Future<JsonNode> f : all) applied += f.get().get("applied").asInt();
            assertThat(applied).isEqualTo(40);
        } finally {
            pool.shutdown();
        }
        assertThat(applied()).isEqualTo(40);
        assertThat(count("ingested_events")).isEqualTo(40);
        assertThat(count("financial_records")).isEqualTo(20);
        assertThat(db.queryForObject("SELECT payload->>'quantity' FROM entity_snapshots WHERE installation_id = ? AND entity_id = 7",
                String.class, inst)).isEqualTo("61");
    }

    @Test
    void acceptedHistoryIsAppendOnly_positionNeverMovesBack_schemaRunsOnce() throws Exception {
        send(List.of(sale(1, 1, 10), product(2, 1, 5, 3)));
        assertThatThrownBy(() -> db.update("UPDATE ingested_events SET payload_hash = ? WHERE installation_id = ?", "0".repeat(64), inst))
                .hasMessageContaining("CENTRAL_RECORD_IMMUTABLE");
        assertThatThrownBy(() -> db.update("DELETE FROM financial_records WHERE installation_id = ?", inst))
                .hasMessageContaining("CENTRAL_RECORD_IMMUTABLE");
        assertThatThrownBy(() -> db.update("UPDATE installations SET last_applied_outbox_id = 1 WHERE installation_id = ?", inst))
                .hasMessageContaining("CENTRAL_APPLIED_BACKWARDS");
        SchemaMigrator.migrate(ds);
        assertThat(db.queryForObject("SELECT COUNT(*) FROM central_schema_version", Long.class)).isEqualTo(2); // C1, C2
        String real = db.queryForObject("SELECT sha256 FROM central_schema_version WHERE version = 'C1__core'", String.class);
        db.update("UPDATE central_schema_version SET sha256 = ? WHERE version = 'C1__core'", "f".repeat(64));
        try {
            assertThatThrownBy(() -> SchemaMigrator.migrate(ds)).hasMessageContaining("was changed after it was applied");
        } finally {
            db.update("UPDATE central_schema_version SET sha256 = ? WHERE version = 'C1__core'", real);
        }
    }

    @Test
    void epochMismatchAndOversizedBatch_refusedWithoutApplying() throws Exception {
        db.update("UPDATE installations SET epoch = 2 WHERE installation_id = ?", inst);
        JsonNode r = send(List.of(sale(1, 1, 10)));
        assertThat(r.get("stop").get("code").asString()).isEqualTo("EPOCH_MISMATCH");
        assertThat(count("ingested_events")).isZero();
        db.update("UPDATE installations SET epoch = 1 WHERE installation_id = ?", inst);
        List<Ev> big = new ArrayList<>();
        for (int i = 1; i <= 501; i++) big.add(product(i, 1, i, 1));
        assertThat(send(big).get("stop").get("code").asString()).isEqualTo("BATCH_TOO_LARGE");
        assertThat(count("ingested_events")).isZero();
    }

    // ── C2: foreign-cash sales (local V10, SALE_COMPLETED schema 2) ───────────────────────────────
    /** A schema 2 payload as the store seals it: 200.00 ILS due, 100.00 USD at the TEST rate 3.20 = 320.00, change 120.00. */
    static String fxPayload(long store, long saleId, long converted, long change, String basis, Object publishedId) {
        return ("{\"schema\":2,\"sale\":{\"sale_id\":%d,\"store_id\":%d,\"status\":\"COMPLETED\",\"total\":\"200\","
                + "\"shift_id\":7,\"rounding_minor\":0,\"cash_currency\":\"USD\"},\"items\":[],"
                + "\"payment\":{\"payment_id\":1,\"payment_method\":\"CASH\",\"amount\":\"200\",\"payment_status\":\"PAID\","
                + "\"paid_at\":\"2026-11-29T10:00:00\",\"tendered_minor\":%d,\"change_minor\":%d},\"receipt\":null,"
                + "\"fx\":{\"sale_id\":%d,\"store_id\":%d,\"shift_id\":7,\"currency\":\"USD\",\"tendered_foreign_minor\":10000,"
                + "\"applied_rate_id\":3,\"ils_per_unit_ppm\":3200000,\"rate_basis\":\"%s\",\"rate_business_date\":\"2026-11-29\","
                + "\"rate_source_text\":\"MANUAL by test.admin\",\"published_rate_id\":%s,\"converted_ils_minor\":%d,"
                + "\"payable_ils_minor\":20000,\"change_ils_minor\":%d,\"created_at\":\"2026-11-29T10:00:00Z\"}}")
                .formatted(saleId, store, converted, change, saleId, store, basis, publishedId, converted, change);
    }

    static Ev fxSale(long id, long store, long saleId, String payload) {
        return new Ev(id, id - 1, hex(16), store, "SALE", saleId, "SALE_COMPLETED", payload);
    }

    @Test
    void foreignCashSale_validatedAndRecordedWithItsLockedRate_onceOnly() throws Exception {
        JsonNode r = send(List.of(fxSale(1, 1, 10, fxPayload(1, 10, 32000, 12000, "MANUAL", "null")), sale(2, 1, 11)));
        assertThat(r.get("lastApplied").asLong()).isEqualTo(2);
        Map<String, Object> row = db.queryForMap("SELECT * FROM fx_sale_payments WHERE installation_id = ?", inst);
        assertThat(row).containsEntry("currency", "USD").containsEntry("tendered_foreign_minor", 10000L)
                .containsEntry("ils_per_unit_ppm", 3200000L).containsEntry("converted_ils_minor", 32000L)
                .containsEntry("payable_ils_minor", 20000L).containsEntry("change_ils_minor", 12000L).containsEntry("sale_id", 10L);
        assertThat(count("fx_sale_payments")).isEqualTo(1); // the ILS sale (schema 1) has none
        // a resend is a duplicate: nothing twice
        JsonNode again = send(List.of(fxSale(1, 1, 10, fxPayload(1, 10, 32000, 12000, "MANUAL", "null"))));
        assertThat(again.get("duplicates").asInt() + again.get("quarantined").size()).isEqualTo(1);
        assertThat(count("fx_sale_payments")).isEqualTo(1);
        assertThatThrownBy(() -> db.update("UPDATE fx_sale_payments SET change_ils_minor = 0 WHERE installation_id = ?", inst))
                .hasMessageContaining("CENTRAL_RECORD_IMMUTABLE");
        // the database itself refuses a wrong conversion
        assertThatThrownBy(() -> db.update("INSERT INTO fx_sale_payments (installation_id, store_id, sale_id, currency, "
                + "tendered_foreign_minor, ils_per_unit_ppm, rate_basis, rate_business_date, applied_rate_id, rate_source_text, "
                + "converted_ils_minor, payable_ils_minor, change_ils_minor, outbox_id) VALUES (?, 1, 11, 'USD', 10000, 3200000, "
                + "'MANUAL', '2026-11-29', 3, 'MANUAL x', 32001, 20000, 12001, 2)", inst)).hasMessageContaining("check constraint");
    }

    @Test
    void invalidForeignCashPayloads_stopTheStream_nothingApplied() throws Exception {
        String[][] bad = {
                {fxPayload(1, 10, 32001, 12001, "MANUAL", "null"), "INVALID_FX"},              // not the exact conversion
                {fxPayload(1, 10, 32000, 12010, "MANUAL", "null"), "INVALID_FX"},              // change ≠ converted − due
                {fxPayload(1, 10, 32000, 12000, "POLICY_AUTO", "null"), "INVALID_FX"},         // automatic rate without its source
                {fxPayload(1, 10, 32000, 12000, "MANUAL", "5"), "INVALID_FX"},                 // manual rate claiming a source
                {fxPayload(1, 10, 32000, 12000, "MANUAL", "null").replace("\"tendered_minor\":32000", "\"tendered_minor\":31000"),
                        "INVALID_FX"},                                                               // payment disagrees
                {fxPayload(1, 10, 32000, 12000, "MANUAL", "null").replace(",\"fx\":{", ",\"fx_\":{"), "INVALID_FX"}, // fx missing
                {fxPayload(1, 10, 32000, 12000, "MANUAL", "null").replace("\"schema\":2", "\"schema\":1"), "INVALID_FX"},
                {fxPayload(1, 10, 32000, 12000, "MANUAL", "null").replace("\"schema\":2", "\"schema\":3"), "UNSUPPORTED_SCHEMA"},
                {"{\"schema\":1,\"sale\":{\"sale_id\":10,\"store_id\":1,\"cash_currency\":\"USD\"}}", "INVALID_FX"},
        };
        for (String[] b : bad) {
            JsonNode r = send(List.of(fxSale(1, 1, 10, b[0])));
            assertThat(r.get("stop").get("code").asString()).as(b[0]).isEqualTo(b[1]);
            assertThat(applied()).isZero();
            assertThat(count("ingested_events")).isZero();
            assertThat(count("fx_sale_payments")).isZero();
        }
        assertThat(send(List.of(fxSale(1, 1, 10, fxPayload(1, 10, 32000, 12000, "POLICY_AUTO", "4")))).get("lastApplied").asLong())
                .isEqualTo(1);
    }
}
