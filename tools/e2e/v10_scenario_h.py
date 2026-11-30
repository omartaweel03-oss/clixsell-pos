"""Scenario H for V10 (multi-currency): real version-9 databases (made by the V9 application in the V9 Scenario H run)
migrated by the V10 application. Disposable copies only (scratchpad); the sources are only read (hash checked at the end).
usage: v10_scenario_h.py <work dir> <V9 jar> <V10 jar> <V9 source folder with e2e.db> ...

Per database: V9 and V10 give the same answers (V10 adds only new fields: fx, per-currency shift fields, movement currency);
every pre-existing row and column is identical (or changed exactly as on the V9 control copy); the new tables are empty
(currencies: the 4 fixed rows); every existing sale and movement is ILS; the ILS drawer figure of every shift is unchanged;
one verified backup before V10; a foreign-cash sale works on the migrated database and is sealed as schema 2;
F1: a pre-existing object named like a V10 table -> V10 refuses, nothing written; after the fix it migrates."""
import glob, hashlib, json, os, shutil, sqlite3, subprocess, sys, time, urllib.error, urllib.request
import datetime as _dt

SP = sys.argv[1]; V9JAR, V10JAR = sys.argv[2], sys.argv[3]; SOURCES = sys.argv[4:]
USERS = [('shini.admin', 'Admin-Pass-1'), ('neshan.admin', 'Admin-Pass-1'), ('shini.cashier', 'Cashier-Pass-1'),
         ('neshan.cashier', 'Cashier-Pass-1')]
_TO = _dt.date.today(); _FROM = _TO - _dt.timedelta(days=60); _P = f'?from={_FROM}&to={_TO}'
ADMIN_PATHS = ['/api/reports/summary' + _P, '/api/reports/daily-sales' + _P, '/api/reports/monthly-sales?year=2026',
               '/api/reports/top-products' + _P, '/api/reports/inventory', '/api/store', '/api/guardian/status',
               '/api/suppliers', '/api/purchase-orders', '/api/products', '/api/cheques', '/api/shifts/current',
               '/api/shifts?status=CLOSED', '/api/shifts?status=OPEN']
CASHIER_PATHS = ['/api/sales/suspended', '/api/products', '/api/shifts/current']
NEW_KEYS = {'fx', 'foreignChangePaid', 'foreignCashSalesCount', 'currencies', 'currency', 'cashCurrency',
            'tenderedForeignMinor', 'changeIlsMinor'}
NEW_TABLES = {'currencies', 'fx_audit', 'store_fx_settings', 'store_fx_policy', 'fx_published_rates', 'store_applied_rates',
              'shift_currency_cash', 'payment_fx', 'sale_fx_marker'}


def strip(v):
    """V10 answers without the fields V10 adds (null / empty / ILS for every pre-existing record)."""
    if isinstance(v, dict): return {k: strip(x) for k, x in v.items() if k not in NEW_KEYS}
    if isinstance(v, list): return [strip(x) for x in v]
    if isinstance(v, tuple): return tuple(strip(x) for x in v)
    return v


def added_values(v, out):
    if isinstance(v, dict):
        for k, x in v.items():
            if k in NEW_KEYS: out.add((k, json.dumps(x, sort_keys=True)))
            added_values(x, out)
    elif isinstance(v, (list, tuple)):
        for x in v: added_values(x, out)
    return out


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


def req(path, token=None, body=None, method=None):
    r = urllib.request.Request('http://127.0.0.1:8080' + path, data=None if body is None else json.dumps(body).encode(), method=method,
                               headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=30) as resp: return resp.status, json.loads(resp.read() or b'null')
    except urllib.error.HTTPError as e:
        try: return e.code, json.loads(e.read() or b'null')
        except Exception: return e.code, None


