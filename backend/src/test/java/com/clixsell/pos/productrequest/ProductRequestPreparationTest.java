package com.clixsell.pos.productrequest;

import com.clixsell.pos.productrequest.ProductRequestPolicy.Actor;
import com.clixsell.pos.productrequest.ProductRequestPolicy.Decision;
import com.clixsell.pos.productrequest.ProductRequestPolicy.Target;
import com.clixsell.pos.user.Role;
import org.junit.jupiter.api.Test;

import java.lang.reflect.RecordComponent;
import java.util.Arrays;
import java.util.List;

import static com.clixsell.pos.productrequest.ProductRequestStatus.*;
import static org.junit.jupiter.api.Assertions.*;

/** Schema-free preparation for product requests: validation, life cycle and the permission matrix. */
class ProductRequestPreparationTest {

    private static ProductRequestDraft draft(String name, String barcode) {
        return new ProductRequestDraft("req-0001-abcd", name, "Rani Peach", "Rani", "Juice", "240ml",
                "Peach", barcode, "Seen on shelf 3", ProductRequestDraft.Source.PHOTO_AI);
    }

    @Test
    void validDraftIsCleanedNotChanged() {
        var r = ProductRequestValidator.validate(draft("  عصير راني\u202E  خوخ ", "6291003001234"));
        assertTrue(r.ok(), r.errors().toString());
        assertEquals("عصير راني خوخ", r.draft().name(), "bidi override removed and spaces collapsed");
        assertEquals("6291003001234", r.draft().barcode());
        assertEquals("240ml", r.draft().size());
    }

    @Test
    void draftHasNoPriceCostStockOrProductId() {
        List<String> fields = Arrays.stream(ProductRequestDraft.class.getRecordComponents())
                .map(RecordComponent::getName).map(String::toLowerCase).toList();
        for (String forbidden : List.of("price", "cost", "stock", "quantity", "productid")) {
            assertTrue(fields.stream().noneMatch(f -> f.contains(forbidden)), "a cashier must not send " + forbidden);
        }
    }

    @Test
    void requiredAndInvalidFieldsAreReported() {
        var r = ProductRequestValidator.validate(new ProductRequestDraft("short", "  \u200B ", null, null, null,
                null, null, "12AB5678", null, null));
        assertFalse(r.ok());
        assertNull(r.draft());
        assertTrue(r.errors().containsAll(List.of("clientRequestId:invalid", "name:required", "barcode:invalid",
                "source:required")), r.errors().toString());
        assertEquals("draft:missing", ProductRequestValidator.validate(null).errors().get(0));
    }

    @Test
    void tooLongValuesAreRefusedNotTruncated() {
        String longName = "x".repeat(ProductRequestValidator.NAME_MAX + 1);
        var r = ProductRequestValidator.validate(draft(longName, null));
        assertEquals(List.of("name:tooLong"), r.errors());
        var exact = ProductRequestValidator.validate(draft("y".repeat(ProductRequestValidator.NAME_MAX), null));
        assertTrue(exact.ok());
    }

    @Test
    void barcodeRules() {
        assertTrue(ProductRequestValidator.validate(draft("A", "12345678")).ok());
        assertTrue(ProductRequestValidator.validate(draft("A", "")).ok(), "empty barcode = none");
        assertNull(ProductRequestValidator.validate(draft("A", "   ")).draft().barcode());
        assertFalse(ProductRequestValidator.validate(draft("A", "1234567")).ok(), "7 digits");
        assertFalse(ProductRequestValidator.validate(draft("A", "123456789012345")).ok(), "15 digits");
        assertFalse(ProductRequestValidator.validate(draft("A", "١٢٣٤٥٦٧٨")).ok(), "Arabic-Indic digits are not stored");
    }

    @Test
    void lifeCycle() {
        assertTrue(PENDING.canMoveTo(APPROVED));
        assertTrue(PENDING.canMoveTo(REJECTED));
        assertTrue(PENDING.canMoveTo(CANCELED));
        assertFalse(PENDING.canMoveTo(PENDING));
        for (ProductRequestStatus f : List.of(APPROVED, REJECTED, CANCELED)) {
            assertTrue(f.isFinal());
            for (ProductRequestStatus t : ProductRequestStatus.values()) assertFalse(f.canMoveTo(t), f + "->" + t);
        }
    }

    private static final Actor SYS = new Actor(1, Role.SYSTEM_ADMIN, null);
    private static final Actor ADMIN = new Actor(2, Role.STORE_ADMIN, 10L);
    private static final Actor CASHIER = new Actor(3, Role.CASHIER, 10L);
    private static final Actor OTHER_CASHIER = new Actor(4, Role.CASHIER, 10L);
    private static final Actor ADMIN_B = new Actor(5, Role.STORE_ADMIN, 20L);

