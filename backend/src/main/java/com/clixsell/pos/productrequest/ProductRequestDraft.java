package com.clixsell.pos.productrequest;

/**
 * What a cashier sends. Every text field is free text (possibly pre-filled from an AI recognition and then
 * edited by the cashier), so it is untrusted until {@link ProductRequestValidator} has cleaned it.
 * There is deliberately no price, cost, stock or product id field: the cashier cannot set them.
 */
public record ProductRequestDraft(
        String clientRequestId,
        String name,
        String nameEn,
        String brand,
        String category,
        String size,
        String flavor,
        String barcode,
        String note,
        Source source) {

    /** Where the suggestion came from. */
    public enum Source { PHOTO_AI, BARCODE_SCAN, MANUAL }
}
