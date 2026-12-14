"""Graduation overnight performance / stress check (NFR Performance: common actions within 3 seconds).

A disposable store server (own temporary folder outside the project, demo profile, explicit database path, port 8188),
filled THROUGH THE REAL API (so every database rule and outbox trigger runs):
  * 5,000 products, then 20,000 completed sales by 2 cashiers on 8 concurrent connections (latency of every checkout
    recorded: this is checkout under concurrent load);
  * a 120 s mixed workload with 12 concurrent virtual users (checkout 50 %, product list = POS search/barcode source 20 %,
    invoice lookup 10 %, reports 10 %, Guardian dashboard 5 %, inventory 5 %): average, P50, P95, P99, max, error rate;
  * the heavy screens one by one (30 runs each) at 20,000 sales, then again after growing to EXTRA more sales
    (default 30,000 -> 50,000 in total);
  * POS search and barcode lookup are done by the app over the product list it loaded (lib/screens/pos/pos_page.dart);
    the server part is the list request, measured here; the in-app filter over 5,000 rows is timed here in Python as
    an upper bound of the same linear scan.
Resources: the server's RSS and CPU seconds (from /proc), database size, SQLITE_BUSY / "database is locked" in the log.

Margins: by default 30 % of the products are priced at or below cost (750 below, 750 equal), so almost every invoice
is a Guardian loss alert: a WORST CASE for Guardian Mode. With the word "realistic" as the 5th argument every cost is
70 % of the price (no loss alerts from the data itself). The number of Guardian alerts and the answer size are printed.

usage: python3 tools/e2e/perf_stress_check.py <store jar> [products=5000] [sales=20000] [extra=30000] [worstcase|realistic]
"""
import json, os, random, shutil, statistics, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor

JAR = os.path.realpath(sys.argv[1])
PRODUCTS = int(sys.argv[2]) if len(sys.argv) > 2 else 5000
SALES = int(sys.argv[3]) if len(sys.argv) > 3 else 20000
EXTRA = int(sys.argv[4]) if len(sys.argv) > 4 else 30000
REALISTIC = len(sys.argv) > 5 and sys.argv[5] == 'realistic'
PORT, LIMIT_MS = 8188, 3000
PROJECT = os.path.realpath(os.path.join(os.path.dirname(__file__), '..', '..'))
WORK = tempfile.mkdtemp(prefix='clixsell-perfstress.')
assert not WORK.startswith(PROJECT + os.sep)
DB = os.path.join(WORK, 'perf.db')
fails = 0


def req(path, token=None, body=None, method=None, timeout=120):
    r = urllib.request.Request(f'http://127.0.0.1:{PORT}{path}', data=None if body is None else json.dumps(body).encode(), method=method,
                               headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read() or b'null')
    except urllib.error.HTTPError as e:
        return e.code, None
    except Exception:
        return 0, None


def timed(fn):
    s = time.perf_counter(); code = fn()[0]; return (time.perf_counter() - s) * 1000, code


def pct(xs, p):
    xs = sorted(xs); return xs[min(len(xs) - 1, max(0, int(round(p / 100 * len(xs))) - 1))]


def stats_line(name, ms, codes, ok_codes=(200, 201)):
    global fails
    err = sum(1 for c in codes if c not in ok_codes)
    p95 = pct(ms, 95)
    ok = p95 <= LIMIT_MS and err == 0
    if not ok: fails += 1
    bad = sorted({c for c in codes if c not in ok_codes})
    print(f'{("PASS " if ok else "FAIL ") + name:34s} {len(ms):6d} {statistics.mean(ms):8.1f} {pct(ms, 50):8.1f} {p95:8.1f} {pct(ms, 99):8.1f} {max(ms):8.1f}  '
          f'{100 * err / len(codes):5.2f}%' + (f'  (status {bad})' if bad else ''), flush=True)


HDR = f'{"request":34s} {"n":>6s} {"avg ms":>8s} {"P50":>8s} {"P95":>8s} {"P99":>8s} {"max":>8s}  errors'


def proc_usage(pid):
    try:
        rss = int([l for l in open(f'/proc/{pid}/status') if l.startswith('VmRSS')][0].split()[1]) / 1024
        st = open(f'/proc/{pid}/stat').read().split(')')[1].split()
        cpu = (int(st[11]) + int(st[12])) / os.sysconf('SC_CLK_TCK')
        return rss, cpu
    except Exception:
        return None, None


print(f'environment: {os.cpu_count()} CPUs, {os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30:.1f} GiB RAM, '
      f'{[l for l in subprocess.run(["java", "-version"], capture_output=True, text=True).stderr.splitlines() if not l.startswith("Picked up")][0]}, Linux container (not Windows)', flush=True)
