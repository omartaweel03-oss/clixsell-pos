"""Multi-currency financial integrity through the real HTTP API on a DISPOSABLE demo database (run via run.sh fx-integrity).
Every workflow is checked against the database rows (payments, payment_fx, shift_currency_cash, cash_movements, returns,
cheque_refunds, v_shift_cash_expected), not only the answers. Rates are TEST FIXTURES (3.20 / 3.50 / 5.00 ...), not market
rates. Workflows: approved example; USD / EUR / JOD; insufficient ILS change; no shift; currency not initialized; deposits
and withdrawals per currency; ILS refund of a foreign-cash sale; cheque refund paid in cash after the currency changes;
retry after a rate change; concurrent checkouts and cash outs; no negative balance; multi-currency close; reports without
double counting; store isolation."""
from safety import require_disposable_db  # stops unless this is the disposable test database
import json, sqlite3, sys, threading, urllib.error, urllib.request, uuid
from concurrent.futures import ThreadPoolExecutor

A = 'http://localhost:8080/api'; DB = require_disposable_db(sys.argv[1]); db = sqlite3.connect(DB); db.isolation_level = None
R = {'pass': 0, 'fail': 0}


def call(p, t=None, m='GET', b=None):
    r = urllib.request.Request(A + p, method=m, data=json.dumps(b).encode() if b is not None else None,
                               headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + t} if t else {})})
    try:
        x = urllib.request.urlopen(r, timeout=60); body = x.read(); return x.status, (json.loads(body) if body else None)
    except urllib.error.HTTPError as e:
        body = e.read()
        try: return e.code, (json.loads(body) if body else None)
        except ValueError: return e.code, None


def chk(name, a, b):
    ok = a == b; R['pass' if ok else 'fail'] += 1
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else f'  got {a!r} expected {b!r}'), flush=True)


one = lambda s, *a: db.execute(s, a).fetchone()[0]
rows = lambda s, *a: db.execute(s, a).fetchall()
T = {u: call('/auth/login', m='POST', b={'username': u, 'password': p})[1]['token'] for u, p in
     [('shini.admin', 'Admin-Pass-1'), ('neshan.admin', 'Admin-Pass-1'), ('shini.cashier', 'Cashier-Pass-1'), ('neshan.cashier', 'Cashier-Pass-1')]}
AD, CA = T['shini.admin'], T['shini.cashier']
shini = one("select store_id from users where username = 'shini.admin'")
key = lambda: 'fxi-' + uuid.uuid4().hex


def expected(shift, cur):
    r = rows('select expected_minor from v_shift_cash_expected where shift_id=? and currency=?', shift, cur)
    return r[0][0] if r else None


def counts():
    return (one('select count(*) from sales where status = "COMPLETED"'), one('select count(*) from payments'),
            one('select count(*) from payment_fx'), one('select count(*) from cash_movements'), one('select count(*) from returns'))


print('--- setup (test fixtures)')
chk('tax 0, no cash rounding', call('/store/settings', AD, 'PUT', {'taxRate': 0, 'cashRoundingMinor': 0})[0], 200)
kettle = call('/products', AD, 'POST', {'name': 'FXI Kettle', 'barcode': '7291110000710', 'category': 'groceries', 'sellingPrice': 200,
                                        'quantity': 200, 'minStock': 1, 'supplierName': 'FXI Supplier'})[1]['productId']
for c, r in (('USD', '3.20'), ('EUR', '3.50'), ('JOD', '5.00')):
    call(f'/fx/policies/{c}', AD, 'PUT', {'acceptCash': True, 'mode': 'MANUAL_DAILY'})
RATE = {c: call('/fx/rates/manual', AD, 'POST', {'currency': c, 'rate': r, 'reason': 'Integrity test fixture', 'confirmDeviation': True})[1]
        for c, r in (('USD', '3.20'), ('EUR', '3.50'), ('JOD', '5.00'))}
chk('three manual rates by the Store Admin (attributed, reason kept)', [r['basis'] for r in RATE.values()], ['MANUAL'] * 3)
chk('DB: each manual rate has its approver and reason', one("select count(*) from store_applied_rates where basis='MANUAL' and approved_by is not null "
                                                          "and reason = 'Integrity test fixture'"), 3)


