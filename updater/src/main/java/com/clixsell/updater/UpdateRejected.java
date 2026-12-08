package com.clixsell.updater;

/** An update that must not be installed, with the reason as a stable code (logged and reported). */
public final class UpdateRejected extends Exception {
    public enum Code {
        BAD_MANIFEST, UNTRUSTED_KEY, BAD_SIGNATURE, ENVIRONMENT_MISMATCH, EXPIRED, NOT_YET_VALID, WRONG_PRODUCT,
        WRONG_CHANNEL, REPLAY, DOWNGRADE, SCHEMA_DOWNGRADE, INCOMPATIBLE_FROM_BUILD, UPDATER_TOO_OLD, WAIT_FOR_SERVER,
        SIZE_MISMATCH, HASH_MISMATCH, BAD_PACKAGE, NETWORK, DISK_SPACE, PREVIOUSLY_FAILED, INCONSISTENT_INSTALLATION
    }

    private final Code code;

    public UpdateRejected(Code code, String message) {
        super(code + ": " + message);
        this.code = code;
    }

    public Code code() {
        return code;
    }
}