proc = subprocess.Popen(['java', '-jar', JAR, '--spring.profiles.active=demo', f'--server.port={PORT}',
                         f'--spring.datasource.url=jdbc:sqlite:{DB}?foreign_keys=on', '--clixsell.db.create-if-missing=true',
                         f'--clixsell.backup.dir={WORK}/backups', '--clixsell.sync.scheduler=false'],
                        stdout=open(os.path.join(WORK, 'server.log'), 'w'), stderr=subprocess.STDOUT, cwd=WORK)
try:
    for _ in range(240):
        if req('/api/auth/login', body={'username': 'sysadmin', 'password': 'Admin12345'})[0] == 200: break
        time.sleep(0.5)
    tok = lambda u, p: req('/api/auth/login', body={'username': u, 'password': p})[1]['token']
    admin, c1, c2 = tok('shini.admin', 'Admin-Pass-1'), tok('shini.cashier', 'Cashier-Pass-1'), tok('shini.cashier2', 'Cashier-Pass-1')
    req('/api/guardian/status', admin, {'enabled': True}, 'PUT')
    t0 = time.time()

    def add_product(i):
        return req('/api/products', admin, {'name': f'Perf product {i:05d}', 'barcode': f'{29000000 + i:08d}', 'category': ('dairy', 'bakery', 'beverages', 'snacks', 'groceries')[i % 5],
                                            'sellingPrice': 2 + (i % 50) / 10, 'costPrice': round((2 + (i % 50) / 10) * 0.7, 2) if REALISTIC else 1 + (i % 40) / 10, 'quantity': 1000000, 'minStock': 5, 'supplierName': 'Perf Supplier'})[0]
    with ThreadPoolExecutor(4) as ex:
        pc = list(ex.map(add_product, range(PRODUCTS)))
    print(f'products: {pc.count(201)}/{PRODUCTS} created in {time.time() - t0:.0f} s', flush=True)
    plist = [p for p in req('/api/products', admin)[1] if p['name'].startswith('Perf product')]
    ids = [p['productId'] for p in plist]
    invoices, inv_lock = [], threading.Lock()

    def sell(i, token=None):
        r = random.Random(i)
        items = [{'productId': r.choice(ids), 'quantity': r.randint(1, 3)} for _ in range(r.randint(1, 4))]
        b = {'items': items, 'paymentMethod': r.choice(['CARD', 'CASH', 'WALLET']), 'clientRequestId': f'perf-{i:07d}'}
        if b['paymentMethod'] == 'CASH': b['cashReceived'] = 1000
        s = time.perf_counter(); code, body = req('/api/sales', token or (c1 if i % 2 else c2), b)
        if body and i % 40 == 0:
            with inv_lock: invoices.append(body['invoiceNumber'])
        return (time.perf_counter() - s) * 1000, code

    t0 = time.time()
    with ThreadPoolExecutor(8) as ex:
        seed = list(ex.map(sell, range(SALES)))
    dt_ = time.time() - t0
    print(f'sales: {sum(1 for _, c in seed if c == 201)}/{SALES} completed in {dt_:.0f} s ({SALES / dt_:.0f}/s) on 8 concurrent connections', flush=True)
    print('\n' + HDR)
    stats_line(f'checkout under load (8 conc., {SALES})', [m for m, _ in seed], [c for _, c in seed], (201,))

    # in-app search / barcode filter over the loaded list (same linear scan the app does)
    q = [p['name'].lower() for p in plist]; bcs = [p['barcode'] for p in plist]
    s = time.perf_counter()
    for k in range(200):
        needle = f'{k * 13 % PRODUCTS:05d}'; [i for i, n in enumerate(q) if needle in n]; bcs.index(f'{29000000 + k * 7 % PRODUCTS:08d}')
    print(f'{"(in-app) search + barcode match":34s} {200:6d} {(time.perf_counter() - s) * 1000 / 200:8.3f}  per keystroke over {PRODUCTS} rows (Python; Dart is similar or faster)')

    today = time.strftime('%Y-%m-%d'); month_start = time.strftime('%Y-%m-01'); year = time.strftime('%Y')

    def heavy(label):
        print(f'\nheavy screens one by one at {one_count()} completed sales ({label}), 30 runs each')
        print(HDR)
        for name, fn in [
            ('login', lambda: req('/api/auth/login', body={'username': 'shini.cashier', 'password': 'Cashier-Pass-1'})),
            (f'products list ({PRODUCTS}) = POS search source', lambda: req('/api/products', c1)),
            ('invoice lookup by number', lambda: req('/api/sales/lookup?code=' + random.choice(invoices), c1)),
            ('checkout (1-4 lines)', lambda: (sell(random.randint(10**8, 9 * 10**8), c1)[1], None)),
            ('report summary (this month)', lambda: req(f'/api/reports/summary?from={month_start}&to={today}', admin)),
            ('daily sales (this month)', lambda: req(f'/api/reports/daily-sales?from={month_start}&to={today}', admin)),
            ('monthly sales (this year)', lambda: req(f'/api/reports/monthly-sales?year={year}', admin)),
            ('top products (this month)', lambda: req(f'/api/reports/top-products?from={month_start}&to={today}', admin)),
            ('inventory report', lambda: req('/api/reports/inventory', admin)),
            ('Guardian dashboard (this month)', lambda: req('/api/guardian/dashboard', admin)),
            ('Guardian alerts', lambda: req('/api/guardian/alerts', admin)),
            ('sync status (outbox)', lambda: req('/api/sync/status', admin)),
        ]:
            ms, cs = [], []
            for _ in range(30):
                m, c = timed(fn); ms.append(m); cs.append(c)
            stats_line(name, ms, cs)
        st, al = req('/api/guardian/alerts', admin)
        size = len(json.dumps(al)) if al else 0
        print(f'{"  Guardian alerts in this month":34s} {len((al or {}).get("alerts") or []):6d} alerts, answer {size / 1024:.0f} KiB '
              f'({"realistic margins" if REALISTIC else "worst case: 30 % of products at or below cost"})', flush=True)

    def one_count():
        import sqlite3
        c = sqlite3.connect(f'file:{DB}?mode=ro', uri=True)
        try: return c.execute("select count(*) from sales where status='COMPLETED'").fetchone()[0]
        finally: c.close()

    heavy('after seeding')

    # mixed workload
    print('\nmixed workload: 12 virtual users for 120 s')
    lat, lock, stop = {}, threading.Lock(), threading.Event()
    mix = ([('checkout', None)] * 10 + [('products list (search source)', lambda: req('/api/products', c1))] * 4 +
           [('invoice lookup', lambda: req('/api/sales/lookup?code=' + random.choice(invoices), c1))] * 2 +
           [('report summary', lambda: req(f'/api/reports/summary?from={month_start}&to={today}', admin)),
            ('top products', lambda: req(f'/api/reports/top-products?from={month_start}&to={today}', admin))] +
           [('Guardian dashboard', lambda: req('/api/guardian/dashboard', admin))] + [('inventory report', lambda: req('/api/reports/inventory', admin))])
    counter = [10**9]

    def vu(n):
        r = random.Random(n)
        while not stop.is_set():
            name, fn = r.choice(mix)
            if fn is None:
                with lock: counter[0] += 1; k = counter[0]
                m, c = sell(k)
            else:
                m, c = timed(fn)
            with lock: lat.setdefault(name, []).append((m, c))
    u0 = proc_usage(proc.pid)
    ths = [threading.Thread(target=vu, args=(n,)) for n in range(12)]
    [t.start() for t in ths]; time.sleep(120); stop.set(); [t.join() for t in ths]
    u1 = proc_usage(proc.pid)
    print(HDR)
    total = sum(len(v) for v in lat.values())
    for name, v in sorted(lat.items()):
        stats_line(name, [m for m, _ in v], [c for _, c in v])
    print(f'throughput: {total / 120:.0f} requests/s; server CPU {((u1[1] - u0[1]) / 120) * 100:.0f} % of one core on average; RSS {u1[0]:.0f} MiB')

    # grow
    if EXTRA:
        t0 = time.time()
        with ThreadPoolExecutor(8) as ex:
            more = list(ex.map(sell, range(SALES, SALES + EXTRA)))
        print(f'\ngrew by {sum(1 for _, c in more if c == 201)}/{EXTRA} sales in {time.time() - t0:.0f} s', flush=True)
        heavy(f'after growing to {SALES + EXTRA}')
    rss, cpu = proc_usage(proc.pid)
    size = os.path.getsize(DB) / 1e6
    busy = sum(1 for l in open(os.path.join(WORK, 'server.log'), errors='replace') if 'SQLITE_BUSY' in l or 'database is locked' in l)
    s5 = sum(1 for l in open(os.path.join(WORK, 'server.log'), errors='replace') if ' ERROR ' in l)
    print(f'\nserver: RSS {rss:.0f} MiB, CPU {cpu:.0f} s in total; database {size:.1f} MB; SQLITE_BUSY/locked lines: {busy}; ERROR lines: {s5}')
    if busy: fails += 1
    print(f'PERF STRESS CHECK: {"PASS" if fails == 0 else "FAIL"} ({fails} failing)')
finally:
    proc.terminate(); proc.wait(60)
    shutil.rmtree(WORK, ignore_errors=True)
sys.exit(1 if fails else 0)
