"""Scenario H for V8: real V7 databases (made by the V7 application in the earlier Scenario H runs) migrated by the
V8 application. Disposable copies only (scratchpad); the sources are only read (hash checked at the end).
usage: h8_check.py <work dir> <V7 jar> <V8 jar> <V7 source folder with e2e.db> ..."""
import glob, hashlib, json, os, shutil, sqlite3, subprocess, sys, time, urllib.error, urllib.request
import datetime as _dt

SP = sys.argv[1]; V7JAR, V8JAR = sys.argv[2], sys.argv[3]; SOURCES = sys.argv[4:]
USERS = [('shini.admin', 'Admin-Pass-1'), ('neshan.admin', 'Admin-Pass-1'), ('shini.cashier', 'Cashier-Pass-1'),
         ('neshan.cashier', 'Cashier-Pass-1')]
_TO = _dt.date.today(); _FROM = _TO - _dt.timedelta(days=60); _P = f'?from={_FROM}&to={_TO}'
ADMIN_PATHS = ['/api/reports/summary' + _P, '/api/reports/daily-sales' + _P, '/api/reports/monthly-sales?year=2026',
               '/api/reports/top-products' + _P, '/api/reports/inventory', '/api/store', '/api/guardian/status',
               '/api/suppliers', '/api/purchase-orders', '/api/products', '/api/cheques', '/api/shifts/current']
CASHIER_PATHS = ['/api/sales/suspended', '/api/products']
SYNC_TABLES = {'sync_installation', 'sync_outbox', 'sync_state', 'sync_baseline', 'sync_attempt_log'}
# entity table -> baseline event type(s) it must produce (one per row)
BASELINE = {'suppliers': "event_type = 'SUPPLIER_UPSERT'", 'products': "event_type = 'PRODUCT_UPSERT'",
            'product_packages': "event_type = 'PACKAGE_UPSERT'", 'cash_drawers': "event_type = 'DRAWER_UPSERT'",
            'returns': "event_type = 'RETURN_RECORDED'", 'cash_movements': "event_type = 'MOVEMENT_RECORDED'",
            'cheques': "event_type = 'CHEQUE_RECORDED'", 'cheque_events': "event_type = 'CHEQUE_STATUS'",
            'stores': "event_type = 'STORE_SETTINGS'"}


def snapshot(db):
    c = sqlite3.connect(db); out = {}
    for (t,) in c.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' "
                          "AND name <> 'flyway_schema_history' ORDER BY name"):
        cols = [r[1] for r in c.execute(f'PRAGMA table_info("{t}")')]
        h = hashlib.sha256()
        rows = c.execute(f'SELECT {", ".join(chr(34) + x + chr(34) for x in cols)} FROM "{t}" ORDER BY rowid').fetchall()
        for r in rows: h.update(repr(r).encode())
        out[t] = (cols, len(rows), h.hexdigest(), c.execute(f'SELECT coalesce(max(rowid), 0) FROM "{t}"').fetchone()[0])
    c.close(); return out


def rehash(db, snap):
    c = sqlite3.connect(db); out = {}
    for t, (cols, n, _, top) in snap.items():
        h = hashlib.sha256()
        rows = c.execute(f'SELECT {", ".join(chr(34) + x + chr(34) for x in cols)} FROM "{t}" WHERE rowid <= {top} ORDER BY rowid').fetchall()
        for r in rows: h.update(repr(r).encode())
        out[t] = (cols, len(rows), h.hexdigest(), top)
    c.close(); return out


def req(path, token=None, body=None):
    r = urllib.request.Request('http://127.0.0.1:8080' + path, data=None if body is None else json.dumps(body).encode(),
                               headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=30) as resp: return resp.status, json.loads(resp.read() or b'null')
    except urllib.error.HTTPError as e:
        return e.code, None


def serve(jar, workdir):
    db = os.path.join(workdir, 'e2e.db')
    p = subprocess.Popen(['java', '-jar', jar, '--spring.profiles.active=demo', f'--spring.datasource.url=jdbc:sqlite:{db}?foreign_keys=on',
                          f'--clixsell.backup.dir={workdir}/backups'], cwd=workdir,
                         stdout=open(os.path.join(workdir, 'backend.log'), 'a'), stderr=subprocess.STDOUT)
    for _ in range(180):
        if p.poll() is not None: raise SystemExit('backend exited, see ' + workdir + '/backend.log')
        try:
            if req('/api/auth/login', body={'username': 'sysadmin', 'password': 'Admin12345'})[0] == 200: return p
        except Exception:
            pass
        time.sleep(1)
    p.kill(); raise SystemExit('backend did not start')


