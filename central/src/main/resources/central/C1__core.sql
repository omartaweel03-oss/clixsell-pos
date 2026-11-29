-- ClixSell central sync, schema C1 (PostgreSQL 16). Applied once, in one transaction, by SchemaMigrator.
-- Only what the central server needs: no users, sessions or passwords of any store (approval A1-c).

CREATE TABLE installations (
    installation_id        TEXT        PRIMARY KEY CHECK (installation_id ~ '^[0-9a-f]{32}$'),
    name                   TEXT        NOT NULL CHECK (length(name) BETWEEN 1 AND 120),
    status                 TEXT        NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE', 'REVOKED')),
    epoch                  INTEGER     NOT NULL DEFAULT 1 CHECK (epoch >= 1),
    last_applied_outbox_id BIGINT      NOT NULL DEFAULT 0 CHECK (last_applied_outbox_id >= 0),
    blocked_outbox_id      BIGINT,
    blocked_code           TEXT,
    blocked_detail         TEXT        CHECK (blocked_detail IS NULL OR length(blocked_detail) <= 500),
    blocked_at             TIMESTAMPTZ,
    last_request_at        TIMESTAMPTZ,
    created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    revoked_at             TIMESTAMPTZ,
    CHECK ((blocked_outbox_id IS NULL) = (blocked_code IS NULL))
);

-- the stores one installation may send for (approval A11: one shared installation, several stores)
CREATE TABLE installation_stores (
    installation_id TEXT        NOT NULL REFERENCES installations (installation_id),
    store_id        BIGINT      NOT NULL CHECK (store_id > 0),
    store_name      TEXT        NOT NULL CHECK (length(store_name) BETWEEN 1 AND 120),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (installation_id, store_id)
);

-- Ed25519 PUBLIC keys only (not secrets); the private key never leaves the store server
CREATE TABLE installation_keys (
    installation_id TEXT        NOT NULL REFERENCES installations (installation_id),
    key_id          TEXT        NOT NULL CHECK (key_id ~ '^[A-Za-z0-9._-]{8,64}$'),
    public_key      TEXT        NOT NULL,
    fingerprint     TEXT        NOT NULL CHECK (fingerprint ~ '^[0-9a-f]{64}$'),
    status          TEXT        NOT NULL CHECK (status IN ('ACTIVE', 'ROTATING', 'REVOKED')),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    revoked_at      TIMESTAMPTZ,
    PRIMARY KEY (installation_id, key_id),
    UNIQUE (public_key)
);

CREATE TABLE used_nonces (
    installation_id TEXT        NOT NULL,
    nonce           TEXT        NOT NULL CHECK (nonce ~ '^[0-9a-f]{32}$'),
    expires_at      TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (installation_id, nonce)
);
CREATE INDEX ix_used_nonces_expiry ON used_nonces (expires_at);

-- every accepted event, exactly as received (stored text + its hash); the chain position is the key
CREATE TABLE ingested_events (
    installation_id TEXT        NOT NULL REFERENCES installations (installation_id),
    outbox_id       BIGINT      NOT NULL CHECK (outbox_id > 0),
    prev_outbox_id  BIGINT      NOT NULL CHECK (prev_outbox_id >= 0),
    event_id        TEXT        NOT NULL CHECK (event_id ~ '^[0-9a-f]{32}$'),
    store_id        BIGINT      NOT NULL,
    entity_type     TEXT        NOT NULL,
    entity_id       BIGINT      NOT NULL,
    event_type      TEXT        NOT NULL,
    origin          TEXT        NOT NULL CHECK (origin IN ('BASELINE', 'LIVE')),
    created_at      TEXT        NOT NULL,
    payload         JSONB       NOT NULL,
    payload_text    TEXT        NOT NULL,
    payload_hash    TEXT        NOT NULL CHECK (payload_hash ~ '^[0-9a-f]{64}$'),
    epoch           INTEGER     NOT NULL,
    received_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (installation_id, outbox_id),
    UNIQUE (installation_id, event_id),
    FOREIGN KEY (installation_id, store_id) REFERENCES installation_stores (installation_id, store_id)
);

