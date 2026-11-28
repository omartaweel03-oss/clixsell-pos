"""Offline & Sync M1 — backend crash and restart, on a DISPOSABLE database of its own.

Starts the backend jar itself (demo profile) on a NEW database in a NEW temporary folder outside the project,
with an explicit database path (never a default path, never a real database), then:
  1. a sale completes; the backend is killed (kill -9) right after; restarted; the retry with the same request id
     returns the same sale — nothing twice;
  2. 80 checkouts are sent at once and the backend is killed in the middle; after the restart every checkout is
     retried with its own id: exactly 80 sales exist — none lost, none doubled — stock, payments and receipts
     agree, and the database is intact.
Usage: CLIXSELL_E2E=1 python3 m1_restart_check.py <backend.jar> <out-dir>"""
import json, os, shutil, signal, sqlite3, subprocess, sys, tempfile, threading, time, urllib.request, uuid

if os.environ.get('CLIXSELL_E2E') != '1':
    sys.exit('E2E SAFETY STOP: CLIXSELL_E2E=1 is not set')
JAR, OUT = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
PROJECT = os.path.realpath(os.path.join(os.path.dirname(__file__), '..', '..'))
os.makedirs(OUT, exist_ok=True)
WORK = tempfile.mkdtemp(prefix='clixsell-m1-restart.')
if os.path.realpath(WORK).startswith(PROJECT + os.sep):
    sys.exit('E2E SAFETY STOP: work folder inside the project')
DB = os.path.join(WORK, 'e2e.db')
A = 'http://127.0.0.1:8080/api'
R = {'pass': 0, 'fail': 0}


def chk(name, a, b):
    ok = a == b; R['pass' if ok else 'fail'] += 1
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else f'  got {a!r} expected {b!r}'), flush=True)


def call(p, t=None, m='GET', b=None, timeout=20):
    r = urllib.request.Request(A + p, method=m, data=json.dumps(b).encode() if b is not None else None,
                               headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + t} if t else {})})
    try:
        x = urllib.request.urlopen(r, timeout=timeout); body = x.read()
        return x.status, (json.loads(body) if body else None)
    except urllib.error.HTTPError as e:
        body = e.read()
        try: return e.code, (json.loads(body) if body else None)
        except ValueError: return e.code, None


def port_free():
    try:
        urllib.request.urlopen(A + '/health', timeout=2)
        return False
    except Exception:
        return True


proc = None


def start(n):
    global proc
    log = open(os.path.join(OUT, f'backend_{n}.log'), 'w')
    proc = subprocess.Popen(['java', '-jar', JAR, '--spring.profiles.active=demo', f'--spring.datasource.url=jdbc:sqlite:{DB}?foreign_keys=on',
                             '--clixsell.db.create-if-missing=true', f'--clixsell.backup.dir={WORK}/backups'],
                            cwd=WORK, stdout=log, stderr=subprocess.STDOUT)
    for _ in range(150):
        if proc.poll() is not None: sys.exit(f'backend exited, see {OUT}/backend_{n}.log')
        try:
            if call('/auth/login', m='POST', b={'username': 'sysadmin', 'password': 'Admin12345'})[0] == 200 and \
               call('/auth/login', m='POST', b={'username': 'neshan.cashier', 'password': 'Cashier-Pass-1'})[0] == 200:
                return
        except Exception:
            pass
        time.sleep(1)
    sys.exit('backend did not start')


def crash():
    proc.send_signal(signal.SIGKILL); proc.wait(30)
    for _ in range(30):
        if port_free(): return
        time.sleep(0.5)


if not port_free():
    sys.exit('E2E SAFETY STOP: something already answers on port 8080')