def stop(p):
    p.terminate(); p.wait(30)


def login(u, pw):
    st, b = req('/api/auth/login', body={'username': u, 'password': pw})
    return b['token'] if st == 200 else None


def answers(db):
    out = {}
    for u, pw in USERS:
        tok = login(u, pw)
        if not tok: out[u] = 'login failed'; continue
        for path in (ADMIN_PATHS if 'admin' in u else CASHIER_PATHS): out[u + ' ' + path] = req(path, tok)
    c = sqlite3.connect(db); ids = [r[0] for r in c.execute('SELECT sale_id FROM sales ORDER BY sale_id')]; c.close()
    ta, tn = login('shini.admin', 'Admin-Pass-1'), login('neshan.admin', 'Admin-Pass-1')
    for sid in ids: out[f'sale {sid}'] = (req(f'/api/sales/{sid}', ta), req(f'/api/sales/{sid}', tn))
    return out


fails = 0; total = 0
def check(name, cond, detail=''):
    global fails, total
    total += 1
    if not cond: fails += 1
    print(('PASS ' if cond else 'FAIL ') + name + ('' if cond else '  ' + str(detail)[:400]), flush=True)


def version(c):
    return c.execute('SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success=1').fetchone()[0]


def full_state(db):
    c = sqlite3.connect(db)
    st = (sorted(c.execute('SELECT type, name, sql FROM sqlite_master').fetchall(), key=repr), version(c)); c.close()
    return st, snapshot(db)


def try_start(wd):
    try:
        stop(serve(V8JAR, wd)); return True
    except SystemExit:
        return False