-- financial records: insert once per (installation, store, event type, record); never updated
CREATE TABLE financial_records (
    installation_id TEXT        NOT NULL,
    store_id        BIGINT      NOT NULL,
    event_type      TEXT        NOT NULL,
    entity_id       BIGINT      NOT NULL,
    outbox_id       BIGINT      NOT NULL,
    event_id        TEXT        NOT NULL,
    payload_hash    TEXT        NOT NULL,
    payload         JSONB       NOT NULL,
    recorded_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (installation_id, store_id, event_type, entity_id),
    FOREIGN KEY (installation_id, outbox_id) REFERENCES ingested_events (installation_id, outbox_id)
);

-- mutable entities: the latest snapshot in outbox order (an older event never overwrites a newer one)
CREATE TABLE entity_snapshots (
    installation_id TEXT        NOT NULL,
    store_id        BIGINT      NOT NULL,
    entity_type     TEXT        NOT NULL,
    entity_id       BIGINT      NOT NULL,
    event_type      TEXT        NOT NULL,
    outbox_id       BIGINT      NOT NULL,
    payload         JSONB       NOT NULL,
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (installation_id, store_id, entity_type, entity_id),
    FOREIGN KEY (installation_id, outbox_id) REFERENCES ingested_events (installation_id, outbox_id)
);

-- a known event that came back with different content: kept for review, never applied
CREATE TABLE quarantined_events (
    quarantine_id    BIGSERIAL   PRIMARY KEY,
    installation_id  TEXT        NOT NULL,
    outbox_id        BIGINT      NOT NULL,
    event_id         TEXT        NOT NULL,
    reason           TEXT        NOT NULL,
    received_hash    TEXT        NOT NULL,
    accepted_hash    TEXT,
    received_payload TEXT        NOT NULL,
    received_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (installation_id, outbox_id, received_hash)
);

-- one row per request: who, what range, result. No payloads, keys or signatures.
CREATE TABLE ingest_audit (
    audit_id        BIGSERIAL   PRIMARY KEY,
    request_id      TEXT        NOT NULL,
    installation_id TEXT,
    key_id          TEXT,
    result          TEXT        NOT NULL,
    error_code      TEXT,
    first_outbox_id BIGINT,
    last_outbox_id  BIGINT,
    applied         INTEGER     NOT NULL DEFAULT 0,
    duplicates      INTEGER     NOT NULL DEFAULT 0,
    quarantined     INTEGER     NOT NULL DEFAULT 0,
    at              TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- accepted history is never changed or removed
CREATE FUNCTION central_refuse_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'CENTRAL_RECORD_IMMUTABLE: % is append-only', TG_TABLE_NAME;
END $$;
CREATE TRIGGER trg_ingested_events_immutable BEFORE UPDATE OR DELETE ON ingested_events
    FOR EACH ROW EXECUTE FUNCTION central_refuse_change();
CREATE TRIGGER trg_financial_records_immutable BEFORE UPDATE OR DELETE ON financial_records
    FOR EACH ROW EXECUTE FUNCTION central_refuse_change();
CREATE TRIGGER trg_quarantined_events_immutable BEFORE UPDATE OR DELETE ON quarantined_events
    FOR EACH ROW EXECUTE FUNCTION central_refuse_change();

-- the applied position only moves forward
CREATE FUNCTION central_applied_forward() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.last_applied_outbox_id < OLD.last_applied_outbox_id THEN
        RAISE EXCEPTION 'CENTRAL_APPLIED_BACKWARDS';
    END IF;
    IF NEW.installation_id IS DISTINCT FROM OLD.installation_id THEN
        RAISE EXCEPTION 'CENTRAL_INSTALLATION_IDENTITY';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER trg_installations_forward BEFORE UPDATE ON installations
    FOR EACH ROW EXECUTE FUNCTION central_applied_forward();