def pay(cur, amount, rate_id=None, k=None, token=CA, qty=1, product=None):
    b = {'items': [{'productId': product or kettle, 'quantity': qty}], 'paymentMethod': 'CASH', 'cashCurrency': cur,
         'cashReceivedForeign': amount, 'appliedRateId': rate_id or RATE[cur]['appliedRateId']}
    if k: b['clientRequestId'] = k
    return call('/sales', token, 'POST', b)


print('--- 1. no active shift')
c0 = counts(); s, b = pay('USD', '100')
chk('USD sale without a shift -> 409 SHIFT_REQUIRED', (s, b['code']), (409, 'SHIFT_REQUIRED'))
chk('DB: nothing written (sales, payments, payment_fx, movements, returns)', counts(), c0)
s, b = call('/sales', CA, 'POST', {'items': [{'productId': kettle, 'quantity': 1}], 'paymentMethod': 'CASH', 'cashReceived': 200})
chk('an ILS sale still works without a shift and without the provider', s, 201)

print('--- 2. shift; currency not initialized')
drawer = call('/drawers', AD, 'POST', {'name': 'FXI Till'})[1]['drawerId']
s, sh = call('/shifts', CA, 'POST', {'drawerId': drawer, 'openingCash': 500, 'foreignOpening': {'USD': 0}})
shift = sh['shiftId']
chk('shift opened with ILS 500.00 and USD 0 (DB)', (expected(shift, 'ILS'), expected(shift, 'USD'), expected(shift, 'EUR')), (50000, 0, None))
c0 = counts(); s, b = pay('EUR', '60')
chk('EUR not in the shift -> 409 SHIFT_CURRENCY_NOT_INITIALIZED', (s, b['code']), (409, 'SHIFT_CURRENCY_NOT_INITIALIZED'))
chk('DB: nothing written', counts(), c0)

print('--- 3. the approved example: 200.00 ILS, 100.00 USD at 3.20')
s, b = pay('USD', '100.00', k='fxi-approved-example-1'); sale_usd = b['saleId']
chk('201; fx 320.00 / 200.00 / 120.00', (s, b['fx']['converted'], b['fx']['payable'], b['fx']['change']), (201, '320.00', '200.00', '120.00'))
chk('DB payment: amount 200 (revenue), tendered 32000, change 12000',
    rows('select payment_method, amount, tendered_minor, change_minor from payments where sale_id=?', sale_usd)[0], ('CASH', 200.0, 32000, 12000))
chk('DB payment_fx: USD 10000 x 3200000 = 32000, due 20000, change 12000, MANUAL',
    rows('select currency, tendered_foreign_minor, ils_per_unit_ppm, converted_ils_minor, payable_ils_minor, change_ils_minor, rate_basis '
         'from payment_fx where sale_id=?', sale_usd)[0], ('USD', 10000, 3200000, 32000, 20000, 12000, 'MANUAL'))
chk('DB drawer: ILS 500 - 120 = 380.00; USD 100.00', (expected(shift, 'ILS'), expected(shift, 'USD')), (38000, 10000))

print('--- 4. EUR and JOD')
chk('EUR added to the open shift (0), audited', (call(f'/shifts/{shift}/currencies', CA, 'POST', {'currency': 'EUR', 'openingAmount': 0})[0],
                                                one("select count(*) from fx_audit where action='SHIFT_CURRENCY_INITIALIZED' and ref_id=? and currency='EUR'", shift)), (201, 1))
s, b = pay('EUR', '60'); sale_eur = b['saleId']
chk('EUR 60.00 at 3.50 = 210.00, change 10.00 (DB)', rows('select tendered_foreign_minor, converted_ils_minor, change_ils_minor from payment_fx where sale_id=?',
                                                         sale_eur)[0] if s == 201 else s, (6000, 21000, 1000))
call(f'/shifts/{shift}/currencies', CA, 'POST', {'currency': 'JOD', 'openingAmount': 0.5})
s, b = pay('JOD', '40.020'); sale_jod = b['saleId']
chk('JOD 40.020 at 5.00 = 200.10, change 0.10 (DB, fils)', rows('select tendered_foreign_minor, converted_ils_minor, change_ils_minor from payment_fx where sale_id=?',
                                                               sale_jod)[0] if s == 201 else s, (40020, 20010, 10))
chk('JOD with 4 decimals refused (no rounding)', pay('JOD', '40.0201')[0], 400)
chk('DB drawer after USD/EUR/JOD: ILS 380 - 10 - 0.10 = 369.90; EUR 60; JOD 0.500 + 40.020',
    (expected(shift, 'ILS'), expected(shift, 'EUR'), expected(shift, 'JOD')), (36990, 6000, 40520))

