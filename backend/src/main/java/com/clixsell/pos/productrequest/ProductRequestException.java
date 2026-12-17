package com.clixsell.pos.productrequest;

import org.springframework.http.HttpStatus;

import java.util.Map;

/** A refused product-request operation: HTTP status, a stable code for the apps, and optional safe details. */
public class ProductRequestException extends RuntimeException {

    private final HttpStatus status;
    private final String code;
    private final Map<String, Object> details;

    public ProductRequestException(HttpStatus status, String code, String message) {
        this(status, code, message, Map.of());
    }

    public ProductRequestException(HttpStatus status, String code, String message, Map<String, Object> details) {
        super(message);
        this.status = status;
        this.code = code;
        this.details = details == null ? Map.of() : Map.copyOf(details);
    }

    public HttpStatus status() {
        return status;
    }

    public String code() {
        return code;
    }

    public Map<String, Object> details() {
        return details;
    }

    static ProductRequestException notFound() {
        // the same answer for "does not exist", "another store" and "another cashier's request"
        return new ProductRequestException(HttpStatus.NOT_FOUND, "PRODUCT_REQUEST_NOT_FOUND", "Product request not found");
    }

    static ProductRequestException forbidden() {
        return new ProductRequestException(HttpStatus.FORBIDDEN, "FORBIDDEN", "Not allowed for this account");
    }
}
