"""V11 product requests + Offline & Sync, end to end with the REAL pieces: the store server jar (SQLite in its own
disposable work folder, product requests switched ON for this test only), the central service jar and a disposable
local PostgreSQL 16 (tools/central/pg_disposable.sh). The store reaches the central server only through a local TCP
proxy owned by this test, so the CENTRAL LINK can be cut while the store's own LAN API keeps answering.
Nothing outside the work folder and the disposable cluster is touched; both are removed at the end. No internet.

usage: python3 tools/e2e/product_requests_sync_check.py <store jar> <central jar> [--out results.json]

Stable assertion IDs (PRS-nn), printed as  PASS  [PRS-nn] text  and written to the JSON results (no secrets).
  baseline: two stores registered, synchronized
  offline (central link cut, LAN up): request with a supplied barcode -> approved; request without barcode -> approved
     with a generated barcode; a request with a photo and a private note -> rejected with a reason; another canceled;
     offline sale and return of the approved product; a sync attempt fails as NETWORK, events stay in the outbox
  store server restarted while still disconnected: outbox persisted, nothing lost, nothing sent
  reconnect with a LOST ACKNOWLEDGMENT (central commits, the answer is dropped) -> retry -> one logical effect
  central: right store, product rows once, stock and totals equal to the store, second store untouched,
     no photo / private note / rejection reason / request data / rejected or canceled product names anywhere
SR32 (store products, invoices, returns, inventory updates and pending purchase orders locally while offline) and SR33
(synchronize them with the cloud database when the connection is back) are reported as checked here, with the exact
scope: a LOCAL disposable central service on this machine, NOT a hosted deployment; purchase orders are not part of
this scenario (covered by sync_check.py PO_EVENT).
"""
import json, os, shutil, signal, socket, sqlite3, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, uuid

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), '..', '..'))
STORE_JAR, CENTRAL_JAR = os.path.realpath(sys.argv[1]), os.path.realpath(sys.argv[2])
OUT = sys.argv[sys.argv.index('--out') + 1] if '--out' in sys.argv else None
STORE_PORT, CENTRAL_PORT, PROXY_PORT = 8181, 8097, 8198

WORK = tempfile.mkdtemp(prefix='clixsell-prsync-e2e.')
assert not WORK.startswith(ROOT + os.sep)
DB = os.path.join(WORK, 'store.db')
results, procs = [], {}
NOTE = 'PRIVATE-NOTE-' + uuid.uuid4().hex[:10]
REASON = 'REJECT-REASON-' + uuid.uuid4().hex[:10]
REJECTED_NAME = 'E2E Rejected Snack ' + uuid.uuid4().hex[:6]
CANCELED_NAME = 'E2E Canceled Soap ' + uuid.uuid4().hex[:6]


def check(cid, name, cond, detail=''):
    results.append({'id': cid, 'status': 'PASS' if cond else 'FAIL', 'text': name, 'detail': '' if cond else str(detail)[:400]})
    print(('PASS  ' if cond else 'FAIL  ') + f'[{cid}] ' + name + ('' if cond else '  ' + str(detail)[:400]), flush=True)