SRC_HASH = {x: hashlib.sha256(open(os.path.join(x, 'e2e.db'), 'rb').read()).hexdigest() for x in SOURCES}
for i, src in enumerate(SOURCES):
    tag = f'db{i + 1}'
    root = os.path.join(SP, 'h8_' + tag); shutil.rmtree(root, ignore_errors=True)
    a, b = os.path.join(root, 'A'), os.path.join(root, 'B'); os.makedirs(a); os.makedirs(b)
    for d in (a, b): shutil.copy(os.path.join(src, 'e2e.db'), os.path.join(d, 'e2e.db'))
    c = sqlite3.connect(os.path.join(b, 'e2e.db')); v0 = version(c); c.close()
    check(f'{tag}: source is a version-7 database', v0 == 7, v0)
    before = snapshot(os.path.join(b, 'e2e.db'))
    print(f'== {tag} ({os.path.basename(os.path.dirname(src))}): ' + ', '.join(f'{t}={before[t][1]}' for t in
          ('sales', 'sale_items', 'payments', 'returns', 'products', 'cheques', 'cheque_events', 'cash_shifts', 'cash_movements')), flush=True)
    res = {}
    for side, jar, wd in (('V7', V7JAR, a), ('V8', V8JAR, b)):
        t0 = time.time(); p = serve(jar, wd)
        if side == 'V8': print(f'   V8 start incl. migration: {time.time() - t0:.1f} s', flush=True)
        try:
            res[side] = answers(os.path.join(wd, 'e2e.db'))
        finally:
            stop(p)
    diffs = [k for k in res['V7'] if res['V7'][k] != res['V8'].get(k)]
    check(f'{tag}: V7 and V8 give identical answers ({len(res["V7"])} endpoints/invoices, no new fields)', not diffs, diffs[:6])
    check(f'{tag}: answers are real (logins ok, reports 200)', all(not isinstance(v, str) for v in res['V8'].values())
          and all(v[0] == 200 for k, v in res['V8'].items() if not k.startswith('sale ') and 'shifts/current' not in k),
          [k for k, v in res['V8'].items() if isinstance(v, str) or (not k.startswith('sale ') and v[0] != 200)])
    bdb = os.path.join(b, 'e2e.db'); c = sqlite3.connect(bdb)
    check(f'{tag}: version 8, no failed history row', version(c) == 8 and
          c.execute('SELECT COUNT(*) FROM flyway_schema_history WHERE success=0').fetchone()[0] == 0)
    after = rehash(bdb, before)
    changed = [t for t in before if before[t][:3] != after[t][:3]]
    check(f'{tag}: every pre-existing table byte-identical after V8 ({len(before)} tables)', not changed, changed)
    newt = {r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type='table'")} - set(before) - {'flyway_schema_history', 'sqlite_sequence'}
    check(f'{tag}: the only new tables are the five sync tables', newt == SYNC_TABLES, newt)
    bad = {}
    for t, cond in BASELINE.items():
        want = before[t][1]
        got = c.execute(f"SELECT COUNT(*) FROM sync_outbox WHERE origin='BASELINE' AND {cond}").fetchone()[0]
        if got != want: bad[t] = (want, got)
    want_sales = c.execute("SELECT COUNT(*) FROM sales WHERE status='COMPLETED' AND sale_id IN (SELECT sale_id FROM sales) "
                           "AND rowid <= ?", (before['sales'][3],)).fetchone()[0]
    got_sales = c.execute("SELECT COUNT(*) FROM sync_outbox WHERE origin='BASELINE' AND event_type='SALE_COMPLETED'").fetchone()[0]
    if want_sales != got_sales: bad['sales COMPLETED'] = (want_sales, got_sales)
    dup = c.execute("SELECT COUNT(*) FROM (SELECT entity_type, entity_id, event_type FROM sync_outbox WHERE origin='BASELINE' "
                    "AND event_type IN ('SALE_COMPLETED','RETURN_RECORDED','MOVEMENT_RECORDED','CHEQUE_RECORDED') "
                    "GROUP BY 1, 2, 3 HAVING COUNT(*) > 1)").fetchone()[0]
    check(f'{tag}: baseline = exactly one event per record (sales, returns, movements, cheques, cheque events, products, ...)',
          not bad and dup == 0, (bad, dup))
    inst = c.execute('SELECT baseline_last_outbox_id, epoch, length(installation_id) FROM sync_installation').fetchall()
    nb = c.execute("SELECT COUNT(*) FROM sync_outbox WHERE origin='BASELINE'").fetchone()[0]
    check(f'{tag}: chain contiguous 1..N, installation row records the baseline end (N={nb})',
          c.execute('SELECT COUNT(*) FROM sync_outbox WHERE prev_outbox_id <> outbox_id - 1').fetchone()[0] == 0
          and inst and inst[0][0] == nb and inst[0][2] == 32, inst)
    wrong = c.execute('SELECT COUNT(*) FROM sync_outbox o JOIN sales s ON s.sale_id = o.entity_id '
                      "WHERE o.event_type = 'SALE_COMPLETED' AND s.store_id <> o.store_id").fetchone()[0]
    check(f'{tag}: every sale event keeps its real store', wrong == 0, wrong)
    bk = glob.glob(os.path.join(b, 'backups', '*before-v8*')) + glob.glob(os.path.join(b, '*before-v8*'))
    check(f'{tag}: one verified backup before V8, equal to the V7 database', len(bk) == 1 and snapshot(bk[0]) == before, bk)
    check(f'{tag}: integrity ok, no broken references', c.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
          and c.execute('PRAGMA foreign_key_check').fetchall() == [])
    c.close()

    # live events on the migrated database, through the real API
    p = serve(V8JAR, b)
    try:
        c = sqlite3.connect(bdb); top = c.execute('SELECT max(outbox_id) FROM sync_outbox').fetchone()[0]
        prod = c.execute("SELECT product_id FROM products WHERE store_id = (SELECT store_id FROM stores WHERE name LIKE 'Shini%' "
                         "LIMIT 1) AND quantity > 5 ORDER BY product_id LIMIT 1").fetchone()
        req_shift = c.execute("SELECT require_cash_shift FROM stores WHERE name LIKE 'Shini%'").fetchone()
        c.close()
        tok = login('shini.cashier', 'Cashier-Pass-1')
        body = {'items': [{'productId': prod[0], 'quantity': 1}], 'paymentMethod': 'CARD', 'clientRequestId': f'h8-{tag}-sale-00001'}
        s1 = req('/api/sales', tok, body); s2 = req('/api/sales', tok, body)
        c = sqlite3.connect(bdb)
        ev = c.execute('SELECT event_type, origin FROM sync_outbox WHERE outbox_id > ? ORDER BY outbox_id', (top,)).fetchall()
        check(f'{tag}: a live sale (and its M1 replay) -> one SALE_COMPLETED + one PRODUCT_UPSERT, LIVE, chained',
              s1[0] in (200, 201) and s2[0] in (200, 201) and sorted(e[0] for e in ev) == ['PRODUCT_UPSERT', 'SALE_COMPLETED']
              and all(e[1] == 'LIVE' for e in ev)
              and c.execute('SELECT COUNT(*) FROM sync_outbox WHERE prev_outbox_id <> outbox_id - 1').fetchone()[0] == 0,
              (s1[0], s2[0], ev, req_shift))
        c.close()
    finally:
        stop(p)

    # F1: pre-flight refusal (a sync table name already taken)
    f1 = os.path.join(root, 'F1'); os.makedirs(f1); shutil.copy(os.path.join(src, 'e2e.db'), os.path.join(f1, 'e2e.db'))
    c = sqlite3.connect(os.path.join(f1, 'e2e.db')); c.execute('CREATE TABLE sync_outbox (x INTEGER)'); c.commit(); c.close()
    s1 = full_state(os.path.join(f1, 'e2e.db'))
    started = try_start(f1); log = open(os.path.join(f1, 'backend.log')).read()
    check(f'{tag}: F1 V8 refuses to start on a database where sync_outbox already exists', not started and 'already exists' in log, log[-300:])
    check(f'{tag}: F1 database unchanged, still version 7, no backup written', full_state(os.path.join(f1, 'e2e.db')) == s1
          and s1[0][1] == 7 and not glob.glob(os.path.join(f1, '**', '*before-v8*'), recursive=True))
    c = sqlite3.connect(os.path.join(f1, 'e2e.db')); c.execute('DROP TABLE sync_outbox'); c.commit(); c.close()
    started = try_start(f1)
    c = sqlite3.connect(os.path.join(f1, 'e2e.db'))
    check(f'{tag}: F1 after the fix V8 migrates (failed row cleared, version 8, integrity ok)', started and version(c) == 8
          and c.execute('SELECT COUNT(*) FROM flyway_schema_history WHERE success=0').fetchone()[0] == 0
          and c.execute('PRAGMA integrity_check').fetchone()[0] == 'ok')
    c.close()
    # F2: failure inside the transaction, after the backup (a late V8 object name already taken)
    f2 = os.path.join(root, 'F2'); os.makedirs(f2); shutil.copy(os.path.join(src, 'e2e.db'), os.path.join(f2, 'e2e.db'))
    c = sqlite3.connect(os.path.join(f2, 'e2e.db')); c.execute('CREATE INDEX ix_sync_outbox_status ON products (name)'); c.commit(); c.close()
    s2 = full_state(os.path.join(f2, 'e2e.db'))
    started = try_start(f2); log = open(os.path.join(f2, 'backend.log')).read()
    check(f'{tag}: F2 failure inside the V8 transaction: does not start', not started and 'ix_sync_outbox_status' in log, log[-300:])
    check(f'{tag}: F2 rolled back completely: content, schema and version 7 as before', full_state(os.path.join(f2, 'e2e.db')) == s2)
    bk2 = glob.glob(os.path.join(f2, '**', '*before-v8*.db'), recursive=True)
    check(f'{tag}: F2 the backup taken before the failure is kept and equals the database', len(bk2) == 1 and snapshot(bk2[0]) == s2[1], bk2)
    c = sqlite3.connect(os.path.join(f2, 'e2e.db')); c.execute('DROP INDEX ix_sync_outbox_status'); c.commit(); c.close()
    started = try_start(f2)
    c = sqlite3.connect(os.path.join(f2, 'e2e.db'))
    check(f'{tag}: F2 after removing the cause V8 migrates (version 8, 2nd verified backup, integrity ok)', started and version(c) == 8
          and len(glob.glob(os.path.join(f2, '**', '*before-v8*.db'), recursive=True)) == 2
          and c.execute('SELECT COUNT(*) FROM flyway_schema_history WHERE success=0').fetchone()[0] == 0
          and c.execute('PRAGMA integrity_check').fetchone()[0] == 'ok')
    c.close()
    check(f'{tag}: the source V7 database was never written', hashlib.sha256(open(os.path.join(src, 'e2e.db'), 'rb').read()).hexdigest() == SRC_HASH[src])
print(f'SCENARIO H (V7->V8): PASS {total - fails} FAIL {fails}')
sys.exit(1 if fails else 0)
