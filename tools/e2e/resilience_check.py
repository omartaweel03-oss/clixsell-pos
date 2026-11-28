"""Offline & Sync M1 — checkout idempotency and the health endpoint, through the real HTTP API on a disposable
demo database (run via run.sh). Every count is checked against the database rows."""
from safety import require_disposable_db  # stops unless this is the disposable test database
import json, sqlite3, sys, threading, urllib.request, uuid
A = 'http://localhost:8080/api'; DB = require_disposable_db(sys.argv[1]); db = sqlite3.connect(DB); db.isolation_level = None
R = {'pass': 0, 'fail': 0}


def call(p, t=None, m='GET', b=None, timeout=20):
    r = urllib.request.Request(A + p, method=m, data=json.dumps(b).encode() if b is not None else None,
                               headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + t} if t else {})})
    try:
        x = urllib.request.urlopen(r, timeout=timeout); body = x.read()
        return x.status, (json.loads(body) if body else None), dict(x.headers)
    except urllib.error.HTTPError as e:
        body = e.read()
        try: return e.code, (json.loads(body) if body else None), dict(e.headers)
        except ValueError: return e.code, None, dict(e.headers)


def chk(name, a, b):
    ok = a == b; R['pass' if ok else 'fail'] += 1
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else f'  got {a!r} expected {b!r}'))


one = lambda s, *a: db.execute(s, a).fetchone()[0]
T = {}
for u, p in [('shini.admin', 'Admin-Pass-1'), ('neshan.admin', 'Admin-Pass-1'), ('shini.cashier', 'Cashier-Pass-1'),
             ('neshan.cashier', 'Cashier-Pass-1')]:
    T[u] = call('/auth/login', m='POST', b={'username': u, 'password': p})[1]['token']
shini = one("select store_id from stores where name like 'Shini%'")
neshan = one("select store_id from stores where name like 'Neshan%'")
water = one("select product_id from products where store_id=? and name like 'Mineral Water%'", shini)
n_water = one("select product_id from products where store_id=? and quantity >= 5 order by product_id", neshan)
stock = lambda pid: one('select quantity from products where product_id=?', pid)


def footprint():
    return tuple(one(f'select count(*) from {t}') for t in ('sales', 'sale_items', 'payments', 'receipts', 'cheques', 'activity_log'))


def body(key, pid=None, qty=1, method='CARD', extra=None):
    return {'items': [{'productId': pid or water, 'quantity': qty}], 'paymentMethod': method,
            **({'clientRequestId': key} if key else {}), **(extra or {})}


print('--- 1. Health: the LOCAL backend only, no login, no data')
s, b, _ = call('/health')
chk('GET /api/health without login -> 200 {"status":"UP"} and nothing else', (s, b), (200, {'status': 'UP'}))

print('--- 2. Answer lost after the commit: the retry returns the same sale, nothing twice')
key = 'e2e-' + uuid.uuid4().hex
before, st = footprint(), stock(water)
s1, b1, h1 = call('/sales', T['shini.cashier'], 'POST', body(key, qty=2))
chk('first attempt completes (201)', s1, 201)
# the cashier never saw that answer (network lost): the app retries with the SAME id and body
after1 = footprint()
for i in range(3):
    s2, b2, h2 = call('/sales', T['shini.cashier'], 'POST', body(key, qty=2))
    chk(f'retry {i + 1}: 200, same invoice, Idempotent-Replay: true',
        (s2, b2['saleId'], b2['invoiceNumber'], h2.get('Idempotent-Replay')), (200, b1['saleId'], b1['invoiceNumber'], 'true'))
chk('DB: one sale, one line, one payment, one receipt more — and no more after the retries',
    (footprint()[0] - before[0], footprint()[2] - before[2], footprint()[3] - before[3], footprint() == after1), (1, 1, 1, True))
chk('DB: stock taken once (2 pieces)', st - stock(water), 2)
chk('DB: the sale carries the request id', one('select count(*) from sales where client_request_id=?', key), 1)

print('--- 3. The same id with other sale data: refused, nothing changes')
before, st = footprint(), stock(water)
for name, other in [('quantity', body(key, qty=3)), ('payment method', body(key, qty=2, method='CASH')),
                    ('discount', body(key, qty=2, extra={'discountType': 'AMOUNT', 'discountValue': 0.5}))]:
    s, b, _ = call('/sales', T['shini.cashier'], 'POST', other)
    chk(f'other {name} -> 409 REQUEST_KEY_USED', (s, b and b.get('code')), (409, 'REQUEST_KEY_USED'))