def http(port, path, token=None, body=None, method=None, timeout=30, raw=None, ctype='application/json'):
    data = raw if raw is not None else (None if body is None else json.dumps(body).encode())
    r = urllib.request.Request(f'http://127.0.0.1:{port}{path}', data=data, method=method,
                               headers={'Content-Type': ctype, **({'Authorization': 'Bearer ' + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read() or b'null')
    except urllib.error.HTTPError as e:
        try: return e.code, json.loads(e.read() or b'null')
        except Exception: return e.code, None


# ── disposable PostgreSQL + central ─────────────────────────────────────────────────────────────
os.environ.setdefault('CLIXSELL_PG_PORT', '55433')
env_file = subprocess.run([os.path.join(ROOT, 'tools/central/pg_disposable.sh'), 'start'], capture_output=True, text=True, check=True).stdout.strip()
PG = {}
for line in open(env_file):
    k, v = line.replace('export ', '').strip().split('=', 1)
    PG[k] = v
CENV = {**os.environ, **PG, 'CLIXSELL_CENTRAL_PORT': str(CENTRAL_PORT)}


def psql(sql):
    r = subprocess.run(['/usr/lib/postgresql/16/bin/psql', '-h', '127.0.0.1', '-p', PG['CLIXSELL_PG_URL'].split(':')[3].split('/')[0], '-U', PG['CLIXSELL_PG_USER'],
                        '-d', 'clixsell_central', '-At', '-F', '|', '-v', 'ON_ERROR_STOP=1', '-c', sql],
                       env={**os.environ, 'PGPASSWORD': PG['CLIXSELL_PG_PASSWORD']}, capture_output=True, text=True, check=True)
    return [l for l in r.stdout.splitlines() if l]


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
                                       '--clixsell.sync.interval-ms=60000', '--clixsell.sync.initial-delay-ms=600000',
                                       '--clixsell.product-requests.enabled=true', '--clixsell.ai.gemini.endpoint=http://127.0.0.1:9/none'],
                                      stdout=log, stderr=subprocess.STDOUT, cwd=WORK)
    for _ in range(240):
        try:
            if http(STORE_PORT, '/api/auth/login', body={'username': 'sysadmin', 'password': 'Admin12345'})[0] == 200: return
        except Exception: pass
        time.sleep(0.5)
    raise SystemExit('store server did not start')


def stop(name):
    p = procs.pop(name, None)
    if p and p.poll() is None:
        p.send_signal(signal.SIGTERM)
        p.wait(90)


def login(u, pw):
    return http(STORE_PORT, '/api/auth/login', body={'username': u, 'password': pw})[1]['token']


# ── the central link: a TCP proxy owned by this test (pass / cut / drop the next N answers) ─────
link = {'mode': 'pass', 'drop': 0}
active = set()
active_lock = threading.Lock()


def cut_link():
    """Central link DOWN: refuse new connections AND end every open (kept-alive) one through the proxy."""
    link['mode'] = 'cut'
    with active_lock:
        socks = list(active)
    for x in socks:
        try: x.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        try: x.close()
        except OSError: pass


def proxy():
    srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('127.0.0.1', PROXY_PORT)); srv.listen(16)
    while True:
        c, _ = srv.accept()
        if link['mode'] == 'cut':
            c.close(); continue              # the central link is down; the store's LAN API is untouched
        threading.Thread(target=pipe, args=(c,), daemon=True).start()


def pipe(c):
    try:
        s = socket.create_connection(('127.0.0.1', CENTRAL_PORT))
    except OSError:
        c.close(); return
    with active_lock:
        active.update((c, s))

    def up():
        try:
            while (d := c.recv(65536)):
                if link['mode'] == 'cut': break
                s.sendall(d)
        except OSError: pass
    threading.Thread(target=up, daemon=True).start()
    try:
        while (d := s.recv(65536)):
            if d.startswith(b'HTTP/') and link['drop'] > 0:
                link['drop'] -= 1
                time.sleep(0.5)              # the central has answered = committed; the store never sees the answer
                break
            c.sendall(d)
    except OSError: pass
    for x in (c, s):
        try: x.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        try: x.close()
        except OSError: pass
    with active_lock:
        active.difference_update((c, s))


threading.Thread(target=proxy, daemon=True).start()


def store_rows(sql, *a):
    c = sqlite3.connect(f'file:{DB}?mode=ro', uri=True); r = c.execute(sql, a).fetchall(); c.close(); return r


def sync_once(token):
    return http(STORE_PORT, '/api/sync/run', token, body={}, method='POST', timeout=90)[1] or {}


def run_until_ok(token, tries=40):
    last = None
    for _ in range(tries):
        last = sync_once(token)
        if last.get('outcome') in ('OK', 'NOTHING_TO_SEND'): return 'OK'
    return last.get('outcome') if last else None


def submit(token, fields, image=None):
    b = 'prs' + uuid.uuid4().hex
    parts = [f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode() for k, v in fields.items()]
    if image is not None:
        parts.append(f'--{b}\r\nContent-Disposition: form-data; name="image"; filename="p.jpg"\r\nContent-Type: image/jpeg\r\n\r\n'.encode()
                     + image + b'\r\n')
    parts.append(f'--{b}--\r\n'.encode())
    return http(STORE_PORT, '/api/product-requests', token, raw=b''.join(parts), method='POST', ctype=f'multipart/form-data; boundary={b}')


def tiny_jpeg():
    from PIL import Image
    import io
    out = io.BytesIO(); Image.new('RGB', (320, 240), (10, 120, 200)).save(out, 'JPEG'); return out.getvalue()


def ean13(twelve):
    s = sum(int(d) * (1 if i % 2 == 0 else 3) for i, d in enumerate(twelve)); return twelve + str((10 - s % 10) % 10)


