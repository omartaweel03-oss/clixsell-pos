"""Scenario H for V9: real version-8 databases (made by the V8 application in the V8 Scenario H run) migrated by the
V9 application (optional user e-mail). Disposable copies only (scratchpad); the sources are only read (hash checked at the end).
usage: v9_scenario_h.py <work dir> <V8 jar> <V9 jar> <V8 source folder with e2e.db> ..."""
import glob, hashlib, json, os, shutil, sqlite3, subprocess, sys, time, urllib.error, urllib.request
import datetime as _dt

SP = sys.argv[1]; V8JAR, V9JAR = sys.argv[2], sys.argv[3]; SOURCES = sys.argv[4:]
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
        stop(serve(V9JAR, wd)); return True
    except SystemExit:
        return False


SRC_HASH = {x: hashlib.sha256(open(os.path.join(x, 'e2e.db'), 'rb').read()).hexdigest() for x in SOURCES}
for i, src in enumerate(SOURCES):
    tag = f'db{i + 1}'
    root = os.path.join(SP, 'h9_' + tag); shutil.rmtree(root, ignore_errors=True)
    a, b = os.path.join(root, 'A'), os.path.join(root, 'B'); os.makedirs(a); os.makedirs(b)
    for d in (a, b): shutil.copy(os.path.join(src, 'e2e.db'), os.path.join(d, 'e2e.db'))
    c = sqlite3.connect(os.path.join(b, 'e2e.db')); v0 = version(c); c.close()
    check(f'{tag}: source is a version-8 database', v0 == 8, v0)
    before = snapshot(os.path.join(b, 'e2e.db'))
    print(f'== {tag}: ' + ', '.join(f'{t}={before[t][1]}' for t in ('users', 'sales', 'returns', 'products', 'sync_outbox')), flush=True)
    res = {}
    for side, jar, wd in (('V8', V8JAR, a), ('V9', V9JAR, b)):
        p = serve(jar, wd)
        try:
            res[side] = answers(os.path.join(wd, 'e2e.db'))
        finally:
            stop(p)
    diffs = [k for k in res['V8'] if res['V8'][k] != res['V9'].get(k)]
    check(f'{tag}: V8 and V9 give identical answers ({len(res["V8"])} endpoints/invoices)', not diffs, diffs[:6])
    bdb = os.path.join(b, 'e2e.db'); c = sqlite3.connect(bdb)
    check(f'{tag}: version 9, no failed history row', version(c) == 9 and
          c.execute('SELECT COUNT(*) FROM flyway_schema_history WHERE success=0').fetchone()[0] == 0)
    after = rehash(bdb, before)
    changed = [t for t in before if before[t][:3] != after[t][:3]]
    # The V8 control copy (A) served the same requests. A table may differ only where the application itself changed
    # it on BOTH sides in the same way (e.g. a login deletes expired sessions), never because of V9.
    control = rehash(os.path.join(a, 'e2e.db'), before)
    unexplained = [t for t in changed if control[t][:3] != after[t][:3]]
    check(f'{tag}: every pre-existing row and column identical after V9, or changed exactly as on the V8 control '
          f'({len(before)} tables; same-as-control: {changed})', not unexplained, unexplained)
    newt = {r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type='table'")} - set(before) - {'flyway_schema_history', 'sqlite_sequence'}
    check(f'{tag}: no new table; users gained only the empty email column and its unique index', not newt
          and [r[1] for r in c.execute('PRAGMA table_info(users)')][-1] == 'email'
          and c.execute('SELECT COUNT(*) FROM users WHERE email IS NOT NULL').fetchone()[0] == 0
          and c.execute("SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='ux_users_email'").fetchone()[0] == 1, newt)
    bk = glob.glob(os.path.join(b, '*before-v9*'))
    check(f'{tag}: one verified backup before V9, equal to the V8 database', len(bk) == 1 and snapshot(bk[0]) == before, bk)
    c.close()
    p = serve(V9JAR, b)
    try:
        c = sqlite3.connect(bdb); top = c.execute('SELECT max(outbox_id) FROM sync_outbox').fetchone()[0]
        cid = c.execute("SELECT user_id FROM users WHERE username = 'shini.cashier'").fetchone()[0]; c.close()
        ta = login('shini.admin', 'Admin-Pass-1')
        r = urllib.request.Request('http://127.0.0.1:8080' + f'/api/store/cashiers/{cid}/email', data=json.dumps({'email': 'Lina@Shini.PS'}).encode(),
                                   method='PUT', headers={'Content-Type': 'application/json', 'Authorization': 'Bearer ' + ta})
        with urllib.request.urlopen(r, timeout=30) as resp: put = (resp.status, json.loads(resp.read()))
        by_mail = req('/api/auth/login', body={'username': 'lina@shini.ps', 'password': 'Cashier-Pass-1'})
        by_name = req('/api/auth/login', body={'username': 'shini.cashier', 'password': 'Cashier-Pass-1'})
        c = sqlite3.connect(bdb)
        users_events = c.execute("SELECT COUNT(*) FROM sync_outbox WHERE outbox_id > ? AND entity_type NOT IN ('PRODUCT','SALE')", (top,)).fetchone()[0]
        c.close()
        check(f'{tag}: e-mail set (stored lower case); sign-in by e-mail and by username both work; no sync event for users',
              put[0] == 200 and put[1]['email'] == 'lina@shini.ps' and by_mail[0] == 200 and by_name[0] == 200 and users_events == 0,
              (put, by_mail[0], by_name[0], users_events))
    finally:
        stop(p)
    # F1: pre-flight refusal (the index name already taken)
    f1 = os.path.join(root, 'F1'); os.makedirs(f1); shutil.copy(os.path.join(src, 'e2e.db'), os.path.join(f1, 'e2e.db'))
    c = sqlite3.connect(os.path.join(f1, 'e2e.db')); c.execute('CREATE INDEX ux_users_email ON products (name)'); c.commit(); c.close()
    s1 = full_state(os.path.join(f1, 'e2e.db'))
    started = try_start(f1); log = open(os.path.join(f1, 'backend.log')).read()
    check(f'{tag}: F1 V9 refuses to start when its index name is taken', not started and 'ux_users_email already exists' in log, log[-300:])
    check(f'{tag}: F1 database unchanged, still version 8, no backup written', full_state(os.path.join(f1, 'e2e.db')) == s1
          and s1[0][1] == 8 and not glob.glob(os.path.join(f1, '**', '*before-v9*'), recursive=True))
    c = sqlite3.connect(os.path.join(f1, 'e2e.db')); c.execute('DROP INDEX ux_users_email'); c.commit(); c.close()
    started = try_start(f1)
    c = sqlite3.connect(os.path.join(f1, 'e2e.db'))
    check(f'{tag}: F1 after the fix V9 migrates (failed row cleared, version 9, verified backup, integrity ok)', started and version(c) == 9
          and c.execute('SELECT COUNT(*) FROM flyway_schema_history WHERE success=0').fetchone()[0] == 0
          and len(glob.glob(os.path.join(f1, '*before-v9*.db'))) == 1 and c.execute('PRAGMA integrity_check').fetchone()[0] == 'ok')
    c.close()
    check(f'{tag}: the source version-8 database was never written', hashlib.sha256(open(os.path.join(src, 'e2e.db'), 'rb').read()).hexdigest() == SRC_HASH[src])
print(f'SCENARIO H (V8->V9): PASS {total - fails} FAIL {fails}')
sys.exit(1 if fails else 0)
