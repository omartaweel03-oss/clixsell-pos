"""Offline & Sync M4.1 / M4.2 — end to end with the REAL pieces: the store server jar (SQLite, its own disposable work
folder), the central service jar, and a disposable local PostgreSQL 16 (tools/central/pg_disposable.sh).
Nothing outside the work folder and the disposable cluster is touched; both are removed at the end.

usage: python3 tools/e2e/sync_check.py <store jar> <central jar> [--chaos]

Scenarios (PLAN §2, §3, §7):
  S1 baseline + two stores in ONE installation (A11 SHARED); store 2 not registered yet -> the whole stream stops
     at its first event (visible to both Store Admins, ownStore true/false), nothing skipped; registered -> resumes.
  S2 live sales / returns in both stores interleaved -> full match (every event, same hash, same store, same order).
  S2b a USD cash sale and its two-currency shift close -> central validates and records the locked conversion (C2).
  S3 lost acknowledgment (a proxy drops the central answer after the central committed) -> resend, duplicates only.
  S4 central down: selling continues, events wait, status says so; back up -> synchronized.
  S5 store server killed (-9) with unsent events -> restart -> synchronized, nothing lost or doubled.
  S6 security: revoked key refused; rotation to a new key file; the old key is retired.
  S7 (--chaos, M4.2) many events, central and store server killed -9 repeatedly during uploads -> full match.
Every check ends with a full match: event ids, hashes, stores and order identical; financial records = one-time
events; totals of sales, payments and returns per store identical (D7).
"""
import json, os, random, shutil, signal, socket, sqlite3, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), '..', '..'))
STORE_JAR, CENTRAL_JAR = os.path.realpath(sys.argv[1]), os.path.realpath(sys.argv[2])
CHAOS = '--chaos' in sys.argv
STORE_PORT, CENTRAL_PORT, PROXY_PORT = 8180, 8095, 8196
ONCE = ('SALE_COMPLETED', 'SALE_CANCELED', 'RETURN_RECORDED', 'MOVEMENT_RECORDED', 'SHIFT_OPENED', 'SHIFT_CLOSED',
        'CHEQUE_RECORDED', 'CHEQUE_STATUS', 'CHEQUE_REFUND_CREATED', 'CHEQUE_REFUND_DECIDED', 'PO_EVENT', 'STOCK_ADJUSTED')

WORK = tempfile.mkdtemp(prefix='clixsell-sync-e2e.')
assert not WORK.startswith(ROOT + os.sep)
DB = os.path.join(WORK, 'store.db')
fails = total = 0
procs = {}


def check(name, cond, detail=''):
    global fails, total
    total += 1
    if not cond: fails += 1
    print(('PASS ' if cond else 'FAIL ') + name + ('' if cond else '  ' + str(detail)[:500]), flush=True)