try:
    start_central()
    k1 = os.path.join(WORK, 'keys', 'store.key')
    r = subprocess.run(['java', '-jar', STORE_JAR, 'sync-keygen', k1], capture_output=True, text=True)
    pub = next(l for l in r.stdout.splitlines() if l.startswith('MCow'))
    start_store(k1)
    sys_t = login('sysadmin', 'Admin12345')
    inst = http(STORE_PORT, '/api/sync/status', sys_t)[1]['installationId']
    stores = {s['name']: s['storeId'] for s in http(STORE_PORT, '/api/admin/stores', sys_t)[1]}
    adm_a, cash_a = login('shini.admin', 'Admin-Pass-1'), login('shini.cashier', 'Cashier-Pass-1')
    adm_b = login('neshan.admin', 'Admin-Pass-1')
    sa = http(STORE_PORT, '/api/store', adm_a)[1]['storeId']
    sb = http(STORE_PORT, '/api/store', adm_b)[1]['storeId']
    central_admin('register-installation', '--installation', inst, '--name', 'Disposable test installation')
    for sid in sorted(stores.values()):
        central_admin('add-store', '--installation', inst, '--store-id', str(sid), '--name', f'Store {sid}')
    central_admin('add-key', '--installation', inst, '--key-id', 'store-key-0001', '--public-key', pub)
    c, _ = http(STORE_PORT, '/api/sync/config', sys_t, {'centralUrl': f'http://127.0.0.1:{PROXY_PORT}', 'keyId': 'store-key-0001',
                                                       'enabled': True}, 'PUT')
    check('PRS-01', 'baseline: disposable central registered (both stores), synchronization enabled and synchronized',
          c == 200 and run_until_ok(sys_t) == 'OK')
    check('PRS-02', 'product requests are ON in this test profile only (switch passed on the command line)',
          (http(STORE_PORT, '/api/product-requests/status', cash_a)[1] or {}).get('enabled') is True)
    b_snap = psql(f"SELECT entity_type, entity_id, md5(payload::text) FROM entity_snapshots WHERE installation_id = '{inst}' AND store_id = {sb} ORDER BY 1, 2")
    b_events0 = int(psql(f"SELECT COUNT(*) FROM ingested_events WHERE installation_id = '{inst}' AND store_id = {sb}")[0])

    # ── central link cut, LAN up ────────────────────────────────────────────────────────────────
    cut_link()
    out = sync_once(sys_t)
    probe_ok = True
    try:
        with socket.create_connection(('127.0.0.1', PROXY_PORT), 2) as t:
            t.sendall(b'GET /api/health HTTP/1.0\r\n\r\n'); probe_ok = bool(t.recv(16))
    except OSError:
        probe_ok = False
    check('PRS-03', f'central link cut (the test proxy refuses: central unreachable) while the store LAN API answers (sync: {out.get("outcome")})',
          not probe_ok and http(STORE_PORT, '/api/store', adm_a)[0] == 200, out)
    pending0 = http(STORE_PORT, '/api/sync/status', sys_t)[1]['events']['pending']
    tagd = str(int(uuid.uuid4().hex[:8], 16)).ljust(9, '3')[:9]
    supplied = ean13('729' + tagd)
    s1, r1 = submit(cash_a, {'clientRequestId': 'prs-' + uuid.uuid4().hex[:16], 'name': 'E2E Offline Juice 1L', 'barcode': supplied,
                             'source': 'BARCODE_SCAN'})
    s2, r2 = submit(cash_a, {'clientRequestId': 'prs-' + uuid.uuid4().hex[:16], 'name': 'E2E Offline Dates 500g', 'source': 'MANUAL'})
    s3, r3 = submit(cash_a, {'clientRequestId': 'prs-' + uuid.uuid4().hex[:16], 'name': REJECTED_NAME, 'note': NOTE, 'source': 'MANUAL'},
                    image=tiny_jpeg())
    s4, r4 = submit(cash_a, {'clientRequestId': 'prs-' + uuid.uuid4().hex[:16], 'name': CANCELED_NAME, 'source': 'MANUAL'})
    check('PRS-04', 'offline: four requests stored locally (one with a photo and a private note)', [s1, s2, s3, s4] == [201] * 4, [s1, s2, s3, s4, r3])
    q1, q2, q3, q4 = (x['request'] for x in (r1, r2, r3, r4))
    a1 = http(STORE_PORT, f'/api/product-requests/{q1["requestId"]}/approve', adm_a,
              {'version': q1['version'], 'name': 'E2E Offline Juice 1L', 'barcode': supplied, 'category': 'other', 'sellingPrice': 7.5,
               'costPrice': 5, 'openingQuantity': 12, 'minStock': 1, 'supplierName': 'E2E Supplier'}, 'POST')
    a2 = http(STORE_PORT, f'/api/product-requests/{q2["requestId"]}/approve', adm_a,
              {'version': q2['version'], 'name': 'E2E Offline Dates 500g', 'generateBarcode': True, 'category': 'other', 'sellingPrice': 12,
               'openingQuantity': 5, 'supplierName': 'E2E Supplier'}, 'POST')
    pid1, pid2 = (a1[1] or {}).get('createdProductId'), (a2[1] or {}).get('createdProductId')
    gen = store_rows('SELECT barcode FROM products WHERE product_id = ?', pid2)[0][0] if pid2 else None
    check('PRS-05', 'offline approval with the SUPPLIED barcode creates the product with that barcode',
          a1[0] == 200 and store_rows('SELECT barcode FROM products WHERE product_id = ?', pid1) == [(supplied,)], a1)
    check('PRS-06', f'offline approval with a GENERATED barcode ({gen}) creates the product', a2[0] == 200 and bool(gen), a2)
    rj = http(STORE_PORT, f'/api/product-requests/{q3["requestId"]}/reject', adm_a, {'version': q3['version'], 'reason': REASON}, 'POST')
    cn = http(STORE_PORT, f'/api/product-requests/{q4["requestId"]}/cancel', cash_a, {'version': q4['version']}, 'POST')
    check('PRS-07', 'reject and cancel create NO product',
          rj[0] == 200 and cn[0] == 200 and store_rows('SELECT COUNT(*) FROM products WHERE name IN (?, ?)', REJECTED_NAME, CANCELED_NAME) == [(0,)],
          (rj, cn))
    s, sale = http(STORE_PORT, '/api/sales', cash_a, {'items': [{'productId': pid1, 'quantity': 3}], 'paymentMethod': 'CARD'})
    item = store_rows('SELECT sale_item_id FROM sale_items WHERE sale_id = ?', (sale or {}).get('saleId'))[0][0] if s == 201 else None
    rs, _ = http(STORE_PORT, '/api/returns', adm_a, {'saleId': sale['saleId'], 'saleItemId': item, 'quantity': 1, 'reason': 'Damaged',
                                                     'requestKey': str(uuid.uuid4())}) if item else (None, None)
    s2b, _ = http(STORE_PORT, '/api/sales', cash_a, {'items': [{'productId': pid2, 'quantity': 2}], 'paymentMethod': 'CARD'})
    q_local = dict(store_rows('SELECT product_id, quantity FROM products WHERE product_id IN (?, ?)', pid1, pid2))
    check('PRS-08', f'offline sale and return of the approved products: stock {q_local} (12-3+1=10, 5-2=3)',
          s == 201 and rs in (200, 201) and s2b == 201 and q_local == {pid1: 10, pid2: 3}, (s, rs, s2b, q_local))
    out = sync_once(sys_t)
    st = http(STORE_PORT, '/api/sync/status', sys_t)[1]
    pend_before_restart = store_rows("SELECT outbox_id, event_id, payload_hash FROM sync_outbox WHERE status <> 'ACKED' ORDER BY outbox_id")
    check('PRS-09', f'still offline: the attempt fails ({out.get("outcome")}), {len(pend_before_restart)} events wait in the outbox, not "synchronized"',
          out.get('outcome') not in ('OK', 'NOTHING_TO_SEND') and st['synced'] is False and st['events']['pending'] > pending0, (out, st))

    # ── restart while disconnected ──────────────────────────────────────────────────────────────
    stop('store')
    start_store(k1)
    sys_t, adm_a, cash_a = login('sysadmin', 'Admin12345'), login('shini.admin', 'Admin-Pass-1'), login('shini.cashier', 'Cashier-Pass-1')
    pend_after_restart = store_rows("SELECT outbox_id, event_id, payload_hash FROM sync_outbox WHERE status <> 'ACKED' ORDER BY outbox_id")
    check('PRS-10', 'store server restarted while disconnected: the same unsent events are still in the outbox (same ids, hashes, order)',
          pend_after_restart == pend_before_restart and len(pend_after_restart) > 0, (len(pend_before_restart), len(pend_after_restart)))
    central_max = psql(f"SELECT COALESCE(max(outbox_id), 0) FROM ingested_events WHERE installation_id = '{inst}'")[0]
    check('PRS-11', 'nothing from the offline period reached the central server before reconnecting',
          int(central_max) < pend_after_restart[0][0], (central_max, pend_after_restart[0][0]))

    # ── reconnect with a lost acknowledgment, then retry ────────────────────────────────────────
    link['mode'] = 'pass'; link['drop'] = 1
    out = sync_once(sys_t)
    after_lost = int(psql(f"SELECT COUNT(*) FROM ingested_events WHERE installation_id = '{inst}' AND outbox_id >= {pend_after_restart[0][0]}")[0])
    still = store_rows("SELECT COUNT(*) FROM sync_outbox WHERE status <> 'ACKED'")[0][0]
    check('PRS-12', f'lost acknowledgment: the central server committed {after_lost} offline events, the store still has {still} pending',
          after_lost > 0 and still > 0, (out, after_lost, still))
    check('PRS-13', 'retry after reconnecting: synchronized', run_until_ok(sys_t) == 'OK')
    st = http(STORE_PORT, '/api/sync/status', sys_t)[1]
    check('PRS-14', 'status: synchronized, nothing pending', st['synced'] is True and st['events']['pending'] == 0, st)

    # ── central assertions ──────────────────────────────────────────────────────────────────────
    local_ev = [f'{o}|{e}|{h}|{s}|{t}' for o, e, h, s, t in
                store_rows('SELECT outbox_id, event_id, payload_hash, store_id, event_type FROM sync_outbox ORDER BY outbox_id')]
    central_ev = psql(f"SELECT outbox_id, event_id, payload_hash, store_id, event_type FROM ingested_events WHERE installation_id = '{inst}' ORDER BY outbox_id")
    check('PRS-15', f'every store event at the central server exactly once, same id, hash, store, type and order ({len(local_ev)} events)',
          local_ev == central_ev, (len(local_ev), len(central_ev)))
    dups = psql(f"SELECT event_id FROM ingested_events WHERE installation_id = '{inst}' GROUP BY event_id HAVING COUNT(*) > 1")
    check('PRS-16', 'no event stored twice at the central server despite the resend', dups == [], dups)
    snap = dict(l.split('|', 1) for l in psql(f"SELECT entity_id || '@' || store_id, payload::text FROM entity_snapshots WHERE installation_id = '{inst}' "
                                               f"AND entity_type = 'PRODUCT' AND entity_id IN ({pid1}, {pid2})"))
    p1, p2 = json.loads(snap.get(f'{pid1}@{sa}', 'null') or 'null'), json.loads(snap.get(f'{pid2}@{sa}', 'null') or 'null')
    check('PRS-17', 'both approved products at the central server for the CORRECT store, one row each',
          p1 is not None and p2 is not None and len(snap) == 2, list(snap))

    def qty(p):
        if not isinstance(p, dict): return None
        for k in ('quantity', 'stock'):
            if k in p: return p[k]
        inner = p.get('product') if isinstance(p.get('product'), dict) else {}
        return inner.get('quantity')
    check('PRS-18', f'central stock equals the store: {qty(p1)} / {qty(p2)} (store 10 / 3) - no duplicate stock effect',
          qty(p1) == 10 and qty(p2) == 3, (p1, p2))
    pu = int(psql(f"SELECT COUNT(*) FROM ingested_events WHERE installation_id = '{inst}' AND entity_type = 'PRODUCT' AND entity_id = {pid1} "
                  f"AND event_type = 'PRODUCT_UPSERT'")[0])
    lpu = store_rows("SELECT COUNT(*) FROM sync_outbox WHERE entity_type = 'PRODUCT' AND entity_id = ? AND event_type = 'PRODUCT_UPSERT'", pid1)[0][0]
    check('PRS-19', f'product events for the approved product: central {pu} = store {lpu} (approval + stock changes, each once)', pu == lpu, (pu, lpu))
    fin_sales = psql(f"SELECT round(sum((payload->'sale'->>'total')::numeric), 2) FROM financial_records WHERE installation_id = '{inst}' "
                     f"AND event_type = 'SALE_COMPLETED' AND store_id = {sa}")[0]
    loc_sales = store_rows("SELECT round(sum(total), 2) FROM sales WHERE status = 'COMPLETED' AND store_id = ?", sa)[0][0]
    fin_ret = psql(f"SELECT round(sum((payload->>'refund_amount')::numeric), 2) FROM financial_records WHERE installation_id = '{inst}' "
                   f"AND event_type = 'RETURN_RECORDED' AND store_id = {sa}")[0]
    loc_ret = store_rows('SELECT round(sum(refund_amount), 2) FROM returns WHERE store_id = ?', sa)[0][0]
    check('PRS-20', f'store totals equal at the central server: sales {fin_sales} = {loc_sales}, returns {fin_ret} = {loc_ret}',
          float(fin_sales) == float(loc_sales) and float(fin_ret or 0) == float(loc_ret or 0), (fin_sales, loc_sales, fin_ret, loc_ret))
    b_snap2 = psql(f"SELECT entity_type, entity_id, md5(payload::text) FROM entity_snapshots WHERE installation_id = '{inst}' AND store_id = {sb} ORDER BY 1, 2")
    b_events1 = int(psql(f"SELECT COUNT(*) FROM ingested_events WHERE installation_id = '{inst}' AND store_id = {sb}")[0])
    check('PRS-21', 'second store isolated: its central rows and event count unchanged',
          b_snap2 == b_snap and b_events1 == b_events0, (len(b_snap), len(b_snap2), b_events0, b_events1))
    pats = {'private note': NOTE, 'rejection reason': REASON, 'rejected product name': REJECTED_NAME, 'canceled product name': CANCELED_NAME,
            'request id field': 'request_id', 'client request id field': 'client_request', 'JPEG photo bytes (base64)': '/9j/',
            'decision field': 'decision', 'rejection field': 'reject'}
    leaks = {}
    for label, pat in pats.items():
        n_ev = psql(f"SELECT COUNT(*) FROM ingested_events WHERE installation_id = '{inst}' AND payload_text ILIKE '%{pat}%'")[0]
        n_other = psql(f"SELECT (SELECT COUNT(*) FROM entity_snapshots WHERE payload::text ILIKE '%{pat}%') + "
                       f"(SELECT COUNT(*) FROM financial_records WHERE payload::text ILIKE '%{pat}%')")[0]
        if n_ev != '0' or n_other != '0': leaks[label] = (n_ev, n_other)
    check('PRS-22', 'no photo, private note, rejection reason, request/decision data or rejected/canceled product name at the central server '
          f'({len(pats)} patterns searched in events, snapshots and financial records)', leaks == {}, leaks)
    types = psql(f"SELECT DISTINCT entity_type FROM ingested_events WHERE installation_id = '{inst}' ORDER BY 1")
    check('PRS-23', f'no product-request entity type in the synchronized stream ({",".join(types)})', not any('REQUEST' in t for t in types), types)
    check('PRS-24', 'canceled and rejected requests: no product anywhere (store and central)',
          store_rows('SELECT COUNT(*) FROM products WHERE name IN (?, ?)', REJECTED_NAME, CANCELED_NAME) == [(0,)] and
          psql(f"SELECT COUNT(*) FROM entity_snapshots WHERE payload::text LIKE '%{REJECTED_NAME}%' OR payload::text LIKE '%{CANCELED_NAME}%'")[0] == '0')
    check('PRS-25', 'the request records stay local (photo removed on rejection, note kept only in the store database)',
          store_rows('SELECT image IS NULL FROM product_requests WHERE request_id = ?', q3['requestId']) == [(1,)])