print('--- 5. insufficient physical ILS change; change coins cannot pay')
c0 = counts(); s, b = pay('USD', '1000')  # 3200 - 200 = 3000.00 change > 369.90
chk('-> 409 CHANGE_UNAVAILABLE', (s, b['code']), (409, 'CHANGE_UNAVAILABLE'))
chk('DB: nothing written; ILS still 369.90', (counts(), expected(shift, 'ILS')), (c0, 36990))
r2 = call('/fx/rates/manual', AD, 'POST', {'currency': 'USD', 'rate': '3.2345', 'reason': 'Integrity test fixture 2', 'confirmDeviation': True})[1]
s, b = pay('USD', '100', rate_id=r2['appliedRateId'])
chk('change 123.45 with 0.10 coins -> 409 CHANGE_NOT_PAYABLE; nothing written', (s, b['code'], counts()), (409, 'CHANGE_NOT_PAYABLE', c0))

print('--- 6. retry after the rate changed')
s, b = pay('USD', '100.00', rate_id=RATE['USD']['appliedRateId'], k='fxi-approved-example-1')
chk('same request id -> the SAME sale with its locked 3.20 rate (200)', (s, b['saleId'], b['fx']['rate'], b['fx']['change']), (200, sale_usd, '3.20', '120.00'))
chk('DB: still one payment_fx for it; nothing new', (one('select count(*) from payment_fx where sale_id=?', sale_usd), counts()), (1, c0))
s, b = pay('USD', '150', rate_id=RATE['USD']['appliedRateId'], k='fxi-approved-example-1')
chk('same id, another amount -> 409 REQUEST_KEY_USED', (s, b['code']), (409, 'REQUEST_KEY_USED'))
s, b = pay('USD', '100', rate_id=RATE['USD']['appliedRateId'])
chk('new sale with the withdrawn rate -> 409 RATE_CHANGED; nothing written', (s, b['code'], counts()), (409, 'RATE_CHANGED', c0))
r3 = call('/fx/rates/manual', AD, 'POST', {'currency': 'USD', 'rate': '3.30', 'reason': 'Integrity test fixture 3', 'confirmDeviation': True})[1]
s, b = pay('USD', '100', rate_id=r3['appliedRateId'])
chk('new sale with the new rate 3.30: change 130.00 (DB)', rows('select ils_per_unit_ppm, change_ils_minor from payment_fx where sale_id=?', b['saleId'])[0]
    if s == 201 else s, (3300000, 13000))
chk('DB: the earlier sale kept 3.20 (locked copy)', one('select ils_per_unit_ppm from payment_fx where sale_id=?', sale_usd), 3200000)
chk('DB: withdrawn rates kept with who withdrew them', one("select count(*) from store_applied_rates where currency='USD' and status='WITHDRAWN' "
                                                         "and withdrawn_by_user is not null"), 2)

print('--- 7. deposits and withdrawals per currency')
ils0, usd0 = expected(shift, 'ILS'), expected(shift, 'USD')
s1 = call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_IN', 'amount': 300, 'reason': 'Float ILS', 'requestKey': key()})[0]
s2 = call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_IN', 'amount': 50, 'reason': 'Float USD', 'requestKey': key(), 'currency': 'USD'})[0]
s3 = call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_OUT', 'amount': 30, 'reason': 'Bank EUR', 'requestKey': key(), 'currency': 'EUR'})[0]
s4, b4 = call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_OUT', 'amount': 41, 'reason': 'Too much JOD', 'requestKey': key(), 'currency': 'JOD'})
chk('ILS in 300, USD in 50, EUR out 30 (201); JOD out above 40.520 -> 409', (s1, s2, s3, s4, b4['code']), (201, 201, 201, 409, 'CASH_OUT_TOO_LARGE'))
chk('DB movements carry their currency', rows("select currency, type, amount_minor from cash_movements where shift_id=? order by movement_id", shift),
    [('ILS', 'CASH_IN', 30000), ('USD', 'CASH_IN', 5000), ('EUR', 'CASH_OUT', 3000)])
chk('DB drawer: ILS +300, USD +50, EUR 60-30, JOD unchanged', (expected(shift, 'ILS') - ils0, expected(shift, 'USD') - usd0, expected(shift, 'EUR'),
                                                              expected(shift, 'JOD')), (30000, 5000, 3000, 40520))
