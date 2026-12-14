"""Graduation overnight check: financial integrity under concurrency, duplicates, crashes, backup/restore and no internet.

Runs the REAL store server jar on a NEW database in a NEW temporary folder (never a real database, never the project
folder), with the demo profile, its own port (8186) and an unreachable internet proxy (as in the offline-internet
suite), then verifies the DATABASE ROWS, not only the HTTP answers:

  A  2 cashiers x 6 threads: 360 mixed checkouts (cash with cash received, card, wallet, bank transfer, cheque, USD cash
     at a manual rate), random percent / amount discounts; one request in three is sent 3 times AT ONCE with the same
     clientRequestId -> exactly one sale per id, same sale id in every answer, never a 5xx.
  B  stock race: 40 concurrent 1-unit checkouts of a product with 10 in stock -> exactly 10 sales, stock 0, never < 0;
     a too-large quantity -> refused, nothing written.
  C  every completed sale: subtotal = sum of lines, line = qty x unit price, discount <= store maximum, tax = 16 % of
     (subtotal - discount) rounded half-up, total = subtotal - discount + tax, payment = total + cash rounding, cash
     rounding = nearest 0.10 (exact half up) for ILS cash only, change = tendered - payable, one receipt.
  D  returns: partial, complete, over-return refused, the same request key 4 times at once -> one return; refunds of a
     fully returned sale = what was paid; never more than paid; stock = initial - sold + returned for every product.
  E  historical exchange rates: a USD sale keeps the rate it was sold at after the rate changes; payment_fx: converted -
     payable = change.
  F  suspended invoices: suspend 6, resume and complete 3, cancel 3 -> stock only for the completed ones.
  G  cash drawers: each cashier's expected cash computed HERE from the rows = the database view = the closing record;
     closing with that count -> difference 0.
  H  store isolation: Neshan cannot read, return or resume Shini's sales; lists never contain Shini rows.
  I  kill -9 in the middle of 80 concurrent checkouts, restart, retry every id -> exactly 80 sales, invariants hold,
     PRAGMA integrity_check ok.
  J  backup through the API while cashiers sell, restore into a new folder with the restore tool -> the restored copy
     passes integrity_check and has the same money totals as the database had at the backup.
  K  discount edge cases: a percent discount equal to the store maximum, and the retry (same clientRequestId) of a
     percent-discount checkout whose exact discount has more than 2 decimals -> must be accepted / return the same sale.
  L  discount boundaries and retries: 0 %, just below / at / just above the maximum (also amounts that round to the
     maximum), a 0.10 product, a 9,999,999.00 invoice, another store with 17 % tax and a 20 % maximum, ILS cash rounding
     with the change, USD cash, returns of a discounted sale, the drawer view and the sync outbox after requests sent
     3 times at once, and kill -9 in the middle of 30 percent-discount checkouts followed by a retry of every id.
Only rows created by this check are verified (the demo data's own sales are left out). Refused answers are listed per
section with the server's reason, so every FAIL can be classified.

usage: python3 tools/e2e/deep_financial_check.py <store jar> [out dir]
"""
import json, os, random, shutil, signal, sqlite3, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, uuid
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal, ROUND_HALF_UP

JAR = os.path.realpath(sys.argv[1])
OUT = os.path.realpath(sys.argv[2]) if len(sys.argv) > 2 else None
PROJECT = os.path.realpath(os.path.join(os.path.dirname(__file__), '..', '..'))
PORT = 8186
WORK = tempfile.mkdtemp(prefix='clixsell-deepfin.')
assert not WORK.startswith(PROJECT + os.sep), 'work folder must be outside the project'
DB = os.path.join(WORK, 'deep.db')
R = {'pass': 0, 'fail': 0}; FAILS = []
ERRS = []; ERR_LOCK = threading.Lock()  # every non-2xx answer: (path, status, code, message), printed per section
proc = None


def chk(sec, name, got, exp):
    ok = got == exp
    R['pass' if ok else 'fail'] += 1
    print(('PASS ' if ok else 'FAIL ') + f'[{sec}] {name}' + ('' if ok else f': got {got!r}, expected {exp!r}'), flush=True)
    if not ok: FAILS.append(f'[{sec}] {name}')


