-- C2 (multi-currency, local V10): the locked foreign-cash conversion of each completed sale, validated on ingest.
-- One row per sale; written in the same transaction as its SALE_COMPLETED financial record; never changed.
CREATE TABLE fx_sale_payments (
    installation_id        TEXT    NOT NULL,
    store_id               BIGINT  NOT NULL,
    sale_id                BIGINT  NOT NULL,
    event_type             TEXT    NOT NULL DEFAULT 'SALE_COMPLETED' CHECK (event_type = 'SALE_COMPLETED'),
    currency               TEXT    NOT NULL CHECK (currency IN ('USD', 'EUR', 'JOD')),
    tendered_foreign_minor BIGINT  NOT NULL CHECK (tendered_foreign_minor BETWEEN 1 AND 1000000000),
    ils_per_unit_ppm       BIGINT  NOT NULL CHECK (ils_per_unit_ppm BETWEEN 1 AND 10000000),
    rate_basis             TEXT    NOT NULL CHECK (rate_basis IN ('POLICY_AUTO', 'MANUAL')),
    rate_business_date     DATE    NOT NULL,
    applied_rate_id        BIGINT  NOT NULL,
    published_rate_id      BIGINT,
    rate_source_text       TEXT    NOT NULL CHECK (length(rate_source_text) BETWEEN 3 AND 200),
    converted_ils_minor    BIGINT  NOT NULL,
    payable_ils_minor      BIGINT  NOT NULL CHECK (payable_ils_minor > 0),
    change_ils_minor       BIGINT  NOT NULL CHECK (change_ils_minor >= 0),
    outbox_id              BIGINT  NOT NULL,
    PRIMARY KEY (installation_id, store_id, sale_id),
    FOREIGN KEY (installation_id, store_id, event_type, sale_id)
        REFERENCES financial_records (installation_id, store_id, event_type, entity_id),
    FOREIGN KEY (installation_id, outbox_id) REFERENCES ingested_events (installation_id, outbox_id),
    CHECK ((rate_basis = 'POLICY_AUTO') = (published_rate_id IS NOT NULL)),
    CHECK (change_ils_minor = converted_ils_minor - payable_ils_minor),
    -- the exact conversion (floor), as the store computed it: tendered x ppm x 100 / (10^6 x 10^minor units)
    CHECK (converted_ils_minor = (tendered_foreign_minor * ils_per_unit_ppm * 100)
           / (1000000 * CASE currency WHEN 'JOD' THEN 1000 ELSE 100 END))
);
CREATE TRIGGER trg_fx_sale_payments_immutable BEFORE UPDATE OR DELETE ON fx_sale_payments
    FOR EACH ROW EXECUTE FUNCTION central_refuse_change();