except BaseException as x:   # an error is a FAILURE, never a silent pass
    import traceback
    check('PRS-ERR', f'the test stopped with an error: {type(x).__name__}: {x}', False, traceback.format_exc()[-600:])
finally:
    for n in ('store', 'central'):
        try: stop(n)
        except Exception: pass
    try: subprocess.run([os.path.join(ROOT, 'tools/central/pg_disposable.sh'), 'stop', os.path.dirname(env_file)], capture_output=True)
    except Exception: pass
    passes = sum(1 for r in results if r['status'] == 'PASS'); fails = len(results) - passes
    print(f'RESULT: {"ALL PASSED" if fails == 0 else f"{fails} FAILURE(S)"} ({passes} checks passed, {fails} failed)')
    if OUT:
        with open(OUT, 'w', encoding='utf-8') as fh:
            json.dump({'suite': 'product_requests_sync_check', 'storeJar': os.path.basename(STORE_JAR), 'centralJar': os.path.basename(CENTRAL_JAR),
                       'scope': 'local disposable central service + disposable PostgreSQL on this machine (not a hosted deployment)',
                       'results': results}, fh, ensure_ascii=False, indent=1)
    shutil.rmtree(WORK, ignore_errors=True)
    sys.exit(1 if fails or not results else 0)
