"""Update deferral during sales, shifts and product-request approval, on the REAL backend jar (disposable work folder,
product requests ON for this test only, quiet period shortened to 6 s FOR THIS TEST ONLY so it finishes quickly; the
shipped default is 600 s). Reads GET /api/system/update-readiness exactly as the updater does (loopback only).

usage: python3 tools/e2e/update_deferral_check.py <store jar> [--out results.json]
Stable IDs UD-nn. It proves the server's answer to the updater; the updater's own DEFERRED handling is covered by the
Windows real-update evidence (toolkit readiness "Not now: OPEN_SHIFTS, RECENT_ACTIVITY") and the updater unit tests.
"""
import json, os, shutil, subprocess, sys, tempfile, time, urllib.error, urllib.request, uuid

JAR = os.path.realpath(sys.argv[1]); OUT = sys.argv[sys.argv.index('--out') + 1] if '--out' in sys.argv else None
PORT, QUIET = 8183, 6
WORK = tempfile.mkdtemp(prefix='clixsell-deferral-e2e.'); DB = os.path.join(WORK, 'store.db')
results = []


def check(cid, name, cond, detail=''):
    results.append({'id': cid, 'status': 'PASS' if cond else 'FAIL', 'text': name, 'detail': '' if cond else str(detail)[:300]})
    print(('PASS  ' if cond else 'FAIL  ') + f'[{cid}] {name}' + ('' if cond else f'  {detail}'), flush=True)