def req(path, token=None, method=None, body=None, timeout=60):
    r = urllib.request.Request(f'http://127.0.0.1:{PORT}/api{path}', data=None if body is None else json.dumps(body).encode(),
                               method=method, headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            b = resp.read(); return resp.status, (json.loads(b) if b else None)
    except urllib.error.HTTPError as e:
        b = e.read()
        try: body = json.loads(b) if b else None
        except ValueError: body = None
        with ERR_LOCK:
            ERRS.append((path.split('?')[0], e.code, str((body or {}).get('code') or (body or {}).get('error') or '')[:40],
                         (str((body or {}).get('message') or '') + ' ' + json.dumps((body or {}).get('fieldErrors') or {}, ensure_ascii=False))[:200]))
        return e.code, body
    except (urllib.error.URLError, ConnectionError, TimeoutError, OSError) as e:
        return 0, {'error': str(e)}


def start():
    global proc
    env = dict(os.environ)
    # internet unreachable for the JVM (as the offline-internet suite): every outbound proxy is a dead local port
    env['JAVA_TOOL_OPTIONS'] = ('-Djava.net.useSystemProxies=false -Dhttp.proxyHost=127.0.0.1 -Dhttp.proxyPort=9 '
                                '-Dhttps.proxyHost=127.0.0.1 -Dhttps.proxyPort=9 -DsocksProxyHost=127.0.0.1 -DsocksProxyPort=9')
    proc = subprocess.Popen(['java', '-jar', JAR, '--spring.profiles.active=demo', f'--server.port={PORT}',
                             f'--spring.datasource.url=jdbc:sqlite:{DB}?foreign_keys=on', '--clixsell.db.create-if-missing=true',
                             f'--clixsell.backup.dir={WORK}/backups', '--clixsell.sync.scheduler=false'],
                            stdout=open(os.path.join(WORK, 'server.log'), 'a'), stderr=subprocess.STDOUT, cwd=WORK, env=env)
    for _ in range(240):
        if req('/auth/login', method='POST', body={'username': 'sysadmin', 'password': 'Admin12345'})[0] == 200: return
        time.sleep(0.5)
    raise SystemExit('backend did not start')


def answers(sec):
    """Shows (and forgets) the refused answers of a section, so every FAIL comes with the server's own reason."""
    from collections import Counter
    with ERR_LOCK:
        c = Counter(ERRS); ERRS.clear()
    for (path, st, code, msg), n in sorted(c.items(), key=lambda x: -x[1]):
        print(f'    [{sec}] refused x{n}: {path} {st} {code} {msg}', flush=True)


def kill9():
    proc.send_signal(signal.SIGKILL); proc.wait(30)


def login(u, p): return req('/auth/login', method='POST', body={'username': u, 'password': p})[1]['token']


def m(v): return Decimal(str(v)).quantize(Decimal('0.01'), ROUND_HALF_UP)


def minor(v): return int((Decimal(str(v)) * 100).quantize(Decimal('1'), ROUND_HALF_UP))


def rows(sql, *a):
    c = sqlite3.connect(f'file:{DB}?mode=ro', uri=True, timeout=30)
    try: return c.execute(sql, a).fetchall()
    finally: c.close()


def one(sql, *a): return rows(sql, *a)[0][0]


def cash_rounding(total_minor, step):
    if step <= 0: return 0
    q, r = divmod(total_minor, step)
    return (q + 1 if 2 * r >= step else q) * step - total_minor


def invariants(sec, store_id=None):
    """C + D + stock: every completed sale and every return created by this check, recomputed from the rows."""
    where = f' and s.sale_id > {int(BASE_SALE)}' + ('' if store_id is None else f' and s.store_id={int(store_id)}')
    bad = []
    stores = {sid: (Decimal(str(tax)), Decimal(str(mx)), step) for sid, tax, mx, step in rows('select store_id, tax_rate, max_discount_percent, cash_rounding_minor from stores')}
    sales = rows('select s.sale_id, s.store_id, s.subtotal, s.discount, s.tax_rate, s.tax, s.total, s.rounding_minor, s.cash_currency '
                 f"from sales s where s.status='COMPLETED'{where}")
    lines = {}
    for sid, qty, up, lt, upm in rows('select sale_id, quantity, unit_price, line_total, unit_price_minor from sale_items'):
        lines.setdefault(sid, []).append((qty, up, lt, upm))
    pays = {}
    for sid, meth, amt, tend, chg in rows('select sale_id, payment_method, amount, tendered_minor, change_minor from payments'):
        pays.setdefault(sid, []).append((meth, amt, tend, chg))
    rec = dict(rows('select sale_id, count(*) from receipts group by sale_id'))
    fx = {sid: (conv, pay_, chg) for sid, conv, pay_, chg in rows('select sale_id, converted_ils_minor, payable_ils_minor, change_ils_minor from payment_fx')}
    refunds = dict(rows('select sale_id, sum(refund_minor) from returns group by sale_id'))
    for sid, st, sub, disc, taxr, tax, tot, rnd, ccy in sales:
        L = lines.get(sid, [])
        if m(sum(Decimal(str(lt)) for _, _, lt, _ in L)) != m(sub): bad.append((sid, 'subtotal'))
        for qty, up, lt, upm in L:
            if m(Decimal(str(up)) * qty) != m(lt): bad.append((sid, 'line'))
        _, mx, step = stores[st]
        if m(disc) > m(Decimal(str(sub)) * mx / 100): bad.append((sid, 'discount>max'))
        if m((Decimal(str(sub)) - Decimal(str(disc))) * Decimal(str(taxr)) / 100) != m(tax): bad.append((sid, 'tax'))
        if m(Decimal(str(sub)) - Decimal(str(disc)) + Decimal(str(tax))) != m(tot): bad.append((sid, 'total'))
        P = pays.get(sid, [])
        if len(P) != 1: bad.append((sid, f'{len(P)} payments')); continue
        meth, amt, tend, chg = P[0]
        exp_rnd = cash_rounding(minor(tot), step) if (meth == 'CASH' and ccy == 'ILS') else (rnd or 0)
        if meth != 'CASH' and (rnd or 0) != 0: bad.append((sid, 'rounding on non-cash'))
        if meth == 'CASH' and ccy == 'ILS' and (rnd or 0) != exp_rnd: bad.append((sid, f'rounding {rnd} != {exp_rnd}'))
        if minor(amt) != minor(tot) + (rnd or 0): bad.append((sid, 'payment != total + rounding'))
        if meth == 'CASH' and ccy == 'ILS' and tend is not None and tend - minor(amt) != (chg or 0): bad.append((sid, 'change'))
        if sid in fx:
            conv, pay_, c2 = fx[sid]
            if conv - pay_ != c2 or pay_ != minor(amt): bad.append((sid, 'fx change/payable'))
        if rec.get(sid) != 1: bad.append((sid, 'receipt'))
        if (refunds.get(sid) or 0) > minor(amt): bad.append((sid, 'refunds > paid'))
    # fully returned sales: refunds = what was paid
    full = rows("select s.sale_id from sales s where s.status='COMPLETED' and not exists (select 1 from sale_items i where i.sale_id=s.sale_id "
                f"and i.returned_quantity < i.quantity) and exists (select 1 from returns r where r.sale_id=s.sale_id){where}")
    for (sid,) in full:
        if (refunds.get(sid) or 0) != minor(pays[sid][0][1]): bad.append((sid, f'full return refunds {refunds.get(sid)} != paid {minor(pays[sid][0][1])}'))
    # returned quantity per line = sum of its returns
    for iid, rq, s_ in rows(f'select i.sale_item_id, i.returned_quantity, coalesce((select sum(quantity) from returns r where r.sale_item_id=i.sale_item_id),0) from sale_items i where i.sale_id > {int(BASE_SALE)}'):
        if rq != s_: bad.append((iid, 'returned_quantity'))
    neg = one('select count(*) from products where quantity < 0')
    chk(sec, f'invariants on {len(sales)} completed sales and {one("select count(*) from returns")} returns (totals, tax, rounding, payment, change, fx, receipt, refunds)', bad[:5], [])
    chk(sec, 'no product with negative stock', neg, 0)
    return len(sales)


def stock_check(sec, initial):
    """stock now = initial - sold (pieces, packages x units) + returned, per product."""
    sold = dict(rows("select i.product_id, sum(i.quantity * coalesce(i.units_per_package,1)) from sale_items i join sales s on s.sale_id=i.sale_id "
                     f"where s.status='COMPLETED' and s.sale_id > {int(BASE_SALE)} group by i.product_id"))
    back = dict(rows('select r.product_id, sum(r.quantity * coalesce(i.units_per_package,1)) from returns r join sale_items i on i.sale_item_id=r.sale_item_id '
                     f'where r.return_id > {int(BASE_RET)} group by r.product_id'))
    now = dict(rows('select product_id, quantity from products'))
    bad = [(p, initial[p], sold.get(p, 0), back.get(p, 0), now[p]) for p in initial if initial[p] - sold.get(p, 0) + back.get(p, 0) != now[p]]
    chk(sec, f'stock of {len(initial)} products = initial - sold + returned', bad[:5], [])


start()
try:
    SA, NA = login('shini.admin', 'Admin-Pass-1'), login('neshan.admin', 'Admin-Pass-1')
    C1, C2, NC = login('shini.cashier', 'Cashier-Pass-1'), login('shini.cashier2', 'Cashier-Pass-1'), login('neshan.cashier', 'Cashier-Pass-1')
    SHINI = one("select store_id from users where username='shini.admin'")
    print('--- setup: demo data is left out of every check (only rows created here); Shini requires cash shifts, cash rounding 0.10, tax 16 %, max discount 10 %; USD cash accepted at a manual rate')
    chk('0', 'store settings', req('/store/settings', SA, 'PUT', {'requireCashShift': True, 'cashRoundingMinor': 10, 'taxRate': 16, 'maxDiscountPercent': 10})[0], 200)
    req('/fx/policies/USD', SA, 'PUT', {'acceptCash': True, 'mode': 'MANUAL_DAILY'})
    rate1 = req('/fx/rates/manual', SA, 'POST', {'currency': 'USD', 'rate': '3.70', 'reason': 'Deep check fixture', 'confirmDeviation': True})[1]
    chk('0', 'manual USD rate 3.70', rate1.get('basis') if rate1 else None, 'MANUAL')
    shifts = {}
    for tok, name in ((C1, 'Deep Till 1'), (C2, 'Deep Till 2')):
        d = req('/drawers', SA, 'POST', {'name': name})[1]
        s, b = req('/shifts', tok, 'POST', {'drawerId': d['drawerId'], 'openingCash': 5000})
        chk('0', f'{name}: shift opened with 5000.00 (enough for change)', s in (200, 201), True)
        shifts[tok] = b['shiftId']
        req(f'/shifts/{b["shiftId"]}/currencies', tok, 'POST', {'currency': 'USD', 'openingAmount': '0'})
    prods = []
    for i in range(12):
        s, b = req('/products', SA, 'POST', {'name': f'Deep item {i:02d}', 'barcode': f'{72950000000 + i * 7:013d}', 'category': 'groceries',
                                            'sellingPrice': [1.99, 2.5, 3.33, 4.95, 7.49, 9.99, 12.35, 15.0, 19.95, 24.99, 0.85, 33.3][i],
                                            'costPrice': 0.5, 'quantity': 5000, 'minStock': 1, 'supplierName': 'Deep Supplier'})
        prods.append(b['productId'])
    race = req('/products', SA, 'POST', {'name': 'Deep race item', 'barcode': '7295099999991', 'category': 'groceries', 'sellingPrice': 5,
                                         'costPrice': 2, 'quantity': 10, 'minStock': 1, 'supplierName': 'Deep Supplier'})[1]['productId']
    nprod = req('/products', NA, 'POST', {'name': 'Neshan deep item', 'barcode': '7295088888882', 'category': 'groceries', 'sellingPrice': 4,
                                          'quantity': 100, 'minStock': 1, 'supplierName': 'Neshan Supplier'})[1]['productId']
    initial = dict(rows('select product_id, quantity from products'))
    BASE_SALE = one('select coalesce(max(sale_id), 0) from sales')     # demo sales before this check are not ours
    BASE_RET = one('select coalesce(max(return_id), 0) from returns')
    PRICE = {pid: Decimal(str(pr)) for pid, pr in rows('select product_id, selling_price from products')}

    # ── A: concurrent mixed checkouts with duplicates ─────────────────────────────────────────────────────
    print('--- A. 2 cashiers x 6 threads, 360 checkouts, every 3rd sent 3 times at once with the same id')
    results, lock = {}, threading.Lock()
    codes = []
    dup_codes = {}   # request id sent 3 times at once -> (answers, discount type)

    def body_for(i):
        r = random.Random(1000 + i)
        items = [{'productId': r.choice(prods), 'quantity': r.randint(1, 3)} for _ in range(r.randint(1, 4))]
        kind = r.choice(['CASH', 'CASH', 'CARD', 'WALLET', 'BANK_TRANSFER', 'CHEQUE', 'USD'])
        b = {'items': items, 'clientRequestId': f'deep-A-{i}'}
        if r.random() < 0.5:
            b['discountType'], b['discountValue'] = r.choice([('PERCENT', r.choice([2, 5, 7.5])), ('AMOUNT', r.choice([0.5, 1, 1.25]))])
            sub = sum(PRICE[x['productId']] * x['quantity'] for x in items)
            if b['discountType'] == 'AMOUNT' and Decimal(str(b['discountValue'])) > sub / 10:   # above 10 %: refused by design
                b['discountValue'] = float((sub / 10).quantize(Decimal('0.01'), rounding='ROUND_DOWN'))
        if kind == 'CASH':
            b['paymentMethod'] = 'CASH'; b['cashReceived'] = 500
        elif kind == 'USD':
            # the smallest usual amount that covers the invoice (a 200 USD note for a small invoice drains the ILS drawer,
            # and the server then correctly refuses with CHANGE_UNAVAILABLE)
            need = sum(PRICE[x['productId']] * x['quantity'] for x in items) * Decimal('1.16') / Decimal('3.70')
            usd = next(a for a in (10, 20, 50, 100, 150, 200) if a >= need)
            b.update(paymentMethod='CASH', cashCurrency='USD', cashReceivedForeign=str(usd), appliedRateId=rate1['appliedRateId'])
        elif kind == 'CHEQUE':
            b.update(paymentMethod='CHEQUE', cheque={'number': f'DP-{i:05d}', 'bank': 'Test Bank', 'dueDate': '2027-06-30'})
        else:
            b['paymentMethod'] = kind
        return b

    def send(i, tok):
        b = body_for(i)
        n = 3 if i % 3 == 0 else 1
        with ThreadPoolExecutor(n) as ex:
            outs = list(ex.map(lambda _: req('/sales', tok, 'POST', b), range(n)))
        with lock:
            for s, x in outs:
                codes.append(s)
                if s in (200, 201): results.setdefault(i, set()).add(x['saleId'])
            if n == 3: dup_codes[i] = (sorted(s for s, _ in outs), b.get('discountType'))
    with ThreadPoolExecutor(12) as ex:
        list(ex.map(lambda i: send(i, C1 if i % 2 else C2), range(360)))
    chk('A', 'no 5xx and no connection error', sorted({c for c in codes if c >= 500 or c == 0}), [])
    chk('A', 'every checkout id completed (201, its duplicates 200 = the same sale)', len(results), 360)
    plain = {i: c for i, (c, dt) in dup_codes.items() if dt != 'PERCENT'}
    pct = {i: c for i, (c, dt) in dup_codes.items() if dt == 'PERCENT'}
    chk('A', f'{len(plain)} ids sent 3 times at once (no percent discount): one 201 + two 200', sorted({tuple(c) for c in plain.values()}), [(200, 200, 201)])
    # a retry of a checkout with a PERCENT discount must also get its sale back (200); see the results report
    chk('A', f'{len(pct)} ids sent 3 times at once WITH a percent discount: one 201 + two 200', sorted({tuple(c) for c in pct.values()}), [(200, 200, 201)])
    chk('A', 'one sale id per request id in every answer', [i for i, s in results.items() if len(s) != 1], [])
    chk('A', 'DB: exactly one sale per request id', one("select count(*) from sales where client_request_id like 'deep-A-%'"), 360)
    chk('A', 'DB: no request id twice', one("select count(*) from (select client_request_id from sales where client_request_id like 'deep-A-%' group by 1 having count(*)>1)"), 0)

    # ── B: stock race ─────────────────────────────────────────────────────────────────────────────────────
    answers('A')
    print('--- B. stock race: 40 concurrent 1-unit checkouts, 10 in stock')
    with ThreadPoolExecutor(20) as ex:
        rc = list(ex.map(lambda i: req('/sales', C1 if i % 2 else C2, 'POST', {'items': [{'productId': race, 'quantity': 1}], 'paymentMethod': 'CARD',
                                                                              'clientRequestId': f'deep-B-{i}'})[0], range(40)))
    chk('B', 'exactly 10 sold (201), 30 refused (409)', (rc.count(201), rc.count(409)), (10, 30))
    chk('B', 'DB: race item stock 0', one('select quantity from products where product_id=?', race), 0)
    before = one('select count(*) from sales')
    s, b = req('/sales', C1, 'POST', {'items': [{'productId': prods[0], 'quantity': 6000}], 'paymentMethod': 'CARD'})
    chk('B', 'a quantity above the stock (6000 > 5000) is refused: 409 INSUFFICIENT_STOCK', (s, (b or {}).get('code')), (409, 'INSUFFICIENT_STOCK'))
    s, b = req('/sales', C1, 'POST', {'items': [{'productId': prods[0], 'quantity': 999999}], 'paymentMethod': 'CARD'})
    chk('B', 'a quantity above the 10000 line limit is refused: 400', s, 400)
    chk('B', 'DB: nothing written by the refused checkout', one('select count(*) from sales'), before)

    # ── C: invariants ─────────────────────────────────────────────────────────────────────────────────────
    answers('B')
    print('--- C. totals / tax / rounding / payments / receipts on every row')
    invariants('C'); stock_check('C', initial)
    chk('C', 'cash rounding actually exercised (some ILS cash sale rounded)', one("select count(*) from sales where rounding_minor <> 0") > 0, True)
    chk('C', 'every payment kind present', sorted(r[0] for r in rows("select distinct p.payment_method from payments p")),
        ['BANK_TRANSFER', 'CARD', 'CASH', 'CHEQUE', 'WALLET'])

    # ── D: returns ────────────────────────────────────────────────────────────────────────────────────────
    answers('C')
    print('--- D. partial / complete / over-return / duplicate return key')
    multi = rows("select s.sale_id, i.sale_item_id, i.quantity, p.payment_method from sales s join sale_items i on i.sale_id=s.sale_id "
                 "join payments p on p.sale_id=s.sale_id where s.client_request_id like 'deep-A-%' and i.quantity >= 2 and p.payment_method in ('CASH','CARD') "
                 "and s.cash_currency='ILS' order by s.sale_id limit 40")
    tok_of = lambda sid: C1 if one('select cashier_id from sales where sale_id=?', sid) == one("select user_id from users where username='shini.cashier'") else C2
    for sid, iid, q, meth in multi[:6]:
        t = tok_of(sid)
        chk('D', f'sale {sid} ({meth}): partial return of 1', req('/returns', t, 'POST', {'saleId': sid, 'saleItemId': iid, 'quantity': 1, 'reason': 'Damaged', 'requestKey': str(uuid.uuid4())})[0], 201)
        chk('D', f'sale {sid}: over-return refused', req('/returns', t, 'POST', {'saleId': sid, 'saleItemId': iid, 'quantity': q, 'reason': 'Damaged', 'requestKey': str(uuid.uuid4())})[0], 400)
        chk('D', f'sale {sid}: the rest returned', req('/returns', t, 'POST', {'saleId': sid, 'saleItemId': iid, 'quantity': q - 1, 'reason': 'Damaged', 'requestKey': str(uuid.uuid4())})[0], 201)
    # complete returns of whole invoices (all lines)
    for sid, _, _, _ in multi[6:10]:
        t = tok_of(sid)
        for iid, q, rq in rows('select sale_item_id, quantity, returned_quantity from sale_items where sale_id=?', sid):
            if q - rq > 0: req('/returns', t, 'POST', {'saleId': sid, 'saleItemId': iid, 'quantity': q - rq, 'reason': 'Customer changed mind', 'requestKey': str(uuid.uuid4())})
    # the same request key 4 times at once
    used = {x[0] for x in multi[:10]}
    sid, iid, q, _ = [x for x in multi[10:] if x[3] == 'CARD' and x[0] not in used][0]   # a CARD sale not returned above
    key = str(uuid.uuid4()); t = tok_of(sid)
    with ThreadPoolExecutor(4) as ex:
        dr = list(ex.map(lambda _: req('/returns', t, 'POST', {'saleId': sid, 'saleItemId': iid, 'quantity': 1, 'reason': 'Duplicate key test', 'requestKey': key}), range(4)))
    chk('D', 'same return key 4 times at once: all answered without 5xx', sorted({s for s, _ in dr}) in ([200], [201], [200, 201]), True)
    chk('D', 'DB: exactly one return for that key', one('select count(*) from returns where request_key=?', key), 1)
    invariants('D'); stock_check('D', initial)

    # ── E: historical exchange rate ───────────────────────────────────────────────────────────────────────
    answers('D')
    print('--- E. USD sale keeps its own rate after the rate changes')
    s1 = req('/sales', C1, 'POST', {'items': [{'productId': prods[7], 'quantity': 2}], 'paymentMethod': 'CASH', 'cashCurrency': 'USD',
                                    'cashReceivedForeign': '20', 'appliedRateId': rate1['appliedRateId'], 'clientRequestId': 'deep-E-1'})[1]
    rate2 = req('/fx/rates/manual', SA, 'POST', {'currency': 'USD', 'rate': '3.55', 'reason': 'Deep check fixture 2', 'confirmDeviation': True})[1]
    s2 = req('/sales', C1, 'POST', {'items': [{'productId': prods[7], 'quantity': 2}], 'paymentMethod': 'CASH', 'cashCurrency': 'USD',
                                    'cashReceivedForeign': '20', 'appliedRateId': rate2['appliedRateId'], 'clientRequestId': 'deep-E-2'})[1]
    ppm = lambda sid: one('select ils_per_unit_ppm from payment_fx where sale_id=?', sid)
    chk('E', 'first sale recorded at 3.70, second at 3.55', (ppm(s1['saleId']), ppm(s2['saleId'])), (3700000, 3550000))
    chk('E', 'the first sale still shows 3.70 after the change', ppm(s1['saleId']), 3700000)
    chk('E', 'converted = tendered x rate (20 USD)', (one('select converted_ils_minor from payment_fx where sale_id=?', s1['saleId']),
                                                     one('select converted_ils_minor from payment_fx where sale_id=?', s2['saleId'])), (7400, 7100))

    # ── F: suspended invoices ─────────────────────────────────────────────────────────────────────────────
    answers('E')
    print('--- F. suspend 6, complete 3, cancel 3')
    q0 = one('select quantity from products where product_id=?', prods[3])
    susp = [req('/sales/suspended', C2, 'POST', {'items': [{'productId': prods[3], 'quantity': 2}]})[1]['saleId'] for _ in range(6)]
    chk('F', 'suspending does not reserve stock', one('select quantity from products where product_id=?', prods[3]), q0)
    for sid in susp[:3]:
        req('/sales', C1, 'POST', {'saleId': sid, 'items': [{'productId': prods[3], 'quantity': 2}], 'paymentMethod': 'CARD'})
    for sid in susp[3:]:
        req(f'/sales/suspended/{sid}', C1, 'DELETE')
    chk('F', 'statuses: 3 completed, 3 canceled', sorted(r[0] for r in rows(f'select status from sales where sale_id in ({",".join(map(str, susp))})')),
        ['CANCELED'] * 3 + ['COMPLETED'] * 3)
    chk('F', 'stock reduced only for the 3 completed (6 units)', q0 - one('select quantity from products where product_id=?', prods[3]), 6)

    # ── H: isolation ──────────────────────────────────────────────────────────────────────────────────────
    answers('F')
    print('--- H. store isolation')
    shini_sale = one("select sale_id from sales where client_request_id='deep-A-1'")
    shini_item = one('select sale_item_id from sale_items where sale_id=?', shini_sale)
    chk('H', 'Neshan admin cannot read a Shini sale', req(f'/sales/{shini_sale}', NA)[0] in (403, 404), True)
    chk('H', 'Neshan cashier cannot return a Shini sale', req('/returns', NC, 'POST', {'saleId': shini_sale, 'saleItemId': shini_item, 'quantity': 1, 'reason': 'Attack'})[0] in (403, 404), True)
    chk('H', 'Neshan cannot sell a Shini product', req('/sales', NC, 'POST', {'items': [{'productId': prods[0], 'quantity': 1}], 'paymentMethod': 'CARD'})[0] in (400, 403, 404, 409), True)
    chk('H', 'Neshan product list has no Shini product', any(p.get('name', '').startswith('Deep item') for p in (req('/products', NA)[1] or [])), False)
    chk('H', 'Shini cannot sell a Neshan product', req('/sales', C1, 'POST', {'items': [{'productId': nprod, 'quantity': 1}], 'paymentMethod': 'CARD'})[0] in (400, 403, 404, 409), True)
    chk('H', 'DB: no sale line mixes stores', one('select count(*) from sale_items i join sales s on s.sale_id=i.sale_id join products p on p.product_id=i.product_id where p.store_id<>s.store_id'), 0)

    # ── G: drawers ────────────────────────────────────────────────────────────────────────────────────────
    answers('H')
    print('--- G. cash drawers: expected cash computed here = database = closing record')
    for tok, name in ((C1, 'cashier 1'), (C2, 'cashier 2')):
        sh = shifts[tok]
        opening = one('select opening_cash_minor from cash_shifts where shift_id=?', sh)
        cash_sales = one("select coalesce(sum(cast(round(p.amount*100) as integer)),0) from payments p join sales s on s.sale_id=p.sale_id "
                         "where s.shift_id=? and p.payment_method='CASH' and s.cash_currency='ILS'", sh)
        refunds = one("select coalesce(sum(refund_minor),0) from returns where shift_id=? and refund_method='CASH'", sh)
        moves = one("select coalesce(sum(case when type='CASH_IN' then amount_minor when type in ('CASH_OUT','CHEQUE_REFUND_OUT') then -amount_minor else 0 end),0) "
                    "from cash_movements where shift_id=? and currency='ILS'", sh)
        fxchg = one('select coalesce(sum(change_ils_minor),0) from payment_fx where shift_id=?', sh)
        mine = opening + cash_sales - refunds + moves - fxchg
        view = one("select expected_minor from v_shift_cash_expected where shift_id=? and currency='ILS'", sh)
        chk('G', f'{name}: expected ILS cash here = database view ({mine / 100:.2f})', view, mine)
        usd_exp = one("select expected_minor from v_shift_cash_expected where shift_id=? and currency='USD'", sh)
        b = {'countedCash': mine / 100, 'note': 'Deep check close'}
        if usd_exp is not None: b['foreignCounts'] = {'USD': {'counted': usd_exp / 100}}
        s, x = req(f'/shifts/{sh}/close', tok, 'POST', b)
        chk('G', f'{name}: shift closed with the expected count', s, 200)
        chk('G', f'{name}: closing record expected = counted, difference 0',
            rows('select expected_cash_minor, counted_cash_minor, difference_minor from cash_shifts where shift_id=?', sh)[0], (mine, mine, 0))

    # ── I: kill -9 during concurrent checkouts ────────────────────────────────────────────────────────────
    answers('G')
    print('--- I. kill -9 in the middle of 80 concurrent checkouts, restart, retry every id')
    req('/store/settings', SA, 'PUT', {'requireCashShift': False})
    ib = lambda i: {'items': [{'productId': prods[i % 12], 'quantity': 1 + i % 2}], 'paymentMethod': ['CARD', 'CASH', 'WALLET'][i % 3],
                    'clientRequestId': f'deep-I-{i}', **({'cashReceived': 100} if i % 3 == 1 else {})}
    t = threading.Thread(target=lambda: (time.sleep(0.25), kill9())); t.start()
    with ThreadPoolExecutor(16) as ex:
        first = list(ex.map(lambda i: req('/sales', C1, 'POST', ib(i), timeout=20)[0], range(80)))
    t.join()
    print(f'    before the kill: {first.count(201)} answered 201, {first.count(0)} lost connections', flush=True)
    start()
    C1 = login('shini.cashier', 'Cashier-Pass-1')
    with ThreadPoolExecutor(8) as ex:
        retry = list(ex.map(lambda i: req('/sales', C1, 'POST', ib(i))[0], range(80)))
    chk('I', 'every retried id answered: 201 (new) or 200 (completed before the kill = the same sale)', retry.count(201) + retry.count(200), 80)
    chk('I', 'DB: exactly 80 sales for the 80 ids (none lost, none doubled)', one("select count(*) from sales where client_request_id like 'deep-I-%'"), 80)
    chk('I', 'PRAGMA integrity_check after kill -9', one('pragma integrity_check'), 'ok')
    invariants('I'); stock_check('I', initial)

    # ── J: backup and restore ─────────────────────────────────────────────────────────────────────────────
    answers('I')
    print('--- J. backup while selling, restore with the restore tool into a new folder')
    SYS = login('sysadmin', 'Admin12345')
    stop = threading.Event()

    def seller():
        i = 0
        while not stop.is_set():
            req('/sales', C1, 'POST', {'items': [{'productId': prods[i % 12], 'quantity': 1}], 'paymentMethod': 'CARD', 'clientRequestId': f'deep-J-{i}'}); i += 1
    th = threading.Thread(target=seller); th.start(); time.sleep(1)
    s, bk = req('/admin/backups', SYS, 'POST', {})
    time.sleep(1); stop.set(); th.join()
    chk('J', 'backup created through the API while selling', s in (200, 201), True)
    files = sorted(f for f in os.listdir(os.path.join(WORK, 'backups')) if f.endswith('.db'))
    chk('J', 'a backup file exists', len(files) >= 1, True)
    bpath = os.path.join(WORK, 'backups', files[-1])
    bdb = sqlite3.connect(f'file:{bpath}?mode=ro', uri=True)
    chk('J', 'backup copy: integrity_check ok', bdb.execute('pragma integrity_check').fetchone()[0], 'ok')
    totals = lambda c: c.execute("select count(*), coalesce(sum(cast(round(p.amount*100) as integer)),0) from sales s join payments p on p.sale_id=s.sale_id where s.status='COMPLETED'").fetchone()
    btot = totals(bdb); bdb.close()
    live = totals(sqlite3.connect(f'file:{DB}?mode=ro', uri=True))
    chk('J', 'backup is a consistent snapshot (not more than live, sales = payments)', btot[0] <= live[0], True)
    # restore into a NEW folder: copy the live db there, restore the backup over it with the tool
    RW = tempfile.mkdtemp(prefix='clixsell-deepfin-restore.')
    target = os.path.join(RW, 'clixsell.db'); shutil.copy(DB, target)
    rr = subprocess.run(['java', '-jar', JAR, 'restore', '--database', target, '--backup', bpath, '--yes'], capture_output=True, text=True, cwd=RW, timeout=300)
    chk('J', f'restore tool exit 0 ({(rr.stdout + rr.stderr).strip().splitlines()[-1][:120] if (rr.stdout + rr.stderr).strip() else ""})', rr.returncode, 0)
    rdb = sqlite3.connect(f'file:{target}?mode=ro', uri=True)
    chk('J', 'restored database: integrity_check ok', rdb.execute('pragma integrity_check').fetchone()[0], 'ok')
    chk('J', 'restored database = the backup (sales count and money)', totals(rdb), btot)
    rdb.close()
    chk('J', 'the previous database was kept by the tool (clixsell-before-restore-*.db)', any(f.startswith('clixsell-before-restore-') for f in os.listdir(RW)), True)
    shutil.rmtree(RW, ignore_errors=True)

    answers('J')
    # ── K: discount edge cases found by this check (product findings, see the results report) ─────────────
    print('--- K. percent discount: the store maximum itself, and a retry of a percent-discount checkout')
    kp = req('/products', SA, 'POST', {'name': 'Deep edge 12.34', 'barcode': '7295077777773', 'category': 'groceries', 'sellingPrice': 12.34,
                                       'costPrice': 1, 'quantity': 100, 'minStock': 1, 'supplierName': 'Deep Supplier'})[1]['productId']
    s10, b10 = req('/sales', C1, 'POST', {'items': [{'productId': kp, 'quantity': 1}], 'paymentMethod': 'CARD', 'discountType': 'PERCENT', 'discountValue': 10})
    chk('K', 'PERCENT 10 (= the store maximum) on a 12.34 subtotal is accepted (1.234 -> 1.23)', (s10, ((b10 or {}).get('fieldErrors') or {}).get('discountValue')), (201, None))
    sa, _ = req('/sales', C1, 'POST', {'items': [{'productId': kp, 'quantity': 1}], 'paymentMethod': 'CARD', 'discountType': 'AMOUNT', 'discountValue': 1.23})
    chk('K', 'the same 1.23 as an AMOUNT discount is accepted', sa, 201)
    kb = {'items': [{'productId': kp, 'quantity': 1}], 'paymentMethod': 'CARD', 'discountType': 'PERCENT', 'discountValue': 2, 'clientRequestId': 'deep-K-retry-1'}
    k1, k2 = req('/sales', C1, 'POST', kb), req('/sales', C1, 'POST', kb)
    chk('K', 'retry of a 2 % checkout on 12.34 (0.2468 -> 0.25) returns the same sale (200)',
        (k1[0], k2[0], (k2[1] or {}).get('code'), (k1[1] or {}).get('saleId') == (k2[1] or {}).get('saleId')), (201, 200, None, True))
    chk('K', 'DB: still one sale for that request id', one("select count(*) from sales where client_request_id='deep-K-retry-1'"), 1)
    answers('K')

    # ── L: discount boundaries, prices, tax rates, cash rounding, FX, returns, drawer and outbox with retries ─────────
    print('--- L. discount boundaries and retries: 0 %, just above the maximum, small and large prices, another tax rate, '
          'cash rounding, USD cash, returns, drawer, outbox, kill -9 with percent discounts')
    sale_row = lambda sid: rows('select subtotal, discount, tax_rate, tax, total, rounding_minor from sales where sale_id=?', sid)[0]
    outbox_n = lambda: one('select count(*) from sync_outbox')
    before = (one('select count(*) from sales'), outbox_n())
    for v, typ in ((10.001, 'PERCENT'), (10.0000001, 'PERCENT'), (10.01, 'PERCENT'), (1.24, 'AMOUNT'), (1.2341, 'AMOUNT'), (-1, 'PERCENT')):
        s, b = req('/sales', C1, 'POST', {'items': [{'productId': kp, 'quantity': 1}], 'paymentMethod': 'CARD', 'discountType': typ, 'discountValue': v,
                                          'clientRequestId': f'deep-L-above-{typ}-{v}'.replace('.', '_')})
        chk('L', f'{typ} {v} on 12.34 (above the 1.234 maximum, or negative) refused 400', s, 400)
    chk('L', 'DB: the refused checkouts wrote no sale and no outbox event', (one('select count(*) from sales'), outbox_n()), before)
    s, b = req('/sales', C1, 'POST', {'items': [{'productId': kp, 'quantity': 1}], 'paymentMethod': 'CARD', 'discountType': 'PERCENT', 'discountValue': 9.999})
    chk('L', 'PERCENT 9.999 (just below the maximum) accepted, discount 1.23', (s, (b or {}).get('discount')), (201, 1.23))
    s, b = req('/sales', C1, 'POST', {'items': [{'productId': kp, 'quantity': 1}], 'paymentMethod': 'CARD', 'discountType': 'PERCENT', 'discountValue': 0})
    chk('L', 'PERCENT 0: discount 0, total 12.34 + 16 % (14.31)', (s, sale_row(b['saleId'])[1], sale_row(b['saleId'])[4]) if s == 201 else s, (201, 0.0, 14.31))
    # small and large prices
    small = req('/products', SA, 'POST', {'name': 'Deep small 0.10', 'barcode': '7295066666664', 'category': 'groceries', 'sellingPrice': 0.10,
                                          'costPrice': 0.05, 'quantity': 100, 'minStock': 1, 'supplierName': 'Deep Supplier'})[1]['productId']
    big = req('/products', SA, 'POST', {'name': 'Deep large 99999.99', 'barcode': '7295055555555', 'category': 'groceries', 'sellingPrice': 99999.99,
                                        'costPrice': 50000, 'quantity': 1000, 'minStock': 1, 'supplierName': 'Deep Supplier'})[1]['productId']
    initial[small], initial[big] = 100, 1000
    s, b = req('/sales', C1, 'POST', {'items': [{'productId': small, 'quantity': 1}], 'paymentMethod': 'CARD', 'discountType': 'PERCENT', 'discountValue': 10})
    chk('L', 'small price 0.10, PERCENT 10: discount 0.01, tax 0.01, total 0.10', sale_row(b['saleId'])[:5] if s == 201 else s, (0.1, 0.01, 16.0, 0.01, 0.1))
    s, _ = req('/sales', C1, 'POST', {'items': [{'productId': small, 'quantity': 1}], 'paymentMethod': 'CARD', 'discountType': 'AMOUNT', 'discountValue': 0.02})
    chk('L', 'small price 0.10, AMOUNT 0.02 (above 0.01) refused', s, 400)
    bigb = {'items': [{'productId': big, 'quantity': 100}], 'paymentMethod': 'CARD', 'discountType': 'PERCENT', 'discountValue': 10, 'clientRequestId': 'deep-L-big-1'}
    s, b = req('/sales', C1, 'POST', bigb)
    # 9,999,999.00 - 999,999.90 = 8,999,999.10; x 16 % = 1,439,999.856 -> 1,439,999.86; total 10,439,998.96
    chk('L', 'large invoice 100 x 99,999.99 with 10 %: DB subtotal / discount / tax / total exact',
        tuple(m(x) for x in (sale_row(b['saleId'])[0], sale_row(b['saleId'])[1], sale_row(b['saleId'])[3], sale_row(b['saleId'])[4])) if s == 201 else s,
        (m('9999999.00'), m('999999.90'), m('1439999.86'), m('10439998.96')))
    chk('L', 'large invoice: payment = total in agorot', minor(one('select amount from payments where sale_id=?', b['saleId'])) if s == 201 else s, 1043999896)
    chk('L', 'large invoice retry: 200, the same sale', req('/sales', C1, 'POST', bigb)[0], 200)
    # another tax rate and maximum (Neshan store: 17 % tax, 20 % maximum)
    chk('L', 'Neshan settings: tax 17 %, maximum discount 20 %', req('/store/settings', NA, 'PUT', {'taxRate': 17, 'maxDiscountPercent': 20})[0], 200)
    np2 = req('/products', NA, 'POST', {'name': 'Neshan edge 12.34', 'barcode': '7295044444446', 'category': 'groceries', 'sellingPrice': 12.34,
                                        'quantity': 100, 'minStock': 1, 'supplierName': 'Neshan Supplier'})[1]['productId']
    initial[np2] = 100
    nb = {'items': [{'productId': np2, 'quantity': 1}], 'paymentMethod': 'CARD', 'discountType': 'PERCENT', 'discountValue': 20, 'clientRequestId': 'deep-L-tax17-1'}
    s, b = req('/sales', NC, 'POST', nb)
    chk('L', 'tax 17 %, PERCENT 20 (= maximum) on 12.34: discount 2.47, tax 1.68, total 11.55', sale_row(b['saleId'])[1:5] if s == 201 else s, (2.47, 17.0, 1.68, 11.55))
    chk('L', 'tax 17 % retry: 200, the same sale', (lambda r: (r[0], r[1].get('saleId') == b['saleId']))(req('/sales', NC, 'POST', nb)), (200, True))
    chk('L', 'tax 17 %, PERCENT 20.001 refused', req('/sales', NC, 'POST', {**nb, 'discountValue': 20.001, 'clientRequestId': 'deep-L-tax17-2'})[0], 400)
    # cash rounding + drawer + percent retries sent 3 times at once, on a fresh shift with USD
    d = req('/drawers', SA, 'POST', {'name': 'Deep Till L'})[1]
    s, sh = req('/shifts', C1, 'POST', {'drawerId': d['drawerId'], 'openingCash': 1000})
    chk('L', 'new shift for cashier 1 (opening 1000.00)', s in (200, 201), True)
    req(f'/shifts/{sh["shiftId"]}/currencies', C1, 'POST', {'currency': 'USD', 'openingAmount': '0'})
    cb = {'items': [{'productId': kp, 'quantity': 1}], 'paymentMethod': 'CASH', 'cashReceived': 20, 'discountType': 'PERCENT', 'discountValue': 2,
          'clientRequestId': 'deep-L-cash-1'}
    ob = outbox_n()
    with ThreadPoolExecutor(3) as ex:
        cr = list(ex.map(lambda _: req('/sales', C1, 'POST', cb), range(3)))
    chk('L', 'cash 2 % checkout sent 3 times at once: one 201 + two 200, one sale id', (sorted(s for s, _ in cr), len({(x or {}).get('saleId') for _, x in cr})), ([200, 200, 201], 1))
    csid = one("select sale_id from sales where client_request_id='deep-L-cash-1'")
    # 12.34 - 0.25 = 12.09; tax 1.9344 -> 1.93; total 14.02; cash rounding to 0.10 -> 14.00 (-2); change 6.00
    chk('L', 'cash sale: discount 0.25, total 14.02, rounding -0.02', sale_row(csid)[1:], (0.25, 16.0, 1.93, 14.02, -2))
    # the amount handed over is not stored (SaleService.replayedChange, Milestone B): the payment is the amount due
    chk('L', 'cash sale: one payment of 14.00 (amount due after rounding; the 20.00 handed over is not stored by design)',
        rows('select cast(round(amount*100) as integer), tendered_minor, change_minor from payments where sale_id=?', csid), [(1400, None, None)])
    chk('L', 'every answer shows change 6.00', sorted({(x or {}).get('changeDue') for _, x in cr}), [6.0])
    chk('L', 'outbox: the 3 requests added exactly one SALE_COMPLETED event for the sale',
        one("select count(*) from sync_outbox where entity_type='SALE' and entity_id=? and event_type='SALE_COMPLETED'", csid), 1)
    ub = {'items': [{'productId': kp, 'quantity': 2}], 'paymentMethod': 'CASH', 'cashCurrency': 'USD', 'cashReceivedForeign': '10',
          'appliedRateId': rate2['appliedRateId'], 'discountType': 'PERCENT', 'discountValue': 5, 'clientRequestId': 'deep-L-usd-1'}
    with ThreadPoolExecutor(3) as ex:
        ur = list(ex.map(lambda _: req('/sales', C1, 'POST', ub), range(3)))
    chk('L', 'USD cash 5 % checkout (24.68 x 5 % = 1.234) sent 3 times at once: one 201 + two 200', sorted(s for s, _ in ur), [200, 200, 201])
    usid = one("select sale_id from sales where client_request_id='deep-L-usd-1'")
    chk('L', 'USD sale: one payment_fx row, rate 3.55, converted 35.50 ILS', rows('select ils_per_unit_ppm, converted_ils_minor from payment_fx where sale_id=?', usid), [(3550000, 3550)])
    opening = one('select opening_cash_minor from cash_shifts where shift_id=?', sh['shiftId'])
    fxchg = one('select coalesce(sum(change_ils_minor),0) from payment_fx where shift_id=?', sh['shiftId'])
    exp = opening + 1400 - fxchg
    chk('L', f'drawer: expected ILS = opening + one cash payment - USD change in ILS ({exp / 100:.2f}), retries counted once',
        one("select expected_minor from v_shift_cash_expected where shift_id=? and currency='ILS'", sh['shiftId']), exp)
    chk('L', 'drawer: expected USD = the 10 USD received once', one("select expected_minor from v_shift_cash_expected where shift_id=? and currency='USD'", sh['shiftId']), 1000)
    # returns of a percent-discounted sale: partial, then the rest, the same key twice
    rb = {'items': [{'productId': kp, 'quantity': 3}], 'paymentMethod': 'CARD', 'discountType': 'PERCENT', 'discountValue': 7.5, 'clientRequestId': 'deep-L-ret-1'}
    s, b = req('/sales', C1, 'POST', rb)
    rsid = b['saleId']; riid = one('select sale_item_id from sale_items where sale_id=?', rsid)
    chk('L', '3 x 12.34 with 7.5 %: discount 2.78 (2.7765)', sale_row(rsid)[1], 2.78)
    rk = str(uuid.uuid4())
    r1 = req('/returns', C1, 'POST', {'saleId': rsid, 'saleItemId': riid, 'quantity': 1, 'reason': 'Damaged', 'requestKey': rk})
    r1b = req('/returns', C1, 'POST', {'saleId': rsid, 'saleItemId': riid, 'quantity': 1, 'reason': 'Damaged', 'requestKey': rk})
    chk('L', 'partial return 1 of 3, the same key again: one return', (r1[0], r1b[0] in (200, 201), one('select count(*) from returns where request_key=?', rk)), (201, True, 1))
    chk('L', 'the rest (2) returned', req('/returns', C1, 'POST', {'saleId': rsid, 'saleItemId': riid, 'quantity': 2, 'reason': 'Damaged', 'requestKey': str(uuid.uuid4())})[0], 201)
    chk('L', 'fully returned: refunds = what was paid', one('select sum(refund_minor) from returns where sale_id=?', rsid), minor(one('select amount from payments where sale_id=?', rsid)))
    # kill -9 in the middle of 30 percent-discount checkouts (the BUG-1 situation), restart, retry every id
    pb = lambda i: {'items': [{'productId': [kp, prods[6], prods[0]][i % 3], 'quantity': 1 + i % 3}], 'paymentMethod': ['CARD', 'WALLET'][i % 2],
                    'discountType': 'PERCENT', 'discountValue': [2, 3.5, 7.5][i % 3], 'clientRequestId': f'deep-L-kill-{i}'}
    t = threading.Thread(target=lambda: (time.sleep(0.2), kill9())); t.start()
    with ThreadPoolExecutor(10) as ex:
        first = list(ex.map(lambda i: req('/sales', C1, 'POST', pb(i), timeout=20)[0], range(30)))
    t.join()
    print(f'    before the kill: {first.count(201)} answered 201, {first.count(0)} lost connections', flush=True)
    start()
    C1 = login('shini.cashier', 'Cashier-Pass-1')
    retry = [req('/sales', C1, 'POST', pb(i)) for i in range(30)]
    chk('L', 'after kill -9: every percent-discount id retried -> 201 or 200, never 409',
        sorted({s for s, _ in retry}) in ([200], [201], [200, 201]), True)
    chk('L', 'answered-before-the-kill ids get 200 on retry', [i for i in range(30) if first[i] == 201 and retry[i][0] != 200], [])
    chk('L', 'DB: exactly 30 sales for the 30 ids', one("select count(*) from sales where client_request_id like 'deep-L-kill-%'"), 30)
    chk('L', 'PRAGMA integrity_check after the second kill -9', one('pragma integrity_check'), 'ok')
    answers('L')

    # ── final ─────────────────────────────────────────────────────────────────────────────────────────────
    invariants('Z'); stock_check('Z', initial)
    lockerr = sum(1 for l in open(os.path.join(WORK, 'server.log'), errors='replace') if 'SQLITE_BUSY' in l or 'database is locked' in l)
    chk('Z', 'no SQLITE_BUSY / "database is locked" in the server log', lockerr, 0)
    chk('Z', 'outbox: one unbroken chain (prev_outbox_id = outbox_id - 1 for every event, V8)',
        one('select count(*) from sync_outbox where prev_outbox_id <> outbox_id - 1'), 0)
    chk('Z', 'outbox: every completed sale of this check has exactly one SALE_COMPLETED event',
        one("select count(*) from sales s where s.status='COMPLETED' and s.sale_id > ? and (select count(*) from sync_outbox o where o.entity_type='SALE' "
            "and o.entity_id=s.sale_id and o.event_type='SALE_COMPLETED') <> 1", BASE_SALE), 0)
    print(f'\nDEEP FINANCIAL CHECK PASS {R["pass"]} FAIL {R["fail"]}  (sales {one("select count(*) from sales where status=\'COMPLETED\'")}, '
          f'returns {one("select count(*) from returns")}, outbox {one("select count(*) from sync_outbox")})')
    for f in FAILS: print('  FAILED:', f)
finally:
    if proc and proc.poll() is None:
        proc.terminate(); proc.wait(60)
    if OUT:
        os.makedirs(OUT, exist_ok=True); shutil.copy(os.path.join(WORK, 'server.log'), os.path.join(OUT, 'deep_financial_server.log'))
    shutil.rmtree(WORK, ignore_errors=True)
sys.exit(1 if R['fail'] else 0)
