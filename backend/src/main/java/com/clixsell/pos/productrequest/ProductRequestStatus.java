package com.clixsell.pos.productrequest;

import java.util.EnumSet;
import java.util.Set;

/** Life cycle of a product request. APPROVED, REJECTED and CANCELED are final. */
public enum ProductRequestStatus {
    PENDING,
    APPROVED,
    REJECTED,
    CANCELED;

    /** The statuses this one may move to (empty for a final status). */
    public Set<ProductRequestStatus> next() {
        return this == PENDING ? EnumSet.of(APPROVED, REJECTED, CANCELED) : EnumSet.noneOf(ProductRequestStatus.class);
    }

    public boolean canMoveTo(ProductRequestStatus target) {
        return target != null && next().contains(target);
    }

    public boolean isFinal() {
        return next().isEmpty();
    }
}
