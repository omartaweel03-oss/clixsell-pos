package com.clixsell.pos.common;

import com.clixsell.pos.auth.LoginFailedException;
import com.clixsell.pos.product.DuplicateBarcodeException;
import com.clixsell.pos.product.ProductNotFoundException;
import com.clixsell.pos.sale.InsufficientStockException;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.http.converter.HttpMessageNotReadableException;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;
import org.springframework.web.method.annotation.MethodArgumentTypeMismatchException;

import java.util.Map;

/**
 * Turns business and request errors into clear JSON error responses.
 * (401 "not logged in" and 403 "wrong role" are written by SecurityConfig.)
 */
@RestControllerAdvice
public class ApiExceptionHandler {

    /** Product, store and user validation errors (ProductValidationException is one of them). */
    @ExceptionHandler(ValidationException.class)
    public ResponseEntity<ApiError> validation(ValidationException e) {
        return error(HttpStatus.BAD_REQUEST, "VALIDATION_FAILED",
                "Some fields are not valid", e.getFieldErrors());
    }

    /** A strict endpoint (D25) received a field it does not accept. */
    @ExceptionHandler(UnknownFieldException.class)
    public ResponseEntity<ApiError> unknownField(UnknownFieldException e) {
        return error(HttpStatus.BAD_REQUEST, "UNKNOWN_FIELD", e.getMessage(), Map.of(e.getField(), e.getMessage()));
    }

    /** Purchasing errors, with optional structured details (open orders, cautions to acknowledge). */
    @ExceptionHandler(com.clixsell.pos.purchase.PurchaseException.class)
    public ResponseEntity<Map<String, Object>> purchase(com.clixsell.pos.purchase.PurchaseException e) {
        Map<String, Object> body = new java.util.LinkedHashMap<>();
        body.put("status", e.getStatus().value());
        body.put("code", e.getCode());
        body.put("message", e.getMessage());
        body.put("fieldErrors", e.getFieldErrors());
        if (e.getDetails() != null) body.put("details", e.getDetails());
        return ResponseEntity.status(e.getStatus()).body(body);
    }

    @ExceptionHandler(LoginFailedException.class)
    public ResponseEntity<ApiError> loginFailed(LoginFailedException e) {
        HttpStatus status = e.getReason() == LoginFailedException.Reason.ACCOUNT_LOCKED
                ? HttpStatus.TOO_MANY_REQUESTS
                : HttpStatus.UNAUTHORIZED;
        return error(status, e.getReason().name(), e.getMessage(), Map.of());
    }

    /** An upload above spring.servlet.multipart limits (e.g. a huge photo for /api/ai/identify). */
    @ExceptionHandler(org.springframework.web.multipart.MaxUploadSizeExceededException.class)
    public ResponseEntity<ApiError> uploadTooLarge(org.springframework.web.multipart.MaxUploadSizeExceededException e) {
        return error(HttpStatus.PAYLOAD_TOO_LARGE, "IMAGE_TOO_LARGE", "The upload is too large", Map.of());
    }

    @ExceptionHandler(NotFoundException.class)
    public ResponseEntity<ApiError> notFound(NotFoundException e) {
        return error(HttpStatus.NOT_FOUND, e.getCode(), e.getMessage(), Map.of());
    }

    @ExceptionHandler(ConflictException.class)
    public ResponseEntity<ApiError> conflict(ConflictException e) {
        return error(HttpStatus.CONFLICT, e.getCode(), e.getMessage(), e.fieldErrors());
    }

    /** Not enough stock to complete a sale; lists each product that is short. */
    @ExceptionHandler(InsufficientStockException.class)
    public ResponseEntity<ApiError> insufficientStock(InsufficientStockException e) {
        return error(HttpStatus.CONFLICT, "INSUFFICIENT_STOCK", e.getMessage(), e.getShortages());
    }

    /** Approved cash refund policy: not enough recorded cash in the drawer (nothing was saved). */
    @ExceptionHandler(com.clixsell.pos.returns.DrawerInsufficientException.class)
    public ResponseEntity<ApiError> drawerInsufficient(com.clixsell.pos.returns.DrawerInsufficientException e) {
        return error(HttpStatus.CONFLICT, "DRAWER_INSUFFICIENT", e.getMessage(), Map.of(
                "available", java.math.BigDecimal.valueOf(e.getAvailableMinor(), 2).toPlainString(),
                "required", java.math.BigDecimal.valueOf(e.getRequiredMinor(), 2).toPlainString()));
    }

    @ExceptionHandler(DuplicateBarcodeException.class)
    public ResponseEntity<ApiError> duplicateBarcode(DuplicateBarcodeException e) {
        return error(HttpStatus.CONFLICT, "DUPLICATE_BARCODE", e.getMessage(),
                Map.of("barcode", e.getMessage()));
    }

    @ExceptionHandler(ProductNotFoundException.class)
    public ResponseEntity<ApiError> productNotFound(ProductNotFoundException e) {
        return error(HttpStatus.NOT_FOUND, "PRODUCT_NOT_FOUND", e.getMessage(), Map.of());
    }

    /** A product file that cannot be imported: the body carries the full preview (every row error). */
    @ExceptionHandler(com.clixsell.pos.product.ProductFileService.ImportRefusedException.class)
    public ResponseEntity<Map<String, Object>> importRefused(com.clixsell.pos.product.ProductFileService.ImportRefusedException e) {
        Map<String, Object> body = new java.util.LinkedHashMap<>();
        body.put("status", e.getStatus().value());
        body.put("code", e.getCode());
        body.put("message", e.getMessage());
        body.put("fieldErrors", Map.of());
        if (e.getDetails() != null) body.put("details", e.getDetails());
        return ResponseEntity.status(e.getStatus()).body(body);
    }

    /** A database constraint failed (for example two saves with the same barcode at once). */
    @ExceptionHandler(DataIntegrityViolationException.class)
    public ResponseEntity<ApiError> constraint(DataIntegrityViolationException e) {
        String rule = DatabaseRules.code(e);
        if (rule != null) return error(HttpStatus.CONFLICT, rule, DatabaseRules.message(rule), Map.of());
        return error(HttpStatus.CONFLICT, "CONSTRAINT_VIOLATION",
                "The data conflicts with existing records", Map.of());
    }

    /**
     * A database rule (trigger) refused the change but the driver error reached us under another
     * Spring type (Hibernate reports trigger aborts as JpaSystemException). Known rule → 409 with its
     * code; anything else is a real server error and is passed on unchanged.
     */
    @ExceptionHandler({org.springframework.orm.jpa.JpaSystemException.class,
            org.springframework.jdbc.UncategorizedSQLException.class})
    public ResponseEntity<ApiError> databaseRule(RuntimeException e) {
        String rule = DatabaseRules.code(e);
        if (rule == null) throw e;
        return error(HttpStatus.CONFLICT, rule, DatabaseRules.message(rule), Map.of());
    }

    @ExceptionHandler({HttpMessageNotReadableException.class, MethodArgumentTypeMismatchException.class})
    public ResponseEntity<ApiError> badRequest(Exception e) {
        return error(HttpStatus.BAD_REQUEST, "BAD_REQUEST",
                "The request is not in the expected format", Map.of());
    }

    private static ResponseEntity<ApiError> error(HttpStatus status, String code, String message,
                                                  Map<String, String> fieldErrors) {
        return ResponseEntity.status(status)
                .body(new ApiError(status.value(), code, message, fieldErrors));
    }
}