k = key(); a = call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_IN', 'amount': 5, 'reason': 'Retry', 'requestKey': k, 'currency': 'USD'})
b = call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_IN', 'amount': 5, 'reason': 'Retry', 'requestKey': k, 'currency': 'USD'})
c = call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_IN', 'amount': 5, 'reason': 'Retry', 'requestKey': k, 'currency': 'EUR'})
chk('same request key: recorded once; the key with another currency refused', (a[0], b[1]['movementId'] == a[1]['movementId'], c[0],
                                                                                one('select count(*) from cash_movements where request_key=?', k)), (201, True, 409, 1))

print('--- 8. refund of a foreign-cash sale: ILS at the invoice value')
ils0, usd0 = expected(shift, 'ILS'), expected(shift, 'USD')
item = one('select sale_item_id from sale_items where sale_id=?', sale_usd)
s, b = call('/returns', CA, 'POST', {'saleId': sale_usd, 'saleItemId': item, 'quantity': 1, 'reason': 'Faulty'})
chk('return of the USD sale (201), refund 200.00 ILS cash, into this shift', (s, rows('select refund_method, refund_minor, shift_id from returns where sale_id=?',
                                                                                    sale_usd)[0]), (201, ('CASH', 20000, shift)))
chk('DB drawer: ILS -200.00, USD unchanged', (ils0 - expected(shift, 'ILS'), expected(shift, 'USD') - usd0), (20000, 0))

print('--- 9. cheque refund paid in cash after the currency changes (Store Admin\'s own shift)')
adrawer = call('/drawers', AD, 'POST', {'name': 'FXI Office'})[1]['drawerId']
ashift = call('/shifts', AD, 'POST', {'drawerId': adrawer, 'openingCash': 100})[1]['shiftId']
s, chs = call('/sales', CA, 'POST', {'items': [{'productId': kettle, 'quantity': 1}], 'paymentMethod': 'CHEQUE',
                                     'cheque': {'number': 'FXI-' + uuid.uuid4().hex[:8], 'bank': 'Test Bank', 'dueDate': '2026-12-31'}})
cid = one('select cheque_id from cheques where sale_id=?', chs['saleId'])
call(f'/cheques/{cid}/status', AD, 'POST', {'toStatus': 'DEPOSITED'}); call(f'/cheques/{cid}/status', AD, 'POST', {'toStatus': 'CLEARED'})
item = one('select sale_item_id from sale_items where sale_id=?', chs['saleId'])
call('/returns', AD, 'POST', {'saleId': chs['saleId'], 'saleItemId': item, 'quantity': 1, 'reason': 'Faulty'})
rid = one('select cheque_refund_id from cheque_refunds where cheque_id=?', cid)
s, b = call(f'/cheque-refunds/{rid}/pay', AD, 'POST', {'method': 'CASH', 'requestKey': key()})
chk('200.00 owed, admin drawer holds 100.00 -> refused, still PENDING, no movement', (s, one('select status from cheque_refunds where cheque_refund_id=?', rid),
                                                                                    one('select count(*) from cash_movements where cheque_refund_id=?', rid)), (409, 'PENDING', 0))
call(f'/shifts/{ashift}/movements', AD, 'POST', {'type': 'CASH_IN', 'amount': 150, 'reason': 'Float', 'requestKey': key()})
s, b = call(f'/cheque-refunds/{rid}/pay', AD, 'POST', {'method': 'CASH', 'requestKey': key()})
chk('paid in cash: PAID, one ILS CHEQUE_REFUND_OUT of 200.00, admin drawer 250 -> 50', (s, one('select status from cheque_refunds where cheque_refund_id=?', rid),
                                                                                       rows('select currency, type, amount_minor from cash_movements where cheque_refund_id=?', rid),
                                                                                       expected(ashift, 'ILS')), (200, 'PAID', [('ILS', 'CHEQUE_REFUND_OUT', 20000)], 5000))

print('--- 10. concurrent checkouts and cash outs on one drawer')
call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_IN', 'amount': 1000, 'reason': 'Float for the burst', 'requestKey': key()})
ils0 = expected(shift, 'ILS')
usd_rate = r3['appliedRateId']
def sale_job(_): return ('sale', pay('USD', '100', rate_id=usd_rate))  # change 130.00 each
def out_job(_): return ('out', call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_OUT', 'amount': 60, 'reason': 'Concurrent',
                                                                              'requestKey': key()}))
