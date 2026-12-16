package com.clixsell.pos.ai;

import org.springframework.http.HttpStatus;

/** A refused or failed identification, returned to the phone as { status, code, message }. */
public class AiException extends RuntimeException {
    private final HttpStatus status;
    private final String code;

    public AiException(HttpStatus status, String code, String message) {
        super(message);
        this.status = status;
        this.code = code;
    }

    public HttpStatus status() { return status; }
    public String code() { return code; }
}