def http(path, token=None, body=None, method=None, raw=None, ctype='application/json'):
    data = raw if raw is not None else (None if body is None else json.dumps(body).encode())
    r = urllib.request.Request(f'http://127.0.0.1:{PORT}/api{path}', data=data, method=method,
                               headers={'Content-Type': ctype, **({'Authorization': 'Bearer ' + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=30) as x:
            b = x.read(); return x.status, (json.loads(b) if b[:1] in (b'{', b'[') else None)
    except urllib.error.HTTPError as e:
        b = e.read()
        try: return e.code, json.loads(b) if b else None
        except ValueError: return e.code, None


def ready(): return http('/system/update-readiness')[1]


def wait_quiet():
    for _ in range(40):
        r = ready()
        if r and 'RECENT_ACTIVITY' not in r['reasons']: return r
        time.sleep(1)
    return ready()


p = subprocess.Popen(['java', '-jar', JAR, '--spring.profiles.active=demo', f'--server.port={PORT}',
                      f'--spring.datasource.url=jdbc:sqlite:{DB}?foreign_keys=on', '--clixsell.db.create-if-missing=true',
                      f'--clixsell.backup.dir={WORK}/b', '--clixsell.product-requests.enabled=true',
                      f'--clixsell.update.quiet-period-seconds={QUIET}'], stdout=open(os.path.join(WORK, 'log'), 'w'), stderr=subprocess.STDOUT, cwd=WORK)
try:
    for _ in range(240):
        try:
            if http('/auth/login', body={'username': 'sysadmin', 'password': 'Admin12345'})[0] == 200: break
        except Exception: pass
        time.sleep(0.5)
    adm = http('/auth/login', body={'username': 'shini.admin', 'password': 'Admin-Pass-1'})[1]['token']
    cash = http('/auth/login', body={'username': 'shini.cashier', 'password': 'Cashier-Pass-1'})[1]['token']
    r = wait_quiet()
    check('UD-01', f'idle store: safe to update ({r["reasons"]}, open shifts {r["openShifts"]})', r['safeToUpdate'] is True, r)
    prod = [x for x in http('/products', cash)[1] if x['quantity'] > 5][0]['productId']
    s, _ = http('/sales', cash, {'items': [{'productId': prod, 'quantity': 1}], 'paymentMethod': 'CARD'})
    r = ready()
    check('UD-02', f'right after a SALE: not safe ({r["reasons"]})', s == 201 and 'RECENT_ACTIVITY' in r['reasons'] and not r['safeToUpdate'], (s, r))
    wait_quiet()
    _, drawer = http('/drawers', adm, {'name': 'Deferral till ' + uuid.uuid4().hex[:4]}, 'POST')
    s, shift = http('/shifts', cash, {'drawerId': drawer['drawerId'], 'openingCash': 50}, 'POST')
    r = wait_quiet()
    check('UD-03', f'OPEN SHIFT (after the quiet period): still not safe ({r["reasons"]})', s == 201 and 'OPEN_SHIFTS' in r['reasons'] and not r['safeToUpdate'], (s, r))
    b = 'ud' + uuid.uuid4().hex
    raw = (f'--{b}\r\nContent-Disposition: form-data; name="clientRequestId"\r\n\r\nud-{uuid.uuid4().hex[:16]}\r\n'
           f'--{b}\r\nContent-Disposition: form-data; name="name"\r\n\r\nDeferral Juice\r\n'
           f'--{b}\r\nContent-Disposition: form-data; name="source"\r\n\r\nMANUAL\r\n--{b}--\r\n').encode()
    s, sub = http('/product-requests', cash, raw=raw, method='POST', ctype=f'multipart/form-data; boundary={b}')
    shift_id = shift['shiftId']
    s2 = http(f'/shifts/{shift_id}/close', cash, {'countedCash': 50, 'version': shift.get('version', 0)}, 'POST')[0]
    r = wait_quiet()
    check('UD-04', f'shift closed, quiet again: safe ({r["reasons"]})', r['safeToUpdate'] is True, (s2, r))
    req = sub['request']
    s, apr = http(f'/product-requests/{req["requestId"]}/approve', adm, {'version': req['version'], 'name': 'Deferral Juice', 'generateBarcode': True,
                                                                      'category': 'other', 'sellingPrice': 4, 'costPrice': 2, 'openingQuantity': 3, 'minStock': 1,
                                                                      'supplierName': 'E2E Supplier'}, 'POST')
    r = ready()
    check('UD-05', f'right after a PRODUCT-REQUEST APPROVAL: not safe ({r["reasons"]})', s == 200 and 'RECENT_ACTIVITY' in r['reasons'], (s, apr, r))
    r = wait_quiet()
    check('UD-06', f'quiet period over: safe again ({r["reasons"]})', r['safeToUpdate'] is True, r)
    s, _ = http('/products/999999', adm, {'name': 'x', 'category': 'other', 'sellingPrice': 1}, 'PUT')
    r = ready()
    check('UD-07', f'a write the application refuses (HTTP {s}) still counts as activity: not safe ({r["reasons"]})', s >= 400 and 'RECENT_ACTIVITY' in r['reasons'], (s, r))
    wait_quiet()
    s, _ = http('/products/999999', cash, {'name': 'x'}, 'PUT')
    r = ready()
    check('UD-07B', f'observation: a write refused by the security layer (HTTP {s}, nothing written) does not reset the quiet clock ({r["reasons"]})',
          s == 403, (s, r))
    check('UD-08', f'quiet period reported to the updater is the configured one ({r["quietPeriodSeconds"]} s in this test; shipped default 600 s)',
          r['quietPeriodSeconds'] == QUIET, r)
except BaseException as x:
    check('UD-ERR', f'the test stopped with an error: {type(x).__name__}: {x}', False)
finally:
    p.terminate(); p.wait(60)
    passes = sum(1 for r in results if r['status'] == 'PASS'); fails = len(results) - passes
    print(f'RESULT: {"ALL PASSED" if fails == 0 else f"{fails} FAILURE(S)"} ({passes} checks passed, {fails} failed)')
    if OUT:
        json.dump({'suite': 'update_deferral_check', 'results': results}, open(OUT, 'w', encoding='utf-8'), ensure_ascii=False, indent=1)
    shutil.rmtree(WORK, ignore_errors=True)
    sys.exit(1 if fails or not results else 0)