with ThreadPoolExecutor(max_workers=12) as ex:
    res = list(ex.map(lambda i: (sale_job if i % 2 else out_job)(i), range(40)))
ok_sales = [r for t, r in res if t == 'sale' and r[0] == 201]; ok_outs = [r for t, r in res if t == 'out' and r[0] == 201]
refused = sorted({(r[0], (r[1] or {}).get('code')) for t, r in res if r[0] not in (200, 201)})
print(f'    {len(ok_sales)} sales and {len(ok_outs)} cash outs succeeded; refused: {refused}')
chk('the burst both succeeded and reached the drawer limit (some of each kind accepted, some refused)',
    (len(ok_sales) > 2, len(ok_outs) > 2, len(ok_sales) + len(ok_outs) < 40), (True, True, True))
chk('every refusal is a clean business refusal (CHANGE_UNAVAILABLE / CASH_OUT_TOO_LARGE), never a server error',
    all(c in ('CHANGE_UNAVAILABLE', 'CASH_OUT_TOO_LARGE', 'DRAWER_INSUFFICIENT') and s == 409 for s, c in refused), True)
chk('DB ILS = start - 130.00 x sales - 60.00 x cash outs, and never negative', (expected(shift, 'ILS'), expected(shift, 'ILS') >= 0),
    (ils0 - 13000 * len(ok_sales) - 6000 * len(ok_outs), True))
chk('DB: every successful sale has exactly one locked conversion and one payment', [
    (one('select count(*) from payment_fx where sale_id=?', r[1]['saleId']), one('select count(*) from payments where sale_id=?', r[1]['saleId'])) for r in ok_sales],
    [(1, 1)] * len(ok_sales))

print('--- 11. no negative balance anywhere; view = independent recomputation')
chk('DB: no shift / currency below zero', one('select count(*) from v_shift_cash_expected where expected_minor < 0'), 0)
recalc = one("""select :o + coalesce((select sum(cast(round(p.amount*100) as integer)) from payments p join sales x on x.sale_id=p.sale_id
                 where x.shift_id=:s and p.payment_method='CASH' and x.cash_currency='ILS'),0)
               - coalesce((select sum(change_ils_minor) from payment_fx where shift_id=:s),0)
               - coalesce((select sum(refund_minor) from returns where shift_id=:s and refund_method='CASH'),0)
               + coalesce((select sum(amount_minor) from cash_movements where shift_id=:s and currency='ILS' and type='CASH_IN'),0)
               - coalesce((select sum(amount_minor) from cash_movements where shift_id=:s and currency='ILS' and type in ('CASH_OUT','CHEQUE_REFUND_OUT')),0)""".replace(':o', '50000').replace(':s', str(shift)))
chk('DB: ILS of the cashier shift recomputed row by row = the view', recalc, expected(shift, 'ILS'))
for cur in ('USD', 'EUR', 'JOD'):
    rc = one(f"""select c.opening_minor + coalesce((select sum(tendered_foreign_minor) from payment_fx where shift_id={shift} and currency='{cur}'),0)
               + coalesce((select sum(amount_minor) from cash_movements where shift_id={shift} and currency='{cur}' and type='CASH_IN'),0)
               - coalesce((select sum(amount_minor) from cash_movements where shift_id={shift} and currency='{cur}' and type='CASH_OUT'),0)
               from shift_currency_cash c where c.shift_id={shift} and c.currency='{cur}'""")
    chk(f'DB: {cur} recomputed row by row = the view', rc, expected(shift, cur))

print('--- 12. reports: revenue in ILS once, foreign cash reported apart')
day = one('select substr(completed_at, 1, 10) from sales where sale_id=?', sale_usd)
s, summ = call(f'/reports/summary?from={day}&to={day}', AD)
gross_db = one("select round(sum(total), 2) from sales where store_id=? and status='COMPLETED' and substr(completed_at,1,10)=?", shini, day)
chk('summary gross sales = sum of completed invoice totals (DB), not the converted foreign values', round(summ['grossSales'], 2), gross_db)
fxr = call(f'/reports/fx?from={day}&to={day}', AD)[1]
fx_db = rows("select currency, count(*), sum(tendered_foreign_minor), sum(converted_ils_minor), sum(payable_ils_minor), sum(change_ils_minor) "
             "from payment_fx where store_id=? group by currency order by currency", shini)
