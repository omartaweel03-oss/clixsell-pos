package com.clixsell.pos.productrequest;

import com.clixsell.pos.user.Role;

import java.util.Objects;

/**
 * The permission matrix of the product-request design, as a pure function so it can be tested in full.
 * Store identity always comes from the signed-in session, never from the request body.
 *
 * <pre>
 *                           SYSTEM_ADMIN  STORE_ADMIN (own store)  CASHIER (own store)  other store
 *   submit                  FORBIDDEN     ALLOW                    ALLOW                —
 *   list own requests       FORBIDDEN     ALLOW                    ALLOW                —
 *   cancel (PENDING, owner) FORBIDDEN     ALLOW (owner)            ALLOW (owner)        NOT_FOUND
 *   list store requests     FORBIDDEN     ALLOW                    FORBIDDEN            —
 *   view one / its photo    FORBIDDEN     ALLOW                    ALLOW (owner only)   NOT_FOUND
 *   approve / reject        FORBIDDEN     ALLOW                    FORBIDDEN            NOT_FOUND
 * </pre>
 */
public final class ProductRequestPolicy {

    public enum Decision { ALLOW, FORBIDDEN, NOT_FOUND, CONFLICT }

    /** Who is acting (from the session). storeId is null for SYSTEM_ADMIN. */
    public record Actor(long userId, Role role, Long storeId) {
    }

    /** The request being acted on. */
    public record Target(long storeId, long requestedBy, ProductRequestStatus status) {
    }

    private ProductRequestPolicy() {
    }

    public static Decision submit(Actor a) {
        return storeStaff(a) ? Decision.ALLOW : Decision.FORBIDDEN;
    }

    public static Decision listOwn(Actor a) {
        return storeStaff(a) ? Decision.ALLOW : Decision.FORBIDDEN;
    }

    public static Decision listStore(Actor a) {
        return a != null && a.role() == Role.STORE_ADMIN && a.storeId() != null ? Decision.ALLOW : Decision.FORBIDDEN;
    }

    public static Decision view(Actor a, Target t) {
        if (!storeStaff(a)) return Decision.FORBIDDEN;
        if (!sameStore(a, t)) return Decision.NOT_FOUND;
        if (a.role() == Role.STORE_ADMIN || t.requestedBy() == a.userId()) return Decision.ALLOW;
        // A cashier asking for another cashier's request in the same store: hide it as well.
        return Decision.NOT_FOUND;
    }

    public static Decision cancel(Actor a, Target t) {
        Decision v = view(a, t);
        if (v != Decision.ALLOW) return v;
        if (t.requestedBy() != a.userId()) return Decision.FORBIDDEN;
        return t.status().canMoveTo(ProductRequestStatus.CANCELED) ? Decision.ALLOW : Decision.CONFLICT;
    }

    public static Decision decide(Actor a, Target t, ProductRequestStatus outcome) {
        if (outcome != ProductRequestStatus.APPROVED && outcome != ProductRequestStatus.REJECTED) {
            throw new IllegalArgumentException("outcome must be APPROVED or REJECTED");
        }
        if (!storeStaff(a)) return Decision.FORBIDDEN;
        if (!sameStore(a, t)) return Decision.NOT_FOUND;
        if (a.role() != Role.STORE_ADMIN) return Decision.FORBIDDEN;
        return t.status().canMoveTo(outcome) ? Decision.ALLOW : Decision.CONFLICT;
    }

    private static boolean storeStaff(Actor a) {
        return a != null && a.storeId() != null && (a.role() == Role.STORE_ADMIN || a.role() == Role.CASHIER);
    }

    private static boolean sameStore(Actor a, Target t) {
        return t != null && Objects.equals(a.storeId(), t.storeId());
    }
}
