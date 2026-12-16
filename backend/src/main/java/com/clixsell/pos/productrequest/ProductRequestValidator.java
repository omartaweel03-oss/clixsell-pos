package com.clixsell.pos.productrequest;

import com.clixsell.pos.ai.RecognitionParser;
import com.clixsell.pos.product.BarcodeForms;

import java.util.ArrayList;
import java.util.List;

/**
 * Cleans and checks a {@link ProductRequestDraft}. Pure function: no database, no clock, no network.
 * Text is cleaned the same way as AI recognition output (control and bidi characters removed, spaces
 * collapsed); then the length limits of the V11 design are enforced. A value longer than its limit is an
 * error rather than being cut silently, so the cashier sees what was refused.
 */
public final class ProductRequestValidator {

    public static final int NAME_MAX = 120;
    public static final int BRAND_MAX = 60;
    public static final int CATEGORY_MAX = 60;
    public static final int SIZE_MAX = 30;
    public static final int FLAVOR_MAX = 60;
    public static final int NOTE_MAX = 300;
    /** clientRequestId: 8–64 characters of letters, digits, '-' or '_' (a UUID fits). */
    private static final String CLIENT_ID = "[A-Za-z0-9_-]{8,64}";

    private ProductRequestValidator() {
    }

    /** Result: the cleaned draft when there are no errors; otherwise the list of error codes (field:reason). */
    public record Result(ProductRequestDraft draft, List<String> errors) {
        public boolean ok() {
            return errors.isEmpty();
        }
    }

    public static Result validate(ProductRequestDraft in) {
        List<String> errors = new ArrayList<>();
        if (in == null) return new Result(null, List.of("draft:missing"));

        String clientId = in.clientRequestId();
        if (clientId == null || !clientId.matches(CLIENT_ID)) errors.add("clientRequestId:invalid");

        String name = text(in.name(), NAME_MAX, "name", errors);
        if (name == null && errors.stream().noneMatch(e -> e.startsWith("name:"))) errors.add("name:required");
        String nameEn = text(in.nameEn(), NAME_MAX, "nameEn", errors);
        String brand = text(in.brand(), BRAND_MAX, "brand", errors);
        String category = text(in.category(), CATEGORY_MAX, "category", errors);
        String size = text(in.size(), SIZE_MAX, "size", errors);
        String flavor = text(in.flavor(), FLAVOR_MAX, "flavor", errors);
        String note = text(in.note(), NOTE_MAX, "note", errors);

        String barcode = in.barcode() == null ? null : in.barcode().strip();
        if (barcode != null && barcode.isEmpty()) barcode = null;
        if (barcode != null && !BarcodeForms.isProductBarcode(barcode)) errors.add("barcode:invalid");

        if (in.source() == null) errors.add("source:required");

        if (!errors.isEmpty()) return new Result(null, List.copyOf(errors));
        return new Result(new ProductRequestDraft(clientId, name, nameEn, brand, category, size, flavor,
                barcode, note, in.source()), List.of());
    }

    /** Cleaned text, or null when empty. Adds "field:tooLong" when the cleaned text exceeds max. */
    private static String text(String raw, int max, String field, List<String> errors) {
        if (raw == null) return null;
        // Clean with head-room so an over-long value is detected instead of silently truncated.
        String cleaned = RecognitionParser.clean(raw, max + 1);
        if (cleaned == null) return null;
        if (cleaned.length() > max) {
            errors.add(field + ":tooLong");
            return null;
        }
        return cleaned;
    }
}