rep = [(l['currency'], l['sales'], l['tendered'], l['convertedIls'], l['revenueIls'], l['changeIls']) for l in sorted(fxr['currencies'], key=lambda x: x['currency'])]
fmt = lambda v, c: f"{v // (1000 if c == 'JOD' else 100)}.{v % (1000 if c == 'JOD' else 100):0{3 if c == 'JOD' else 2}d}"
chk('FX report per currency = DB (count, tendered, converted, revenue, change)', rep,
    [(c, n, fmt(t, c), fmt(cv, 'ILS'), fmt(p, 'ILS'), fmt(ch, 'ILS')) for c, n, t, cv, p, ch in fx_db])
chk('FX report: revenue = amount due (converted - change), refund of the USD sale shown in ILS',
    ([l['refundedIls'] for l in fxr['currencies'] if l['currency'] == 'USD'], all(
        float(l['convertedIls']) - float(l['changeIls']) == float(l['revenueIls']) for l in fxr['currencies'])), (['200.00'], True))
chk('the other store sees no foreign cash', call(f'/reports/fx?from={day}&to={day}', T['neshan.admin'])[1]['currencies'], [])

print('--- 13. multi-currency close and reconciliation')
cur = call('/shifts/current', CA)[1]['shift']
exp = {c['currency']: c['expectedMinor'] for c in cur['currencies']}
s, b = call(f'/shifts/{shift}/close', CA, 'POST', {'countedCash': cur['expectedCash'], 'version': cur['version'],
                                                  'foreignCounts': {'USD': {'counted': exp['USD'] / 100}, 'EUR': {'counted': exp['EUR'] / 100}}})
chk('a currency missing from the count -> 400, shift still OPEN, nothing counted', (s, one('select status from cash_shifts where shift_id=?', shift),
                                                                                    one('select count(*) from shift_currency_cash where shift_id=? and counted_minor is not null', shift)), (400, 'OPEN', 0))
s, b = call(f'/shifts/{shift}/close', CA, 'POST', {'countedCash': cur['expectedCash'], 'version': cur['version'], 'foreignCounts': {
    'USD': {'counted': exp['USD'] / 100 - 1, 'note': 'One dollar short'}, 'EUR': {'counted': exp['EUR'] / 100}, 'JOD': {'counted': exp['JOD'] / 1000}}})
chk('closed with all currencies; USD difference -1.00 with its note (DB)', (s, one('select status from cash_shifts where shift_id=?', shift),
                                                                            rows("select currency, difference_minor, note from shift_currency_cash where shift_id=? order by currency", shift)),
    (200, 'CLOSED', [('EUR', 0, None), ('JOD', 0, None), ('USD', -100, 'One dollar short')]))
chk('DB: the stored ILS expected equals the view at closing', one('select expected_cash_minor from cash_shifts where shift_id=?', shift), expected(shift, 'ILS'))
chk('closed shift frozen: no USD movement', call(f'/shifts/{shift}/movements', AD, 'POST', {'type': 'CASH_IN', 'amount': 1, 'reason': 'Late',
                                                                                           'requestKey': key(), 'currency': 'USD'})[0], 409)
try:
    db.execute("update shift_currency_cash set counted_minor = 0 where shift_id = ?", (shift,)); chk('direct SQL change of a count refused', 'changed', 'refused')
except sqlite3.DatabaseError:
    chk('direct SQL change of a count refused', 'refused', 'refused')
try:
    db.execute("update payment_fx set change_ils_minor = 0 where sale_id = ?", (sale_usd,)); chk('direct SQL change of a locked conversion refused', 'changed', 'refused')
except sqlite3.DatabaseError:
    chk('direct SQL change of a locked conversion refused', 'refused', 'refused')

print('--- 14. store isolation')
chk("the other store's cashier cannot use this store's rate", call('/sales', T['neshan.cashier'], 'POST', {
    'items': [{'productId': kettle, 'quantity': 1}], 'paymentMethod': 'CASH', 'cashCurrency': 'USD', 'cashReceivedForeign': '100',
    'appliedRateId': usd_rate})[0] in (404, 409), True)
chk("the other store's admin cannot read this shift", call(f'/shifts/{shift}', T['neshan.admin'])[0], 404)
chk('DB: integrity and foreign keys', (one('pragma integrity_check'), rows('pragma foreign_key_check')), ('ok', []))

print(f"FX INTEGRITY CHECK PASS {R['pass']} FAIL {R['fail']}")
sys.exit(1 if R['fail'] else 0)
