package com.clixsell.pos.productrequest;

import org.junit.jupiter.api.Test;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.jdbc.UncategorizedSQLException;
import org.sqlite.SQLiteErrorCode;
import org.sqlite.SQLiteException;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * The packaged server received the UNIQUE failure of a parallel identical submission as UncategorizedSQLException
 * (E2E suite "product-requests": 4 rapid identical submits gave one HTTP 500). Such a failure must be treated as the
 * race it is (answered as a replay), while trigger rules and other errors are never mistaken for it.
 */
class ProductRequestConstraintTest {

    private static UncategorizedSQLException wrapped(SQLiteErrorCode code) {
        return new UncategorizedSQLException("insert", "INSERT INTO product_requests ...", new SQLiteException("constraint", code));
    }

    @Test
    void uniqueFailureWrappedAsUncategorizedIsAConstraintViolation() {
        assertTrue(ProductRequestService.isConstraintViolation(wrapped(SQLiteErrorCode.SQLITE_CONSTRAINT_UNIQUE)));
        assertTrue(ProductRequestService.isConstraintViolation(wrapped(SQLiteErrorCode.SQLITE_CONSTRAINT_PRIMARYKEY)));
        assertTrue(ProductRequestService.isConstraintViolation(new DataIntegrityViolationException("dup")));
    }

    @Test
    void triggerRulesAndOtherErrorsAreNot() {
        assertFalse(ProductRequestService.isConstraintViolation(wrapped(SQLiteErrorCode.SQLITE_CONSTRAINT_TRIGGER)));
        assertFalse(ProductRequestService.isConstraintViolation(wrapped(SQLiteErrorCode.SQLITE_BUSY)));
        assertFalse(ProductRequestService.isConstraintViolation(new IllegalStateException("x")));
    }
}