def http(port, path, token=None, body=None, method=None, timeout=30):
    r = urllib.request.Request(f'http://127.0.0.1:{port}{path}', data=None if body is None else json.dumps(body).encode(),
                               method=method, headers={'Content-Type': 'application/json',
                                                       **({'Authorization': 'Bearer ' + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read() or b'null')
    except urllib.error.HTTPError as e:
        try: return e.code, json.loads(e.read() or b'null')
        except Exception: return e.code, None


# ── disposable PostgreSQL + central ─────────────────────────────────────────────────────────────
env_file = subprocess.run([os.path.join(ROOT, 'tools/central/pg_disposable.sh'), 'start'], capture_output=True, text=True, check=True).stdout.strip()
PG = {}
for line in open(env_file):
    k, v = line.replace('export ', '').strip().split('=', 1)
    PG[k] = v
CENV = {**os.environ, **PG, 'CLIXSELL_CENTRAL_PORT': str(CENTRAL_PORT)}


def psql(sql):
    out = subprocess.run(['/usr/lib/postgresql/16/bin/psql', '-h', '127.0.0.1', '-p', PG['CLIXSELL_PG_URL'].split(':')[3].split('/')[0],
                          '-U', PG['CLIXSELL_PG_USER'], '-d', 'clixsell_central', '-At', '-F', '|', '-v', 'ON_ERROR_STOP=1', '-c', sql],
                         env={**os.environ, 'PGPASSWORD': PG['CLIXSELL_PG_PASSWORD']}, capture_output=True, text=True, check=True)
    return [l for l in out.stdout.splitlines() if l]


def central_admin(*args):
    r = subprocess.run(['java', '-jar', CENTRAL_JAR, 'admin', *args], env=CENV, capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr


def start_central():
    log = open(os.path.join(WORK, 'central.log'), 'a')
    procs['central'] = subprocess.Popen(['java', '-jar', CENTRAL_JAR], env=CENV, stdout=log, stderr=subprocess.STDOUT, cwd=WORK)
    for _ in range(120):
        try:
            if http(CENTRAL_PORT, '/api/health')[0] == 200: return
        except Exception: pass
        time.sleep(0.5)
    raise SystemExit('central did not start')


def start_store(key_file):
    log = open(os.path.join(WORK, 'store.log'), 'a')
    procs['store'] = subprocess.Popen(['java', '-jar', STORE_JAR, '--spring.profiles.active=demo', f'--server.port={STORE_PORT}',
                                       f'--spring.datasource.url=jdbc:sqlite:{DB}?foreign_keys=on', '--clixsell.db.create-if-missing=true',
                                       f'--clixsell.backup.dir={WORK}/backups', f'--clixsell.sync.private-key-file={key_file}',
                                       '--clixsell.sync.interval-ms=60000', '--clixsell.sync.initial-delay-ms=600000'],
                                      stdout=log, stderr=subprocess.STDOUT, cwd=WORK)
    for _ in range(180):
        try:
            # ready = it answers AND its startup work (System Admin, demo data) is done: a login succeeds
            if http(STORE_PORT, '/api/auth/login', body={'username': 'sysadmin', 'password': 'Admin12345'})[0] == 200: return
        except Exception: pass
        time.sleep(0.5)
    raise SystemExit('store server did not start')


def kill(name, sig=signal.SIGTERM):
    p = procs.pop(name, None)
    if p and p.poll() is None:
        p.send_signal(sig)
        p.wait(60)


def login(u, pw):
    return http(STORE_PORT, '/api/auth/login', body={'username': u, 'password': pw})[1]['token']


# ── a TCP proxy that can drop the central's answer (lost acknowledgment) ─────────────────────────
proxy_mode = {'drop': 0}


def proxy():
    srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('127.0.0.1', PROXY_PORT)); srv.listen(16)
    while True:
        c, _ = srv.accept()
        threading.Thread(target=pipe, args=(c,), daemon=True).start()


def pipe(c):
    try:
        s = socket.create_connection(('127.0.0.1', CENTRAL_PORT))
    except OSError:
        c.close(); return

    def up():
        try:
            while (d := c.recv(65536)): s.sendall(d)
        except OSError: pass
    threading.Thread(target=up, daemon=True).start()
    try:
        while (d := s.recv(65536)):
            # a new response starts: drop it (and the connection) while drops are requested — per response, so a
            # kept-alive connection cannot dodge it
            if d.startswith(b'HTTP/') and proxy_mode['drop'] > 0:
                proxy_mode['drop'] -= 1
                time.sleep(0.5)  # the central has answered = committed; the store never sees it
                break
            c.sendall(d)
    except OSError: pass
    for x in (c, s):
        try: x.shutdown(socket.SHUT_RDWR)  # wakes the other thread's recv and really ends the connection
        except OSError: pass
        try: x.close()
        except OSError: pass


threading.Thread(target=proxy, daemon=True).start()


# ── verification ───────────────────────────────────────────────────────────────────────────────
def store_rows(sql, *a):
    c = sqlite3.connect(f'file:{DB}?mode=ro', uri=True); r = c.execute(sql, a).fetchall(); c.close(); return r


def full_match(tag, inst):
    st = [f'{o}|{e}|{h}|{s}|{t}' for o, e, h, s, t in
          store_rows('SELECT outbox_id, event_id, payload_hash, store_id, event_type FROM sync_outbox ORDER BY outbox_id')]
    ce = psql(f"SELECT outbox_id, event_id, payload_hash, store_id, event_type FROM ingested_events WHERE installation_id = '{inst}' ORDER BY outbox_id")
    check(f'{tag}: every event at the central server, same id, hash, store, type and order ({len(st)} events)', st == ce,
          f'store {len(st)} central {len(ce)} first diff {next((a, b) for a, b in zip(st + [None] * len(ce), ce + [None] * len(st)) if a != b) if st != ce else ""}')
    once = store_rows(f"SELECT COUNT(*) FROM sync_outbox WHERE event_type IN {ONCE}")[0][0]
    fin = int(psql(f"SELECT COUNT(*) FROM financial_records WHERE installation_id = '{inst}'")[0])
    check(f'{tag}: financial records = one-time events ({once}), none twice', fin == once, (fin, once))
    acked = store_rows("SELECT status, COUNT(*) FROM sync_outbox GROUP BY status")
    check(f'{tag}: every store event ACKED', acked == [('ACKED', len(st))], acked)
    # D7 totals per store
    s_sales = {s: f'{t:.2f}' for s, t in store_rows("SELECT store_id, round(sum(total), 2) FROM sales WHERE status = 'COMPLETED' GROUP BY store_id")}
    c_sales = dict(l.split('|') for l in psql(f"SELECT store_id, round(sum((payload->'sale'->>'total')::numeric), 2) FROM financial_records "
                                              f"WHERE installation_id = '{inst}' AND event_type = 'SALE_COMPLETED' GROUP BY store_id"))
    s_pay = {s: f'{t:.2f}' for s, t in store_rows("SELECT s.store_id, round(sum(p.amount), 2) FROM payments p JOIN sales s ON s.sale_id = p.sale_id "
                                                  "WHERE s.status = 'COMPLETED' GROUP BY s.store_id")}
    c_pay = dict(l.split('|') for l in psql(f"SELECT store_id, round(sum((payload->'payment'->>'amount')::numeric), 2) FROM financial_records "
                                            f"WHERE installation_id = '{inst}' AND event_type = 'SALE_COMPLETED' GROUP BY store_id"))
    s_ret = {s: f'{t:.2f}' for s, t in store_rows("SELECT store_id, round(sum(refund_amount), 2) FROM returns GROUP BY store_id")}
    c_ret = dict(l.split('|') for l in psql(f"SELECT store_id, round(sum((payload->>'refund_amount')::numeric), 2) FROM financial_records "
                                            f"WHERE installation_id = '{inst}' AND event_type = 'RETURN_RECORDED' GROUP BY store_id"))
    norm = lambda d: {int(k): f'{float(v):.2f}' for k, v in d.items()}
    check(f'{tag}: D7 totals per store identical (sales {norm(s_sales)}, payments, returns {norm(s_ret)})',
          norm(s_sales) == norm(c_sales) and norm(s_pay) == norm(c_pay) and norm(s_ret) == norm(c_ret),
          (s_sales, c_sales, s_pay, c_pay, s_ret, c_ret))


def run_until(token, want, tries=60):
    last = None
    for _ in range(tries):
        last = http(STORE_PORT, '/api/sync/run', token, body={}, method='POST', timeout=90)[1]
        if last and last.get('outcome') in want: return last['outcome']
        if last and last.get('outcome') == 'NOTHING_TO_SEND' and 'OK' in want: return 'OK'
    return last and last.get('outcome')


def sell(token, product, n=1, method='CARD'):
    return http(STORE_PORT, '/api/sales', token, body={'items': [{'productId': product, 'quantity': n}], 'paymentMethod': method})


try:
    start_central()
    k1 = os.path.join(WORK, 'keys', 'store.key')
    r = subprocess.run(['java', '-jar', STORE_JAR, 'sync-keygen', k1], capture_output=True, text=True)
    pub = next(l for l in r.stdout.splitlines() if l.startswith('MCow'))
    fp_store = r.stdout.split('Fingerprint (compare it by phone or in person): ')[1].split()[0]
    check('keygen: owner-only key file, public key and fingerprint printed, private key not printed',
          r.returncode == 0 and oct(os.stat(k1).st_mode & 0o777) == '0o600' and open(k1).read().splitlines()[1] not in r.stdout)
    start_store(k1)
    sys_t = login('sysadmin', 'Admin12345')
    st = http(STORE_PORT, '/api/sync/status', sys_t)[1]
    inst = st['installationId']
    check('store server: V8 baseline present, not configured, never "synced" before setup',
          st['configured'] is False and st['synced'] is False and st['events']['pending'] > 0, st)
    stores = {s['name']: s['storeId'] for s in http(STORE_PORT, '/api/admin/stores', sys_t)[1]}
    s1, s2 = sorted(stores.values())[:2]
    central_admin('register-installation', '--installation', inst, '--name', 'Shared store server')
    central_admin('add-store', '--installation', inst, '--store-id', str(s1), '--name', 'Store one')
    code, out = central_admin('add-key', '--installation', inst, '--key-id', 'store-key-0001', '--public-key', pub)
    check('central: key registered; its fingerprint equals the one the store server printed', code == 0 and fp_store in out, out)
    c, _ = http(STORE_PORT, '/api/sync/config', sys_t, {'centralUrl': f'http://127.0.0.1:{PROXY_PORT}', 'keyId': 'store-key-0001',
                                                       'enabled': True}, 'PUT')
    check('store: System Admin enables synchronization', c == 200)

    # S1: store 2 not registered -> the shared stream stops at its first event, visibly, nothing skipped
    o = run_until(sys_t, ('BLOCKED',))
    blocked = http(STORE_PORT, '/api/sync/status', sys_t)[1]
    first_s2 = store_rows('SELECT min(outbox_id) FROM sync_outbox WHERE store_id = ?', s2)[0][0]
    check('S1: stream stops at the first event of the unregistered store (head-of-line, not skipped)',
          o == 'BLOCKED' and blocked['blockedAt']['outboxId'] == first_s2 and blocked['lastErrorCode'] == 'STORE_NOT_REGISTERED'
          and blocked['lastAckedOutboxId'] == first_s2 - 1, (o, blocked))
    a1 = http(STORE_PORT, '/api/sync/status', login('shini.admin', 'Admin-Pass-1'))[1]
    a2 = http(STORE_PORT, '/api/sync/status', login('neshan.admin', 'Admin-Pass-1'))[1]
    own = {s: http(STORE_PORT, '/api/store', login(u, 'Admin-Pass-1'))[1]['storeId'] for s, u in (('a', 'shini.admin'), ('b', 'neshan.admin'))}
    check('S1: each Store Admin is told whether the blocking event is its own store (no other details)',
          a1['blockedAt']['ownStore'] == (own['a'] == s2) and a2['blockedAt']['ownStore'] == (own['b'] == s2),
          (a1['blockedAt'], a2['blockedAt']))
    blocked_admin = a1 if own['a'] == s2 else a2
    check('S1: the blocked store is never told "synchronized"', blocked_admin['synced'] is False, blocked_admin)
    _, out = central_admin('status', '--installation', inst)
    check('S1: the central administrator sees the block and its reason', f'BLOCKED at outbox {first_s2}: STORE_NOT_REGISTERED' in out, out)
    check('S1: nothing after the block was applied at the central server',
          psql(f"SELECT max(outbox_id) FROM ingested_events WHERE installation_id = '{inst}'")[0] == str(first_s2 - 1))
    central_admin('add-store', '--installation', inst, '--store-id', str(s2), '--name', 'Store two')
    o = run_until(sys_t, ('OK',))
    st = http(STORE_PORT, '/api/sync/status', sys_t)[1]
    check('S1: after registration the stream resumes from the blocked event; synchronized', o == 'OK' and st['synced'] is True
          and st['blockedAt'] is None, st)
    full_match('S1 baseline', inst)

    # S2: live work in both stores, interleaved
    cash = {s: login(u, 'Cashier-Pass-1') for s, u in ((own['a'], 'shini.cashier'), (own['b'], 'neshan.cashier'))}
    prods = {s: [p['productId'] for p in http(STORE_PORT, '/api/products', cash[s])[1] if p['quantity'] > 20][:3] for s in cash}
    sold = []
    for i in range(6):
        for s in cash:
            c, b = sell(cash[s], prods[s][i % len(prods[s])], 1 + i % 2)
            sold.append((s, c, b and b.get('saleId')))
    check('S2: 12 interleaved sales in two stores', all(c == 201 for _, c, _ in sold), [c for _, c, _ in sold])
    adm = {own['a']: login('shini.admin', 'Admin-Pass-1'), own['b']: login('neshan.admin', 'Admin-Pass-1')}
    for s, _, sid in sold[:4]:
        item = store_rows('SELECT sale_item_id FROM sale_items WHERE sale_id = ?', sid)[0][0]
        c, _ = http(STORE_PORT, '/api/returns', adm[s], {'saleId': sid, 'saleItemId': item, 'quantity': 1, 'reason': 'Damaged'})
    st = http(STORE_PORT, '/api/sync/status', sys_t)[1]
    check('S2: new work makes the status "waiting", not synchronized', st['synced'] is False and st['events']['pending'] > 0, st)
    check('S2: synchronized again', run_until(sys_t, ('OK',)) == 'OK')
    full_match('S2 live, two stores', inst)

    # S2b (multi-currency, V10/C2): a USD cash sale in store a, its shift closed in ILS and USD -> the central server
    # validates and records the locked conversion; nothing differs from the store
    sa, ca = own['a'], cash[own['a']]
    c1, _ = http(STORE_PORT, '/api/fx/policies/USD', adm[sa], {'acceptCash': True, 'mode': 'MANUAL_DAILY'}, method='PUT')
    c2, _ = http(STORE_PORT, '/api/fx/settings', adm[sa], {'ilsChangeUnitMinor': 1}, method='PUT')
    c3, r = http(STORE_PORT, '/api/fx/rates/manual', adm[sa], {'currency': 'USD', 'rate': '3.20', 'reason': 'E2E test fixture rate',
                                                             'confirmDeviation': True})
    rate_id = r and r.get('appliedRateId')
    c4, d = http(STORE_PORT, '/api/drawers', adm[sa], {'name': 'FX E2E till'})
    c5, sh = http(STORE_PORT, '/api/shifts', ca, {'drawerId': d and d.get('drawerId'), 'openingCash': 1000, 'foreignOpening': {'USD': 0}})
    item = {'items': [{'productId': prods[sa][0], 'quantity': 1}], 'paymentMethod': 'CASH', 'cashCurrency': 'USD', 'appliedRateId': rate_id}
    c6, under = http(STORE_PORT, '/api/sales', ca, dict(item, cashReceivedForeign='0.01'))
    msg = (under or {}).get('fieldErrors', {}).get('cashReceivedForeign', '')
    due = round(float(msg.rsplit('still to pay: ', 1)[1].split(' ')[0]) + 0.03, 2) if 'still to pay' in msg else 0
    usd = int(due / 3.2) + 1
    c7, fxs = http(STORE_PORT, '/api/sales', ca, dict(item, cashReceivedForeign=str(usd)))
    fx = (fxs or {}).get('fx') or {}
    check('S2b: USD sale at the locked test rate 3.20; converted = floor(USD x rate); change = converted - due (ILS)',
          (c1, c2, c3, c4, c5, c6, c7) == (200, 200, 200, 201, 201, 400, 201) and fx.get('rate') == '3.20'
          and fx.get('convertedIlsMinor') == usd * 320 and fx.get('changeIlsMinor') == usd * 320 - round(due * 100),
          (c1, c2, c3, c4, c5, c6, c7, msg, fx))
    cur = http(STORE_PORT, '/api/shifts/current', ca)[1]['shift']
    c8, closed = http(STORE_PORT, f"/api/shifts/{sh['shiftId']}/close", ca, {'countedCash': cur['expectedCash'],
                                                                           'foreignCounts': {'USD': {'counted': usd}}})
    check('S2b: shift closed with ILS and USD counted (no differences)', c8 == 200 and closed['currencies'][0]['countedMinor'] == usd * 100
          and closed['currencies'][0]['differenceMinor'] == 0, (c8, closed))
    check('S2b: synchronized', run_until(sys_t, ('OK',)) == 'OK')
    full_match('S2b foreign cash', inst)
    row = psql(f"SELECT currency || '|' || tendered_foreign_minor || '|' || ils_per_unit_ppm || '|' || converted_ils_minor || '|' "
               f"|| payable_ils_minor || '|' || change_ils_minor FROM fx_sale_payments WHERE installation_id = '{inst}'")
    local = store_rows("SELECT currency || '|' || tendered_foreign_minor || '|' || ils_per_unit_ppm || '|' || converted_ils_minor || '|' "
                       "|| payable_ils_minor || '|' || change_ils_minor FROM payment_fx")
    check('S2b: the central server recorded exactly the store\'s locked conversion (one row)', row == [r[0] for r in local] and len(row) == 1,
          (row, local))
    sc = psql(f"SELECT payload->'currencies'->0->>'counted_minor' FROM financial_records WHERE installation_id = '{inst}' "
              f"AND event_type = 'SHIFT_CLOSED' AND entity_id = {sh['shiftId']}")
    check('S2b: SHIFT_CLOSED at the central server carries the USD count', sc == [str(usd * 100)], sc)

    # S3: lost acknowledgment
    for s in cash: sell(cash[s], prods[s][0])
    proxy_mode['drop'] = 1
    o = run_until(sys_t, ('NETWORK', 'ERROR'), 3)
    applied_before = int(psql(f"SELECT last_applied_outbox_id FROM installations WHERE installation_id = '{inst}'")[0])
    waiting = store_rows("SELECT COUNT(*) FROM sync_outbox WHERE status = 'PENDING'")[0][0]
    check('S3: the answer was lost after the central server committed; the store still has them pending',
          o in ('NETWORK', 'ERROR') and waiting > 0 and applied_before == store_rows('SELECT max(outbox_id) FROM sync_outbox')[0][0], (o, waiting))
    dup_before = int(psql(f"SELECT coalesce(sum(duplicates), 0) FROM ingest_audit WHERE installation_id = '{inst}'")[0])
    check('S3: resend after the lost answer', run_until(sys_t, ('OK',)) == 'OK')
    dup_after = int(psql(f"SELECT coalesce(sum(duplicates), 0) FROM ingest_audit WHERE installation_id = '{inst}'")[0])
    check('S3: the central server saw only duplicates (nothing applied twice)', dup_after - dup_before == waiting, (dup_after - dup_before, waiting))
    full_match('S3 lost acknowledgment', inst)

    # S4: central down -> selling continues
    kill('central', signal.SIGKILL)
    c, _ = sell(cash[own['a']], prods[own['a']][1])
    o = run_until(sys_t, ('NETWORK',), 2)
    st = http(STORE_PORT, '/api/sync/status', sys_t)[1]
    check('S4: central down: the sale still succeeds; the attempt fails as NETWORK; events wait; not synchronized',
          c == 201 and o == 'NETWORK' and st['lastErrorCode'] == 'NETWORK' and st['events']['pending'] > 0 and not st['synced'], (c, o, st))
    start_central()
    check('S4: central back: synchronized', run_until(sys_t, ('OK',)) == 'OK')
    full_match('S4 central outage', inst)

    # S5: store server killed with unsent events
    for s in cash: sell(cash[s], prods[s][2])
    kill('store', signal.SIGKILL)
    start_store(k1)
    sys_t = login('sysadmin', 'Admin12345')
    check('S5: after kill -9 and restart the waiting events are still there and are sent', run_until(sys_t, ('OK',)) == 'OK')
    full_match('S5 store server killed', inst)

    # S6: revocation and rotation
    central_admin('revoke-key', '--installation', inst, '--key-id', 'store-key-0001')
    sell(login('shini.cashier', 'Cashier-Pass-1'), prods[own['a']][0])
    o = run_until(sys_t, ('REFUSED',), 2)
    st = http(STORE_PORT, '/api/sync/status', sys_t)[1]
    check('S6: a revoked key is refused (AUTH_KEY_REVOKED); nothing acknowledged', o == 'REFUSED' and st['lastErrorCode'] == 'AUTH_KEY_REVOKED'
          and st['events']['pending'] > 0, (o, st))
    k2 = os.path.join(WORK, 'keys', 'store2.key')
    r = subprocess.run(['java', '-jar', STORE_JAR, 'sync-keygen', k2], capture_output=True, text=True)
    pub2 = next(l for l in r.stdout.splitlines() if l.startswith('MCow'))
    central_admin('add-key', '--installation', inst, '--key-id', 'store-key-0002', '--public-key', pub2, '--rotating')
    kill('store')
    start_store(k2)
    sys_t = login('sysadmin', 'Admin12345')
    http(STORE_PORT, '/api/sync/config', sys_t, {'centralUrl': f'http://127.0.0.1:{PROXY_PORT}', 'keyId': 'store-key-0002', 'enabled': True}, 'PUT')
    check('S6: rotation: the new key works', run_until(sys_t, ('OK',)) == 'OK')
    keys = psql(f"SELECT key_id || ':' || status FROM installation_keys WHERE installation_id = '{inst}' ORDER BY key_id")
    check('S6: the new key is ACTIVE, the old one REVOKED', keys == ['store-key-0001:REVOKED', 'store-key-0002:ACTIVE'], keys)
    full_match('S6 key rotation', inst)

    if CHAOS:
        # S7 (M4.2): many events; central and store killed -9 at random moments during uploads
        rnd = random.Random(20261129)
        tokens = {s: login(u, 'Cashier-Pass-1') for s, u in ((own['a'], 'shini.cashier'), (own['b'], 'neshan.cashier'))}
        codes = []
        for _ in range(150):
            s = rnd.choice(list(tokens))
            codes.append(sell(tokens[s], rnd.choice(prods[s]))[0])
        # a sale refused for lack of stock is a normal 409 (and writes no event); every accepted one must arrive
        check(f'S7: {codes.count(201)} more sales recorded while synchronization is pending (others refused for stock: 409)',
              codes.count(201) >= 100 and set(codes) <= {201, 409}, sorted(set(codes)))
        for round_ in range(6):
            def runs():
                for _ in range(3):
                    try: http(STORE_PORT, '/api/sync/run', sys_t, body={}, method='POST', timeout=20)
                    except Exception: pass  # the server may be killed under it: that is the point
            t = threading.Thread(target=runs)
            t.start()
            time.sleep(rnd.uniform(0.05, 0.6))
            victim = 'central' if round_ % 3 != 2 else 'store'
            kill(victim, signal.SIGKILL)
            t.join(60)
            if victim == 'central': start_central()
            else:
                start_store(k2); sys_t = login('sysadmin', 'Admin12345')
                tokens = {s: login(u, 'Cashier-Pass-1') for s, u in ((own['a'], 'shini.cashier'), (own['b'], 'neshan.cashier'))}
            for _ in range(10):
                s = rnd.choice(list(tokens)); sell(tokens[s], rnd.choice(prods[s]))
        check('S7: after six kills (-9) synchronization completes', run_until(sys_t, ('OK',), 120) == 'OK')
        full_match('S7 chaos', inst)
        q = int(psql(f"SELECT COUNT(*) FROM quarantined_events WHERE installation_id = '{inst}'")[0])
        check('S7: nothing quarantined (sealed payloads never changed across retries and restarts)', q == 0, q)

    # logs never hold keys, signatures or payloads
    logs = open(os.path.join(WORK, 'store.log')).read() + open(os.path.join(WORK, 'central.log')).read()
    secrets = [open(k).read().splitlines()[1] for k in (k1, k2)]
    check('logs: no private key, no signature header value, no payload', not any(s in logs for s in secrets)
          and 'X-ClixSell-Signature:' not in logs and '"invoice_number"' not in logs)
finally:
    for n in list(procs): kill(n, signal.SIGKILL)
    subprocess.run([os.path.join(ROOT, 'tools/central/pg_disposable.sh'), 'stop', PG.get('CLIXSELL_PG_DIR', os.path.dirname(env_file))])
    keep = os.environ.get('CLIXSELL_SYNC_KEEP') == '1'
    if keep: print('work folder kept:', WORK)
    else: shutil.rmtree(WORK, ignore_errors=True)
print(f'SYNC E2E{" + CHAOS" if CHAOS else ""}: PASS {total - fails} FAIL {fails}')
sys.exit(1 if fails else 0)
