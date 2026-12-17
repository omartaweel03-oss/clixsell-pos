"""ClixSell POS - TEST ONLY read-only probe of a store database COPY (never the live file of a real store).

Prints JSON with the facts the interrupted-update tests compare: Flyway history, V11 objects, integrity and
foreign keys, row counts and a content hash of every business table, accounting totals, open/suspended work and
the sync outbox. No row content (names, users, passwords, tokens) is printed - only counts, sums and hashes.

  python db_probe.py COPY_OF_DB [--out FILE]
"""
import argparse
import hashlib
import json
import pathlib
import sqlite3
import sys

# history and the V11 tables themselves are reported separately; every other table is a business table
NOT_BUSINESS = {"flyway_schema_history", "product_requests", "product_request_events", "sqlite_sequence"}


def probe(path):
    c = sqlite3.connect(pathlib.Path(path).resolve().as_uri() + "?mode=ro", uri=True)
    one = lambda q: c.execute(q).fetchone()[0]
    out = {}
    out["integrity"] = one("PRAGMA integrity_check")
    out["foreignKeyProblems"] = len(c.execute("PRAGMA foreign_key_check").fetchall())
    hist = c.execute("SELECT version, success FROM flyway_schema_history WHERE version IS NOT NULL "
                     "ORDER BY installed_rank").fetchall()
    out["flyway"] = [{"version": v, "success": int(s)} for v, s in hist]
    out["schema"] = max((int(v) for v, s in hist if s and v and v.isdigit()), default=None)
    out["flywaySuccessV11"] = sum(1 for v, s in hist if v == "11" and s)
    out["flywayFailedRows"] = sum(1 for v, s in hist if not s)
    out["v11Objects"] = one("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('product_requests', 'product_request_events')"
                            " OR name LIKE 'ux_product_request%' OR name LIKE 'idx_product_request%' OR name LIKE 'trg_product_request%'")
    tables = [r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")]
    biz = {}
    for t in tables:
        if t in NOT_BUSINESS or t.startswith("sqlite_"):
            continue
        cols = [r[1] for r in c.execute(f'PRAGMA table_info("{t}")')]
        h = hashlib.sha256()
        n = 0
        for row in c.execute(f'SELECT * FROM "{t}" ORDER BY rowid'):
            h.update(json.dumps([None if v is None else (v.hex() if isinstance(v, bytes) else v) for v in row],
                                default=str).encode())
            n += 1
        biz[t] = {"rows": n, "columns": len(cols), "sha256": h.hexdigest()}
    out["businessTables"] = biz

    def safe(q):
        try:
            return one(q)
        except sqlite3.Error:
            return None
    out["totals"] = {
        "salesCount": safe("SELECT COUNT(*) FROM sales"),
        "salesTotal": safe("SELECT ROUND(COALESCE(SUM(total), 0), 2) FROM sales WHERE status = 'COMPLETED'"),
        "returnsCount": safe("SELECT COUNT(*) FROM returns"),
        "returnsTotal": safe("SELECT ROUND(COALESCE(SUM(refund_amount), 0), 2) FROM returns"),
        "stockUnits": safe("SELECT COALESCE(SUM(quantity), 0) FROM products"),
        "products": safe("SELECT COUNT(*) FROM products"),
        "duplicateBarcodes": safe("SELECT COUNT(*) FROM (SELECT store_id, barcode FROM products WHERE barcode IS NOT NULL "
                                  "GROUP BY store_id, barcode HAVING COUNT(*) > 1)"),
        "openShifts": safe("SELECT COUNT(*) FROM cash_shifts WHERE status = 'OPEN'"),
        "suspended": safe("SELECT COUNT(*) FROM sales WHERE status = 'SUSPENDED'"),
        "outbox": safe("SELECT COUNT(*) FROM sync_outbox"),
    }
    if out["v11Objects"]:
        out["productRequests"] = safe("SELECT COUNT(*) FROM product_requests")
    c.close()
    return out


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("db")
    p.add_argument("--out")
    a = p.parse_args(argv)
    r = probe(a.db)
    text = json.dumps(r, indent=1, sort_keys=True)
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            f.write(text + "\n")
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