    @Test
    void permissionMatrix() {
        Target mine = new Target(10, 3, PENDING);
        assertEquals(Decision.FORBIDDEN, ProductRequestPolicy.submit(SYS));
        assertEquals(Decision.ALLOW, ProductRequestPolicy.submit(ADMIN));
        assertEquals(Decision.ALLOW, ProductRequestPolicy.submit(CASHIER));
        assertEquals(Decision.FORBIDDEN, ProductRequestPolicy.listStore(CASHIER));
        assertEquals(Decision.ALLOW, ProductRequestPolicy.listStore(ADMIN));
        assertEquals(Decision.FORBIDDEN, ProductRequestPolicy.listStore(SYS));

        assertEquals(Decision.ALLOW, ProductRequestPolicy.view(CASHIER, mine));
        assertEquals(Decision.ALLOW, ProductRequestPolicy.view(ADMIN, mine));
        assertEquals(Decision.NOT_FOUND, ProductRequestPolicy.view(OTHER_CASHIER, mine), "another cashier's request is hidden");
        assertEquals(Decision.NOT_FOUND, ProductRequestPolicy.view(ADMIN_B, mine), "other store = 404, not 403");
        assertEquals(Decision.FORBIDDEN, ProductRequestPolicy.view(SYS, mine));

        assertEquals(Decision.ALLOW, ProductRequestPolicy.decide(ADMIN, mine, APPROVED));
        assertEquals(Decision.FORBIDDEN, ProductRequestPolicy.decide(CASHIER, mine, APPROVED), "a cashier never approves");
        assertEquals(Decision.NOT_FOUND, ProductRequestPolicy.decide(ADMIN_B, mine, REJECTED));
        assertEquals(Decision.CONFLICT, ProductRequestPolicy.decide(ADMIN, new Target(10, 3, APPROVED), REJECTED));
        assertThrows(IllegalArgumentException.class, () -> ProductRequestPolicy.decide(ADMIN, mine, CANCELED));

        assertEquals(Decision.ALLOW, ProductRequestPolicy.cancel(CASHIER, mine));
        assertEquals(Decision.FORBIDDEN, ProductRequestPolicy.cancel(ADMIN, mine), "only the owner cancels");
        assertEquals(Decision.CONFLICT, ProductRequestPolicy.cancel(CASHIER, new Target(10, 3, REJECTED)));
        assertEquals(Decision.NOT_FOUND, ProductRequestPolicy.cancel(OTHER_CASHIER, mine));
    }

    /**
     * Replaces the former "V11 forbidden" guard (owner approval for an isolated branch): V11 exists exactly once, it is
     * the newest migration, it is strictly additive (no ALTER, DROP, rename or DELETE of anything existing) and no
     * historical migration file changed name.
     */
    @Test
    void v11IsTheOnlyNewMigrationAndIsStrictlyAdditive() throws Exception {
        var main = backendDir().resolve("src/main");
        List<String> names;
        try (var mig = java.nio.file.Files.walk(main)) {
            names = mig.map(p -> p.getFileName().toString()).filter(n -> n.matches("V\\d+__.*\\.(java|sql)")).sorted().toList();
        }
        assertEquals(List.of("V10__multi_currency.java", "V11__product_requests.java", "V1__initial_schema.sql", "V2__multi_store.java",
                "V3__sales.sql", "V4__cost_price.java", "V5__guardian_mode.java", "V6__purchase_orders.java", "V7__store_operations.java",
                "V8__sync_outbox.java", "V9__user_email.java"), names, "exactly V1..V11; no V12, no renamed history");
        String v11 = java.nio.file.Files.readString(main.resolve("java/db/migration/V11__product_requests.java"));
        String steps = v11.substring(v11.indexOf("static final List<String> STEPS"), v11.indexOf("public static int stepCount()"));
        for (String forbidden : List.of("ALTER TABLE", "DROP ", "RENAME", "DELETE FROM", "INSERT INTO", "UPDATE products", "UPDATE users")) {
            assertFalse(steps.toUpperCase(java.util.Locale.ROOT).contains(forbidden), "V11 must stay additive: found " + forbidden);
        }
        assertTrue(steps.contains("CREATE TABLE product_requests") && steps.contains("CREATE TABLE product_request_events"));
        assertEquals(2, steps.split("CREATE TABLE ").length - 1, "exactly two new tables");
    }

    /** Tests run in backend/target/test-work; find the backend folder (the one holding pom.xml). */
    private static java.nio.file.Path backendDir() {
        var d = java.nio.file.Path.of(System.getProperty("user.dir")).toAbsolutePath();
        while (d != null && !java.nio.file.Files.exists(d.resolve("pom.xml"))) d = d.getParent();
        assertNotNull(d, "backend folder not found");
        return d;
    }
}
