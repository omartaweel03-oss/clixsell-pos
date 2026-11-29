"""M6.1 performance check (NFR "about 3 seconds"): a disposable store server with 5,000 products and 20,000
completed invoices, all created through the real API (so every V7 rule and V8 outbox trigger runs), then P50 / P95
response times of the main screens' requests. Own temporary folder; removed at the end.

usage: python3 tools/e2e/perf_check.py <store jar> [products] [invoices]
"""
import json, os, random, shutil, statistics, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor

JAR = os.path.realpath(sys.argv[1])
PRODUCTS = int(sys.argv[2]) if len(sys.argv) > 2 else 5000
INVOICES = int(sys.argv[3]) if len(sys.argv) > 3 else 20000
PORT = 8184
LIMIT_MS = 3000
WORK = tempfile.mkdtemp(prefix='clixsell-perf.')


def req(path, token=None, body=None, method=None):
    r = urllib.request.Request(f'http://127.0.0.1:{PORT}{path}', data=None if body is None else json.dumps(body).encode(),
                               method=method, headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=120) as resp:
            return resp.status, json.loads(resp.read() or b'null')
    except urllib.error.HTTPError as e:
        return e.code, None


def login(u, p):
    return req('/api/auth/login', body={'username': u, 'password': p})[1]['token']


proc = subprocess.Popen(['java', '-jar', JAR, '--spring.profiles.active=demo', f'--server.port={PORT}',
                         f'--spring.datasource.url=jdbc:sqlite:{WORK}/perf.db?foreign_keys=on', '--clixsell.db.create-if-missing=true',
                         f'--clixsell.backup.dir={WORK}/backups', '--clixsell.sync.scheduler=false'],
                        stdout=open(os.path.join(WORK, 'server.log'), 'w'), stderr=subprocess.STDOUT, cwd=WORK)
fails = 0
try:
    for _ in range(180):
        try:
            if req('/api/auth/login', body={'username': 'sysadmin', 'password': 'Admin12345'})[0] == 200: break
        except Exception: pass
        time.sleep(0.5)
    admin, cashier = login('shini.admin', 'Admin-Pass-1'), login('shini.cashier', 'Cashier-Pass-1')
    supplier = req('/api/suppliers', admin)[1][0]['name'] if req('/api/suppliers', admin)[1] else 'Perf Supplier'
    t0 = time.time()
    tls = threading.local()

    def add_product(i):
        body = {'name': f'Perf product {i:05d}', 'barcode': f'{29000000 + i:08d}', 'category': ('dairy', 'bakery', 'beverages', 'snacks', 'groceries')[i % 5], 'sellingPrice': 2 + (i % 50) / 10,
                'costPrice': 1 + (i % 40) / 10, 'quantity': 100000, 'minStock': 5, 'supplierName': supplier}
        return req('/api/products', admin, body)[0]

    with ThreadPoolExecutor(4) as ex:
        codes = list(ex.map(add_product, range(PRODUCTS)))
    print(f'products: {codes.count(201)} created in {time.time() - t0:.0f} s', flush=True)
    ids = [p['productId'] for p in req('/api/products', admin)[1] if p['name'].startswith('Perf product')]
    rnd = random.Random(7)
    t0 = time.time()

    invoices = []

    def sell(i):
        r = random.Random(i)
        items = [{'productId': r.choice(ids), 'quantity': r.randint(1, 3)} for _ in range(r.randint(1, 4))]
        code, body = req('/api/sales', cashier, {'items': items, 'paymentMethod': 'CARD'})
        if body and i % 50 == 0: invoices.append(body['invoiceNumber'])
        return code

    with ThreadPoolExecutor(4) as ex:
        codes = list(ex.map(sell, range(INVOICES)))
    print(f'invoices: {codes.count(201)} completed in {time.time() - t0:.0f} s ({INVOICES / (time.time() - t0):.0f}/s)', flush=True)
    if codes.count(201) != INVOICES:
        fails += 1
        print('FAIL not every invoice was recorded', sorted(set(codes)))
    today = time.strftime('%Y-%m-%d')
    checks = [
        ('login', lambda: req('/api/auth/login', body={'username': 'shini.cashier', 'password': 'Cashier-Pass-1'})),
        ('products list (5,000)', lambda: req('/api/products', cashier)),
        ('checkout (1-4 lines)', lambda: req('/api/sales', cashier, {'items': [{'productId': rnd.choice(ids), 'quantity': 1}], 'paymentMethod': 'CARD'})),
        ('invoice lookup', lambda: req('/api/sales/lookup?code=' + rnd.choice(invoices), cashier)),
        ('report summary (today)', lambda: req(f'/api/reports/summary?from={today}&to={today}', admin)),
        ('daily sales (today)', lambda: req(f'/api/reports/daily-sales?from={today}&to={today}', admin)),
        ('top products (today)', lambda: req(f'/api/reports/top-products?from={today}&to={today}', admin)),
        ('inventory report', lambda: req('/api/reports/inventory', admin)),
        ('stock alerts / guardian', lambda: req('/api/guardian/status', admin)),
        ('sync status', lambda: req('/api/sync/status', admin)),
    ]
    print(f'\n{"request":28s} {"P50 ms":>8s} {"P95 ms":>8s} {"max ms":>8s}  (30 runs each; limit {LIMIT_MS} ms)')
    for name, fn in checks:
        times, codes = [], set()
        for _ in range(30):
            s = time.perf_counter(); c = fn()[0]; times.append((time.perf_counter() - s) * 1000); codes.add(c)
        times.sort()
        p50, p95 = statistics.median(times), times[int(0.95 * len(times)) - 1]
        ok = p95 <= LIMIT_MS and codes <= {200, 201}
        if not ok: fails += 1
        print(f'{("PASS " if ok else "FAIL ") + name:28s} {p50:8.0f} {p95:8.0f} {times[-1]:8.0f}  {sorted(codes)}')
    size = os.path.getsize(os.path.join(WORK, 'perf.db'))
    print(f'\ndatabase size: {size / 1e6:.1f} MB; outbox events: see sync status')
    print(f'PERF CHECK: {"PASS" if fails == 0 else "FAIL"} ({fails} failing)')
finally:
    proc.terminate(); proc.wait(60)
    shutil.rmtree(WORK, ignore_errors=True)
sys.exit(1 if fails else 0)