try:
    start(1)
    tok = lambda: call('/auth/login', m='POST', b={'username': 'shini.cashier', 'password': 'Cashier-Pass-1'})[1]['token']
    T = tok()
    db = sqlite3.connect(DB); db.isolation_level = None
    one = lambda s, *a: db.execute(s, a).fetchone()[0]
    # a product of its own with enough stock for every checkout (the demo products hold too few)
    AD = call('/auth/login', m='POST', b={'username': 'shini.admin', 'password': 'Admin-Pass-1'})[1]['token']
    s, p = call('/products', AD, 'POST', {'name': 'M1 Restart Water', 'barcode': '7291110000998', 'category': 'beverages',
                                         'sellingPrice': 2, 'quantity': 500, 'minStock': 1, 'supplierName': 'M1'})
    chk('test product with 500 in stock', s, 201)
    water = p['productId']
    stock0 = one('select quantity from products where product_id=?', water)
    sale = lambda key: {'items': [{'productId': water, 'quantity': 1}], 'paymentMethod': 'CARD', 'clientRequestId': key}

    print('--- 1. Killed right after a sale, restarted, retried')
    k1 = 'rs-' + uuid.uuid4().hex
    s, b = call('/sales', T, 'POST', sale(k1))
    chk('sale completed (201)', s, 201)
    sales_before = one('select count(*) from sales')
    crash()
    chk('backend killed (kill -9)', proc.poll() is not None, True)
    start(2); T = tok()
    s2, b2 = call('/sales', T, 'POST', sale(k1))
    chk('after the restart the retry returns the same sale (200)', (s2, b2['saleId'], b2['invoiceNumber']), (200, b['saleId'], b['invoiceNumber']))
    chk('DB: no second sale', one('select count(*) from sales'), sales_before)

    N = 80
    print(f'--- 2. {N} checkouts at once, killed in the middle, every one retried after the restart')
    keys = ['rs-burst-' + uuid.uuid4().hex for _ in range(N)]
    stock1 = one('select quantity from products where product_id=?', water)
    first = {}

    def send(k):
        try:
            first[k] = call('/sales', T, 'POST', sale(k), timeout=10)[0]
        except Exception as e:
            first[k] = type(e).__name__

    th = [threading.Thread(target=send, args=(k,)) for k in keys]
    [t.start() for t in th]
    time.sleep(0.1)
    crash()
    [t.join() for t in th]
    done_before = sum(1 for v in first.values() if v == 201)
    print(f'   answers before the crash: {done_before} × 201, {N - done_before} without an answer', flush=True)
    chk('the crash really interrupted checkouts in flight (some had no answer)', N - done_before > 0, True)
    start(3); T = tok()
    db2 = sqlite3.connect(DB); db2.isolation_level = None
    committed = db2.execute(f"select count(*) from sales where client_request_id in ({','.join('?' * N)})", keys).fetchone()[0]
    print(f'   sales found in the database after the restart: {committed}', flush=True)
    chk('every answered sale is in the database (no answered sale lost)', committed >= done_before, True)
    codes = [call('/sales', T, 'POST', sale(k))[0] for k in keys]
    print(f'   retry answers: {dict((c, codes.count(c)) for c in sorted(set(codes)))}', flush=True)
    chk('retries: 200 for the sales committed before the crash, 201 for the others',
        (codes.count(200), codes.count(201)), (committed, N - committed))
    one2 = lambda s, *a: db2.execute(s, a).fetchone()[0]
    chk(f'DB: exactly {N} sales for the {N} checkouts',
        one2(f"select count(*) from sales where client_request_id in ({','.join('?' * N)})", *keys), N)
    chk('DB: one payment and one receipt per sale',
        (one2(f"select count(*) from payments p join sales s on s.sale_id=p.sale_id where s.client_request_id in ({','.join('?' * N)})", *keys),
         one2(f"select count(*) from receipts r join sales s on s.sale_id=r.sale_id where s.client_request_id in ({','.join('?' * N)})", *keys)), (N, N))
    chk(f'DB: stock taken exactly {N} times', stock1 - one2('select quantity from products where product_id=?', water), N)
    chk('DB: no completed sale without its payment, line or receipt (nothing half-written)',
        one2("select count(*) from sales s where s.status='COMPLETED' and (not exists (select 1 from payments p where p.sale_id=s.sale_id) "
             "or not exists (select 1 from sale_items i where i.sale_id=s.sale_id) or not exists (select 1 from receipts r where r.sale_id=s.sale_id))"), 0)
    chk('integrity_check', one2('pragma integrity_check'), 'ok')
    chk('foreign_key_check', db2.execute('pragma foreign_key_check').fetchall(), [])
    chk(f'total stock taken = {1 + N} (1 + {N})', stock0 - one2('select quantity from products where product_id=?', water), 1 + N)
finally:
    if proc and proc.poll() is None:
        proc.terminate(); proc.wait(30)
    if os.path.realpath(WORK).startswith(tempfile.gettempdir()) and os.path.basename(WORK).startswith('clixsell-m1-restart.'):
        shutil.rmtree(WORK, ignore_errors=True)

print(f"\nM1 RESTART CHECK PASS {R['pass']} FAIL {R['fail']}")
sys.exit(1 if R['fail'] else 0)
