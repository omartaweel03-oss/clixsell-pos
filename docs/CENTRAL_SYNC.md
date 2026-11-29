# ClixSell central synchronization — local setup guide (M3.5)

Status: **built and tested locally only.** Nothing here was deployed. Real hosting, cloud accounts, DNS, TLS
certificates and purchases need separate management approval (A3-b) and are out of scope.

## What it does

* Every store server (Spring Boot + SQLite) keeps an **outbox** (V8): one event per business change, written in the
  same transaction as the change, with a sealed, hashed payload. Selling never waits for the network.
* When synchronization is enabled, the store server's **uploader** sends the outbox in order to the **central
  service** (`central/`, PostgreSQL), signed with the store server's **Ed25519** private key.
* The central service applies events strictly in chain order (one stream and one position per installation, even
  when one installation serves several stores), records financial events **once**, keeps the latest snapshot of
  mutable records, quarantines a known event that comes back with different content, and **stops** (never skips) on
  a gap, an unregistered store, a financial conflict or an invalid event. The stop is visible in both places.

## Supported modes (be precise)

| Situation | Supported |
|---|---|
| Internet down, local store server running | Yes — selling continues; events wait in the outbox |
| Local store server down | **No** checkout (the app needs its local server) |
| Central service down / unreachable | Yes — events wait; the uploader retries with backoff (max 10 min) |
| Central sync tested locally (disposable PostgreSQL) | Yes — automated tests and E2E |
| Real cloud deployment | **Not performed** |

## 1. Central service (test machine)

```bash
tools/central/pg_disposable.sh start          # prints the path of an env file
. /tmp/clixsell-pg.XXXXXXXX/env               # CLIXSELL_PG_URL / _USER / _PASSWORD (per-run random password)
java -jar central/target/clixsell-central-1.0.0.jar     # listens on 127.0.0.1:8090
```

The schema (C1) is created on first start in one transaction; a changed script that was already applied stops the
service. Stop and remove the disposable cluster with `tools/central/pg_disposable.sh stop <dir>` (only folders the
script created are accepted).

## 2. Store server key (once per installation)

```bash
java -jar backend/target/clixsell-backend-1.0.0.jar sync-keygen /etc/clixsell/sync/store.key
```

* Writes a **new** owner-only (600) file; never overwrites. Prints the public key and its SHA-256 fingerprint.
* Keep the file outside the database folder, the backup folder and Git. On Windows: restrict the file to the
  service account (Properties → Security → only that account, Full control; remove inherited entries).
* Point the server at it: `clixsell.sync.private-key-file=/etc/clixsell/sync/store.key` (external properties file
  or `--clixsell.sync.private-key-file=...`).

## 3. Register the installation at the central service

The installation id is shown by `GET /api/sync/status` (System Admin). Then, with the central database variables set:

```bash
java -jar clixsell-central.jar admin register-installation --installation <id> --name "Main store server"
java -jar clixsell-central.jar admin add-store --installation <id> --store-id 1 --name "Shini"
java -jar clixsell-central.jar admin add-key   --installation <id> --key-id store-key-0001 --public-key <base64>
```

Compare the printed fingerprint with the store server's, **by phone or in person**, before trusting the key.

## 4. Enable on the store server (System Admin)

```
PUT /api/sync/config   {"centralUrl":"https://central.example","keyId":"store-key-0001","enabled":true}
POST /api/sync/run     (optional: one attempt now)
GET /api/sync/status   (Store Admin: own store; System Admin: all)
```

Enabling is refused while the server has no usable key file. Use **https** in any real deployment.

## Key rotation and revocation

1. `sync-keygen` a new file → `admin add-key ... --key-id store-key-0002 --rotating`.
2. Switch the store server to the new file and `keyId` (both keys work during the switch).
3. The first successful request with the new key retires the old one automatically (REVOKED).
* `admin revoke-key` refuses a key at once (401 `AUTH_KEY_REVOKED`); `admin revoke-installation` stops all its keys.

## Replay protection

Each request carries a UTC timestamp (accepted within ±300 s) and a random 128-bit nonce stored by the central
service until timestamp + 600 s; a reused nonce is refused (`AUTH_REPLAY`). Ingest is idempotent as a second layer.

## When synchronization stops

`GET /api/sync/status` → `blockedAt` and `lastErrorCode`; central: `admin status --installation <id>`.

| Code | Meaning | What to do |
|---|---|---|
| STORE_NOT_REGISTERED | an event of a store not registered for this installation | `admin add-store`; it resumes by itself |
| FINANCIAL_CONFLICT | a second, different event for an already recorded financial record | investigate; nothing was applied |
| HASH_MISMATCH / INVALID_EVENT | damaged or invalid event | investigate (never skipped) |
| EPOCH_MISMATCH | the store server was restored from a backup (new epoch) | follow the restore procedure (M5.3) |
| CENTRAL_BEHIND | the central position is behind the store's acknowledged position | central data loss — investigate |

With one installation for several stores, a stop affects **all** of them until resolved (head-of-line blocking,
by design: financial events are never skipped). The status says when the blocking event belongs to another store.

## Never synchronized

Users, sessions, passwords, password hashes and tokens (approval A1-c), product images.

## Logs

Only request id, installation, key id, result, error code and outbox range. Never keys, signatures, payloads or the
authentication headers (checked by automated tests).
