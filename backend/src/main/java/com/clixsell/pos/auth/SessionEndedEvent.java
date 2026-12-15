package com.clixsell.pos.auth;

/**
 * A login session ended by logout. Carries only the SHA-256 hash of the token (never the token), so
 * listeners such as the mobile ↔ desktop link can end what belonged to that session.
 */
public record SessionEndedEvent(String tokenHash) {
}