chk('DB: nothing changed', (footprint(), stock(water)), (before, st))

print('--- 4. Simultaneous duplicate requests: exactly one sale')
key = 'e2e-' + uuid.uuid4().hex
before, st = footprint(), stock(water)
codes, ids, lock, go = [], [], threading.Lock(), threading.Event()


def worker():
    go.wait()
    s, b, _ = call('/sales', T['shini.cashier'], 'POST', body(key))
    with lock:
        codes.append(s); ids.append(b['saleId'] if b else None)


th = [threading.Thread(target=worker) for _ in range(10)]
[t.start() for t in th]; go.set(); [t.join() for t in th]
chk('10 simultaneous requests: one 201, nine 200', (codes.count(201), codes.count(200)), (1, 9))
chk('all got the same sale', len(set(ids)), 1)
chk('DB: one sale, one payment, stock -1', (footprint()[0] - before[0], footprint()[2] - before[2], st - stock(water)), (1, 1, 1))

print('--- 5. Two stores with the same id: each its own sale, nothing crosses')
key = 'e2e-shared-' + uuid.uuid4().hex[:12]
s1, b1, _ = call('/sales', T['shini.cashier'], 'POST', body(key))
s2, b2, _ = call('/sales', T['neshan.cashier'], 'POST', body(key, pid=n_water))
chk('Shini 201, Neshan 201, different sales', (s1, s2, b1['saleId'] != b2['saleId']), (201, 201, True))
chk('DB: each sale in its own store',
    (one('select store_id from sales where sale_id=?', b1['saleId']), one('select store_id from sales where sale_id=?', b2['saleId'])),
    (shini, neshan))
s3, b3, _ = call('/sales', T['neshan.cashier'], 'POST', body(key, pid=n_water))
chk('Neshan retry -> its own sale (200)', (s3, b3['saleId']), (200, b2['saleId']))
s4, b4, _ = call('/sales', T['neshan.cashier'], 'POST', body(key))
chk("Shini's lines under Neshan's id -> 409, Shini's invoice never shown", (s4, b4.get('code'), 'invoiceNumber' in b4), (409, 'REQUEST_KEY_USED', False))
chk("Neshan cannot sell Shini's product at all (404 for a plain sale)",
    call('/sales', T['neshan.cashier'], 'POST', body(None))[0], 404)

print('--- 6. Cash with a shift and rounding: drawer counted once')
drawer = call('/drawers', T['shini.admin'], 'POST', {'name': 'Resilience Till'})[1]['drawerId']
shift = call('/shifts', T['shini.cashier'], 'POST', {'drawerId': drawer, 'openingCash': 100})[1]['shiftId']
key = 'e2e-' + uuid.uuid4().hex
s1, b1, _ = call('/sales', T['shini.cashier'], 'POST', body(key, method='CASH', extra={'cashReceived': 50}))
s2, b2, _ = call('/sales', T['shini.cashier'], 'POST', body(key, method='CASH', extra={'cashReceived': 50}))
chk('cash sale 201, retry 200 with the same amount due and change', (s1, s2, b2['amountDue'], b2['changeDue']),
    (201, 200, b1['amountDue'], b1['changeDue']))
exp = call('/shifts/current', T['shini.cashier'])[1]['shift']['expectedCash']
chk('drawer: opening 100 + the sale once', round(exp, 2), round(100 + b1['amountDue'], 2))
chk('DB: one cash payment in that shift', one("select count(*) from sales where shift_id=? and status='COMPLETED'", shift), 1)

print('--- 7. Requests without an id behave exactly as before')
before = footprint()
call('/sales', T['shini.cashier'], 'POST', body(None)); call('/sales', T['shini.cashier'], 'POST', body(None))
chk('two requests without an id = two sales', footprint()[0] - before[0], 2)

print('--- 8. Database integrity')
chk('integrity_check', one('pragma integrity_check'), 'ok')
chk('foreign_key_check', db.execute('pragma foreign_key_check').fetchall(), [])
chk('no request id used twice in a store',
    one('select count(*) from (select store_id, client_request_id from sales where client_request_id is not null '
        'group by 1, 2 having count(*) > 1)'), 0)

print(f"\nRESILIENCE CHECK PASS {R['pass']} FAIL {R['fail']}")
sys.exit(1 if R['fail'] else 0)
