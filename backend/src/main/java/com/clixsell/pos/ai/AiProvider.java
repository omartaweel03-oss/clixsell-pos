package com.clixsell.pos.ai;

/**
 * An external image-understanding service (Gemini in this project). It only DESCRIBES the photographed
 * object; it never sees the store's inventory, prices or stock, and its answer never changes any data.
 */
public interface AiProvider {

    /** Describes the product in a JPEG (already checked, resized and stripped of metadata). */
    Recognition recognize(byte[] jpeg) throws AiProviderException;

    /** The model actually used for the last call (for the response and the logs; no secrets). */
    String name();

    /** Why a provider call failed; mapped to a clear message for the cashier. */
    enum Failure { NOT_CONFIGURED, AUTH_FAILED, RATE_LIMITED, UNAVAILABLE, TIMEOUT, MODEL_NOT_FOUND, BAD_RESPONSE, REFUSED }

    final class AiProviderException extends Exception {
        private final Failure failure;

        public AiProviderException(Failure failure, String message) {
            super(message);
            this.failure = failure;
        }

        public Failure failure() { return failure; }
    }
}