def serve(jar, workdir):
    db = os.path.join(workdir, 'e2e.db')
    p = subprocess.Popen(['java', '-jar', jar, '--spring.profiles.active=demo', f'--spring.datasource.url=jdbc:sqlite:{db}?foreign_keys=on',
                          f'--clixsell.backup.dir={workdir}/backups', '--clixsell.sync.scheduler=false'], cwd=workdir,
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
    c = sqlite3.connect(db)
    ids = [r[0] for r in c.execute('SELECT sale_id FROM sales ORDER BY sale_id')]
    shifts = [r[0] for r in c.execute('SELECT shift_id FROM cash_shifts ORDER BY shift_id')]; c.close()
    ta, tn = login('shini.admin', 'Admin-Pass-1'), login('neshan.admin', 'Admin-Pass-1')
    for sid in ids: out[f'sale {sid}'] = (req(f'/api/sales/{sid}', ta), req(f'/api/sales/{sid}', tn))
    for sh in shifts: out[f'shift {sh}'] = (req(f'/api/shifts/{sh}', ta), req(f'/api/shifts/{sh}', tn))
    return out


fails = 0; total = 0
def check(name, cond, detail=''):
    global fails, total
    total += 1
    if not cond: fails += 1
    print(('PASS ' if cond else 'FAIL ') + name + ('' if cond else '  ' + str(detail)[:500]), flush=True)


def version(c):
    return c.execute('SELECT max(CAST(version AS INTEGER)) FROM flyway_schema_history WHERE success=1').fetchone()[0]


def full_state(db):
    c = sqlite3.connect(db)
    st = (sorted(c.execute('SELECT type, name, sql FROM sqlite_master').fetchall(), key=repr), version(c)); c.close()
    return st, snapshot(db)


def try_start(wd):
    try:
        stop(serve(V10JAR, wd)); return True
    except SystemExit:
        return False


def v9_ils_expected(c):
    """The V7/V9 closing formula of every shift (ILS), computed directly from the V9 tables."""
    return dict(c.execute("""
        SELECT s.shift_id, s.opening_cash_minor
          + coalesce((SELECT sum(CAST(round(p.amount * 100) AS INTEGER)) FROM payments p JOIN sales x ON x.sale_id = p.sale_id
                      WHERE x.shift_id = s.shift_id AND p.payment_method = 'CASH'), 0)
          - coalesce((SELECT sum(coalesce(r.refund_minor, CAST(round(r.refund_amount * 100) AS INTEGER))) FROM returns r
                      WHERE r.shift_id = s.shift_id AND r.refund_method = 'CASH'), 0)
          + coalesce((SELECT sum(amount_minor) FROM cash_movements WHERE shift_id = s.shift_id AND type = 'CASH_IN'), 0)
          - coalesce((SELECT sum(amount_minor) FROM cash_movements WHERE shift_id = s.shift_id AND type IN ('CASH_OUT', 'CHEQUE_REFUND_OUT')), 0)
        FROM cash_shifts s""").fetchall())


SRC_HASH = {x: hashlib.sha256(open(os.path.join(x, 'e2e.db'), 'rb').read()).hexdigest() for x in SOURCES}
for i, src in enumerate(SOURCES):
    tag = f'db{i + 1}'
    root = os.path.join(SP, 'h10_' + tag); shutil.rmtree(root, ignore_errors=True)
    a, b = os.path.join(root, 'A'), os.path.join(root, 'B'); os.makedirs(a); os.makedirs(b)
    for d in (a, b): shutil.copy(os.path.join(src, 'e2e.db'), os.path.join(d, 'e2e.db'))
    c = sqlite3.connect(os.path.join(b, 'e2e.db')); v0 = version(c); before_ils = v9_ils_expected(c)
    closed = dict(c.execute("SELECT shift_id, expected_cash_minor FROM cash_shifts WHERE status = 'CLOSED'").fetchall()); c.close()
    check(f'{tag}: source is a version-9 database', v0 == 9, v0)
    before = snapshot(os.path.join(b, 'e2e.db'))
    print(f'== {tag}: ' + ', '.join(f'{t}={before[t][1]}' for t in ('users', 'sales', 'returns', 'cash_shifts', 'cash_movements',
                                                                    'sync_outbox')), flush=True)
    res = {}
    for side, jar, wd in (('V9', V9JAR, a), ('V10', V10JAR, b)):
        p = serve(jar, wd)
        try:
            res[side] = answers(os.path.join(wd, 'e2e.db'))
        finally:
            stop(p)
    diffs = [k for k in res['V9'] if res['V9'][k] != strip(res['V10'].get(k))]
    check(f'{tag}: V9 and V10 give identical answers apart from the new fields ({len(res["V9"])} endpoints/invoices/shifts)',
          not diffs, [(k, res['V9'][k], res['V10'].get(k)) for k in diffs[:3]])
    added = added_values(res['V10'], set())
    allowed = {('fx', 'null'), ('foreignChangePaid', '0.0'), ('foreignCashSalesCount', '0'), ('currencies', '[]'), ('currency', '"ILS"'),
               ('cashCurrency', '"ILS"'), ('tenderedForeignMinor', 'null'), ('changeIlsMinor', 'null')}
    check(f'{tag}: the new fields of every pre-existing record are empty / ILS', added <= allowed, sorted(added - allowed)[:8])
    bdb = os.path.join(b, 'e2e.db'); c = sqlite3.connect(bdb)
    check(f'{tag}: version 10, no failed history row', version(c) == 10 and
          c.execute('SELECT COUNT(*) FROM flyway_schema_history WHERE success=0').fetchone()[0] == 0)
    after = rehash(bdb, before)
    changed = [t for t in before if before[t][:3] != after[t][:3] and t not in ('sales', 'cash_movements')]
    control = rehash(os.path.join(a, 'e2e.db'), before)
    unexplained = [t for t in changed if control[t][:3] != after[t][:3]]
    check(f'{tag}: every pre-existing row and column identical after V10, or changed exactly as on the V9 control '
          f'({len(before)} tables; same-as-control: {changed})', not unexplained, unexplained)
    # sales and cash_movements gained one column: their old columns, row by row, are identical and the new one is ILS
    for t, col in (('sales', 'cash_currency'), ('cash_movements', 'currency')):
        cols = before[t][0]; h = hashlib.sha256()
        for r in c.execute(f'SELECT {", ".join(chr(34) + x + chr(34) for x in cols)} FROM "{t}" WHERE rowid <= {before[t][3]} ORDER BY rowid'):
            h.update(repr(r).encode())
        ac = sqlite3.connect(os.path.join(a, 'e2e.db')); hc = hashlib.sha256()
        for r in ac.execute(f'SELECT {", ".join(chr(34) + x + chr(34) for x in cols)} FROM "{t}" WHERE rowid <= {before[t][3]} ORDER BY rowid'):
            hc.update(repr(r).encode())
        ac.close()
        n_ils = c.execute(f"SELECT COUNT(*) FROM {t} WHERE {col} = 'ILS'").fetchone()[0]
        check(f'{tag}: {t}: old columns identical (as the V9 control), new column {col} = ILS for all {before[t][1]} rows',
              h.hexdigest() == hc.hexdigest() and n_ils == before[t][1], (n_ils, before[t][1]))
    tables = {r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    newt = tables - set(before) - {'flyway_schema_history', 'sqlite_sequence'}
    empty = {t: c.execute(f'SELECT COUNT(*) FROM {t}').fetchone()[0] for t in NEW_TABLES if t in tables}
    check(f'{tag}: exactly the V10 tables were added; all empty but the 4 fixed currencies', newt == NEW_TABLES
          and all(n == 0 for t, n in empty.items() if t != 'currencies') and empty.get('currencies') == 4, (newt ^ NEW_TABLES, empty))
    now_ils = dict(c.execute("SELECT shift_id, expected_minor FROM v_shift_cash_expected WHERE currency = 'ILS'").fetchall())
    check(f'{tag}: the ILS drawer figure of every shift is unchanged ({len(before_ils)} shifts); closed shifts equal their stored figure',
          now_ils == before_ils and all(now_ils[s] == e for s, e in closed.items()), [(s, before_ils[s], now_ils.get(s)) for s in before_ils
                                                                                       if before_ils[s] != now_ils.get(s)][:5])
    check(f'{tag}: integrity and foreign keys after V10', c.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
          and not c.execute('PRAGMA foreign_key_check').fetchall())
    bk = glob.glob(os.path.join(b, '*before-v10*'))
    check(f'{tag}: one verified backup before V10, equal to the V9 database', len(bk) == 1 and snapshot(bk[0]) == before, bk)
    c.close()
    # a foreign-cash sale on the migrated database (test fixture rate 3.20; USD 0 counted in the shift)
    p = serve(V10JAR, b)
    try:
        ta, tc = login('shini.admin', 'Admin-Pass-1'), login('shini.cashier', 'Cashier-Pass-1')
        r1 = req('/api/fx/policies/USD', ta, {'acceptCash': True, 'mode': 'MANUAL_DAILY'}, 'PUT')
        r2 = req('/api/fx/settings', ta, {'ilsChangeUnitMinor': 1}, 'PUT')
        r3 = req('/api/fx/rates/manual', ta, {'currency': 'USD', 'rate': '3.20', 'reason': 'Scenario H test fixture', 'confirmDeviation': True})
        cur = req('/api/shifts/current', tc)[1]
        if cur['shift'] is None:
            d = req('/api/drawers', ta, {'name': f'H10 till {tag}'})[1]
            cur = {'shift': req('/api/shifts', tc, {'drawerId': d['drawerId'], 'openingCash': 1000})[1]}
        sh = cur['shift']
        r4 = req(f"/api/shifts/{sh['shiftId']}/currencies", tc, {'currency': 'USD', 'openingAmount': 0})
        prods = [x for x in req('/api/products', tc)[1] if x['quantity'] > 0]
        item = {'items': [{'productId': prods[0]['productId'], 'quantity': 1}], 'paymentMethod': 'CASH', 'cashCurrency': 'USD',
                'appliedRateId': r3[1]['appliedRateId']}
        under = req('/api/sales', tc, dict(item, cashReceivedForeign='0.01'))[1]['fieldErrors']['cashReceivedForeign']
        due = round(float(under.rsplit('still to pay: ', 1)[1].split(' ')[0]) + 0.03, 2)
        r5 = req('/api/sales', tc, dict(item, cashReceivedForeign=str(int(due / 3.2) + 1)))
        c = sqlite3.connect(bdb)
        fx = c.execute('SELECT converted_ils_minor - payable_ils_minor = change_ils_minor FROM payment_fx').fetchall()
        c.close()
        check(f'{tag}: after V10 a USD sale works on the migrated database (policy, rate, shift currency, sale, locked conversion)',
              (r1[0], r2[0], r3[0], r4[0], r5[0]) == (200, 200, 200, 201, 201) and fx == [(1,)], (r1[0], r2[0], r3[0], r4[0], r5, fx))
    finally:
        stop(p)
    # F1: pre-flight refusal (a table named like a V10 table already exists)
    f1 = os.path.join(root, 'F1'); os.makedirs(f1); shutil.copy(os.path.join(src, 'e2e.db'), os.path.join(f1, 'e2e.db'))
    c = sqlite3.connect(os.path.join(f1, 'e2e.db')); c.execute('CREATE TABLE payment_fx (x INTEGER)'); c.commit(); c.close()
    s1 = full_state(os.path.join(f1, 'e2e.db'))
    started = try_start(f1); log = open(os.path.join(f1, 'backend.log')).read()
    check(f'{tag}: F1 V10 refuses to start when one of its tables already exists', not started and 'payment_fx already exists' in log, log[-300:])
    check(f'{tag}: F1 database unchanged, still version 9, no backup written', full_state(os.path.join(f1, 'e2e.db')) == s1
          and s1[0][1] == 9 and not glob.glob(os.path.join(f1, '**', '*before-v10*'), recursive=True))
    c = sqlite3.connect(os.path.join(f1, 'e2e.db')); c.execute('DROP TABLE payment_fx'); c.commit(); c.close()
    started = try_start(f1)
    c = sqlite3.connect(os.path.join(f1, 'e2e.db'))
    check(f'{tag}: F1 after the fix V10 migrates (failed row cleared, version 10, verified backup, integrity ok)', started and version(c) == 10
          and c.execute('SELECT COUNT(*) FROM flyway_schema_history WHERE success=0').fetchone()[0] == 0
          and len(glob.glob(os.path.join(f1, '*before-v10*.db'))) == 1 and c.execute('PRAGMA integrity_check').fetchone()[0] == 'ok')
    c.close()
    check(f'{tag}: the source version-9 database was never written', hashlib.sha256(open(os.path.join(src, 'e2e.db'), 'rb').read()).hexdigest() == SRC_HASH[src])
print(f'SCENARIO H (V9->V10): PASS {total - fails} FAIL {fails}')
sys.exit(1 if fails else 0)
