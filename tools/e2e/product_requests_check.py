"""Product requests (V11) on the REAL backend jar, on a disposable demo database, with no way out to the internet
(run.sh suites "product-requests" = switched ON for this test only, and "product-requests-off" = the default).
Every check goes through real HTTP; the database is only READ to prove what was (not) written.

Fixture: two stores with separate managers, two cashiers in store 1, a known barcode, an unknown barcode, an
ambiguous product (two similar names) and a missing variant (same brand, other size).

ON:  A  known barcode -> phone pairing -> invoice line on the desktop -> cash sale -> receipt -> stock down
     B  unknown barcode -> request -> approval with the original barcode -> scan -> sale -> return -> stock;
        again without a barcode: one is generated at approval and resolves to that product
     D  request with a photo (EXIF/GPS removed by the server) -> rejection -> reason visible to the cashier
     E  cancel, parallel approve/reject (one wins), duplicate retries (one request), another store / another cashier
        -> 404, System Admin -> 403, forged fields refused
     F  a product with the same barcode appears before approval -> approval refused, no duplicate, no money moved
     H  (partial) the approved product enters the existing sync outbox exactly once; no request or photo data does
OFF: I  (partial) feature disabled: status says so, submit refused, POS sale unaffected
C (mock photo -> known product), G (interrupted product creation) and J (Windows migration) are covered in other
layers (Flutter widget tests, backend integration tests, Windows CI) and are NOT claimed here."""
from safety import require_disposable_db  # stops unless this is the disposable test database
import io, json, sqlite3, sys, threading, urllib.parse, urllib.request, uuid

A = 'http://localhost:8080/api'; DB = require_disposable_db(sys.argv[1]); MODE = sys.argv[2] if len(sys.argv) > 2 else 'on'
db = sqlite3.connect(DB); db.isolation_level = None
R = {'pass': 0, 'fail': 0}


def _open(r):
    try:
        x = urllib.request.urlopen(r, timeout=30); body = x.read(); return x.status, (json.loads(body) if body and body[:1] in b'{[' else None), body
    except urllib.error.HTTPError as e:
        body = e.read()
        try: return e.code, (json.loads(body) if body else None), body
        except ValueError: return e.code, None, body


def call(p, t=None, m='GET', b=None):
    r = urllib.request.Request(A + p, method=m, data=json.dumps(b).encode() if b is not None else None,
                               headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + t} if t else {})})
    return _open(r)


def submit(t, fields, image=None, image_field='image'):
    boundary = 'e2e' + uuid.uuid4().hex
    parts = [f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode() for k, v in fields.items()]
    if image is not None:
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{image_field}"; filename="p.jpg"\r\n'
                     f'Content-Type: image/jpeg\r\n\r\n'.encode() + image + b'\r\n')
    parts.append(f'--{boundary}--\r\n'.encode())
    h = {'Content-Type': f'multipart/form-data; boundary={boundary}', 'Authorization': 'Bearer ' + t}
    return _open(urllib.request.Request(A + '/product-requests', method='POST', data=b''.join(parts), headers=h))


def chk(name, a, b):
    ok = a == b; R['pass' if ok else 'fail'] += 1
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else f'  got {a!r} expected {b!r}'))


def pid_of(res):
    b = res[1] if isinstance(res[1], dict) else {}
    return (b.get('product') or {}).get('productId') if res[0] == 200 else None


def code(res): return (res[1] or {}).get('code') if isinstance(res[1], dict) else None


def ean13(twelve):
    s = sum(int(d) * (1 if i % 2 == 0 else 3) for i, d in enumerate(twelve)); return twelve + str((10 - s % 10) % 10)


def jpeg_with_gps():
    from PIL import Image
    img = Image.new('RGB', (640, 480), (200, 30, 30))
    exif = Image.Exif(); exif[0x010F] = 'E2E-Camera-Make'; exif[0x8825] = {1: 'N', 2: (31.0, 46.0, 0.0), 3: 'E', 4: (35.0, 13.0, 0.0)}
    out = io.BytesIO(); img.save(out, 'JPEG', exif=exif.tobytes()); return out.getvalue()


one = lambda s, *a: db.execute(s, a).fetchone()[0]
login = lambda u, p: call('/auth/login', m='POST', b={'username': u, 'password': p})[1]['token']
tag = uuid.uuid4().hex[:8]
cid = lambda: 'e2e-' + uuid.uuid4().hex[:20]

print(f'--- 0. Fixture (mode {MODE})')
sys_t = login('sysadmin', 'Admin12345')
stores = []
for n in (1, 2):
    s, st, _ = call('/admin/stores', sys_t, 'POST', {'name': f'E2E Requests {n} {tag}', 'address': 'Test street'})
    chk(f'store {n} created (201)', s, 201)
    adm = f'e2epr{n}{tag}.admin'
    chk(f'store {n} manager created (201)', call(f'/admin/stores/{st["storeId"]}/admins', sys_t, 'POST',
                                                 {'username': adm, 'fullName': f'E2E Manager {n}', 'password': 'Shop-Owner-Pass-1'})[0], 201)
    stores.append({'id': st['storeId'], 'admin': login(adm, 'Shop-Owner-Pass-1')})
s1, s2 = stores
cash = []
for c in (1, 2):
    u = f'e2epr1{tag}.cashier{c}'
    chk(f'store 1 cashier {c} created (201)', call('/store/cashiers', s1['admin'], 'POST',
                                                   {'username': u, 'fullName': f'E2E Cashier {c}', 'password': 'Cashier-Pass-1'})[0], 201)
    cash.append(login(u, 'Cashier-Pass-1'))
c1, c2 = cash
u2 = f'e2epr2{tag}.cashier'
call('/store/cashiers', s2['admin'], 'POST', {'username': u2, 'fullName': 'E2E Cashier S2', 'password': 'Cashier-Pass-1'})
c_s2 = login(u2, 'Cashier-Pass-1')
digits = str(int(tag, 16)).ljust(12, '7')
known_bc = ean13('729' + digits[:9])
unknown_bc = ean13('7291' + digits[:8])
prods = {}
for name, bc, price in (('E2E Milk 1L', known_bc, 5.5), ('E2E Choco Wafer 40g', ean13('7293' + digits[:8]), 3.0),
                        ('E2E Choco Wafer 45g', ean13('7294' + digits[:8]), 3.2), ('E2E Shampoo Fresh 400ml', ean13('7295' + digits[:8]), 18.0)):
    body = {'name': name, 'category': 'other', 'sellingPrice': price, 'costPrice': round(price * 0.6, 2), 'quantity': 20, 'minStock': 1,
            'supplierName': 'E2E Supplier'}
    if bc: body['barcode'] = bc
    s, p, raw = call('/products', s1['admin'], 'POST', body)
    chk(f'fixture product "{name}" (201)', s, 201); prods[name] = p
    if s != 201: print('   ', raw[:300])
s, drawer, _ = call('/drawers', s1['admin'], 'POST', {'name': f'E2E Till {tag}'})
s, shift, _ = call('/shifts', c1, 'POST', {'drawerId': drawer['drawerId'], 'openingCash': 100})
chk('cashier 1 opened a shift (201)', s, 201)

s, st, _ = call('/product-requests/status', c1)
chk('status answers 200 for a cashier', s, 200)
chk(f'feature switch is {"ON (this test only)" if MODE == "on" else "OFF (default)"}', (st or {}).get('enabled'), MODE == 'on')
chk('System Admin cannot use product requests (403)', call('/product-requests/status', sys_t)[0], 403)
chk('anonymous cannot use product requests (401/403)', call('/product-requests/status')[0] in (401, 403), True)
money0 = (one('SELECT COUNT(*) FROM sales'), one('SELECT COALESCE(SUM(total), 0) FROM sales'))

if MODE == 'off':
    print('--- I. Feature OFF (the default installation)')
    before = one('SELECT COUNT(*) FROM product_requests')
    r = submit(c1, {'clientRequestId': cid(), 'name': 'E2E Off Item', 'source': 'MANUAL'})
    chk(f'submit refused while OFF (HTTP {r[0]}, {code(r)})', r[0] not in (200, 201), True)
    chk('nothing stored while OFF', one('SELECT COUNT(*) FROM product_requests'), before)
    chk('pending count still answers (enabled false)', (call('/product-requests/pending-count', s1['admin'])[1] or {}).get('enabled'), False)
    r = call('/products/by-barcode?code=' + known_bc, c1)
    chk('barcode lookup unaffected (200)', r[0], 200)
    s, sale, _ = call('/sales', c1, 'POST', {'items': [{'productId': pid_of(r), 'quantity': 1}], 'paymentMethod': 'CASH', 'cashReceived': 10})
    chk('cash sale unaffected (201)', s, 201)
else:
    print('--- A. Known barcode -> paired invoice -> cash sale -> receipt -> stock')
    s, pr, _ = call('/pos-link/pairings', c1, 'POST'); cart = 'cart-' + uuid.uuid4().hex
    chk('desktop opens a pairing QR (200)', s, 200)
    call('/pos-link/desktop/poll', c1, 'POST', {'pairingId': pr['pairingId'], 'cartId': cart, 'accepting': True})
    phone = login(f'e2epr1{tag}.cashier1', 'Cashier-Pass-1')   # the same cashier on the phone (second session)
    s, pb, _ = call('/pos-link/pair', phone, 'POST', {'code': pr['qrCode']}); chk('phone paired with the desktop (200)', s, 200)
    r = call('/products/by-barcode?code=' + known_bc + '&format=EAN_13', phone); chk('phone finds the known barcode (200)', r[0], 200)
    known_id = pid_of(r)
    item = 'm-' + uuid.uuid4().hex
    s, tr, _ = call('/pos-link/phone/transfers', phone, 'POST', {'pairingId': pr['pairingId'], 'clientItemId': item, 'cartId': cart,
                                                                  'productId': known_id, 'packageId': None, 'quantity': 2})
    chk('phone sent the item to the desktop invoice (200 QUEUED)', (s, (tr or {}).get('status')), (200, 'QUEUED'))
    s, poll, _ = call('/pos-link/desktop/poll', c1, 'POST', {'pairingId': pr['pairingId'], 'cartId': cart, 'accepting': True})
    got = [i for i in (poll or {}).get('items', []) if i.get('clientItemId') == item]
    chk('desktop received exactly one invoice line for it (2 x the known product)', [(g['productId'], g['quantity']) for g in got], [(known_id, 2)])
    chk('desktop acknowledged ADDED (204)', call('/pos-link/desktop/ack', c1, 'POST', {'pairingId': pr['pairingId'],
                                                 'results': [{'clientItemId': item, 'outcome': 'ADDED'}]})[0], 204)
    st_ = call(f'/pos-link/phone/transfers/{item}?pairingId={pr["pairingId"]}', phone)[1] or {}
    chk('phone sees DONE/ADDED', (st_.get('status'), st_.get('outcome')), ('DONE', 'ADDED'))
    lk = {'productId': known_id}
    q0 = one('SELECT quantity FROM products WHERE product_id = ?', lk['productId'])
    s, sale, _ = call('/sales', c1, 'POST', {'items': [{'productId': lk['productId'], 'quantity': 2}], 'paymentMethod': 'CASH', 'cashReceived': 20})
    chk('cash sale completed (201)', s, 201)
    chk('receipt can be looked up', call('/sales/lookup?code=' + urllib.parse.quote(sale['receiptCode']), c1)[0], 200)
    chk('stock decreased by 2', one('SELECT quantity FROM products WHERE product_id = ?', lk['productId']), q0 - 2)
    call('/auth/logout', phone, 'POST')

    print('--- B. Unknown barcode -> request -> approval -> scan -> sale -> return -> stock')
    chk('unknown barcode is not found (404)', call('/products/by-barcode?code=' + unknown_bc, c1)[0], 404)
    c1 = login(f'e2epr1{tag}.cashier1', 'Cashier-Pass-1')
    rid_b = cid()
    s, sub, _ = submit(c1, {'clientRequestId': rid_b, 'name': 'E2E Orange Juice 1L', 'brand': 'E2E Farm', 'size': '1L',
                            'barcode': unknown_bc, 'source': 'BARCODE_SCAN'})
    chk('request created (201)', s, 201); req = sub['request']
    chk('request PENDING, version 0', (req['status'], req['version']), ('PENDING', 0))
    s, again, _ = submit(c1, {'clientRequestId': rid_b, 'name': 'E2E Orange Juice 1L', 'brand': 'E2E Farm', 'size': '1L',
                              'barcode': unknown_bc, 'source': 'BARCODE_SCAN'})
    chk('retry with the same client id is a replay (200, same request)', (s, again['request']['requestId'], again['replayed']), (200, req['requestId'], True))
    chk('no product was created by the request', call('/products/by-barcode?code=' + unknown_bc, c1)[0], 404)
    s, cnt, _ = call('/product-requests/pending-count', s1['admin']); chk('manager sees 1 pending', (cnt or {}).get('pending'), 1)
    chk('cashier cannot approve (403)', call(f'/product-requests/{req["requestId"]}/approve', c1, 'POST',
                                             {'version': 0, 'name': 'X', 'category': 'other', 'sellingPrice': 1})[0], 403)
    s, det, _ = call(f'/product-requests/{req["requestId"]}', s1['admin']); chk('manager opens the request (200)', s, 200)
    sales_before = one('SELECT COUNT(*) FROM sales')
    s, ap, _ = call(f'/product-requests/{req["requestId"]}/approve', s1['admin'], 'POST',
                    {'version': det['request']['version'], 'name': 'E2E Orange Juice 1L', 'barcode': unknown_bc, 'category': 'other',
                     'sellingPrice': 7.5, 'costPrice': 5.0, 'openingQuantity': 12, 'minStock': 2, 'supplierName': 'E2E Supplier'})
    chk('manager approved (200)', s, 200)
    if s != 200: print('   ', ap)
    pid_b = (ap or {}).get('createdProductId')
    chk('request APPROVED and linked to the new product', ((ap or {}).get('status'), pid_b is not None), ('APPROVED', True))
    chk('approval created no sale (not an automatic sale)', one('SELECT COUNT(*) FROM sales'), sales_before)
    outbox_b = one("SELECT COUNT(*) FROM sync_outbox WHERE entity_type='PRODUCT' AND entity_id=? AND event_type='PRODUCT_UPSERT'", pid_b)
    r = call('/products/by-barcode?code=' + unknown_bc, c1)
    chk('scan now finds the approved product', (r[0], pid_of(r)), (200, pid_b))
    chk('price and stock are the manager\'s values', (((r[1] or {}).get('product') or {}).get('sellingPrice'), one('SELECT quantity FROM products WHERE product_id=?', pid_b)), (7.5, 12))
    s, sale, _ = call('/sales', c1, 'POST', {'items': [{'productId': pid_b, 'quantity': 3}], 'paymentMethod': 'CASH', 'cashReceived': 50})
    chk('sale of the approved product (201)', s, 201)
    full = call(f'/sales/{sale["saleId"]}', c1)[1]
    s = call('/returns', c1, 'POST', {'saleId': sale['saleId'], 'saleItemId': full['items'][0]['saleItemId'], 'quantity': 1,
                                      'reason': 'Damaged', 'requestKey': str(uuid.uuid4())})[0]
    chk('return of 1 (200/201)', s in (200, 201), True)
    chk('inventory 12 - 3 + 1 = 10', one('SELECT quantity FROM products WHERE product_id=?', pid_b), 10)
    chk('approved request cannot be approved twice (409)', call(f'/product-requests/{req["requestId"]}/approve', s1['admin'], 'POST',
                                                                {'version': 0, 'name': 'X', 'category': 'other', 'sellingPrice': 1})[0], 409)
    s, sub, _ = submit(c1, {'clientRequestId': cid(), 'name': 'E2E Loose Dates 500g', 'source': 'MANUAL'})
    rq = sub['request']
    s, ap, _ = call(f'/product-requests/{rq["requestId"]}/approve', s1['admin'], 'POST',
                    {'version': rq['version'], 'name': 'E2E Loose Dates 500g', 'generateBarcode': True, 'category': 'other',
                     'sellingPrice': 12, 'openingQuantity': 5, 'supplierName': 'E2E Supplier'})
    chk('approval without a barcode generates one (200)', s, 200)
    gen = one('SELECT barcode FROM products WHERE product_id=?', ap['createdProductId'])
    chk('generated barcode stored on the product', bool(gen), True)
    chk('generated barcode resolves to that product', pid_of(call('/products/by-barcode?code=' + str(gen), c1)), ap['createdProductId'])

    print('--- D. Photo request (sanitized) -> rejection -> reason visible')
    img = jpeg_with_gps()
    chk('test photo really carries EXIF/GPS', b'Exif' in img and b'E2E-Camera-Make' in img, True)
    s, sub, _ = submit(c2, {'clientRequestId': cid(), 'name': 'E2E Mystery Snack', 'source': 'PHOTO_AI'}, img)
    chk('photo request created (201)', s, 201)
    if s != 201: print('   ', sub)
    rd = sub['request']
    chk('request has a photo', rd['hasImage'], True)
    stored = db.execute('SELECT image FROM product_requests WHERE request_id=?', (rd['requestId'],)).fetchone()[0]
    chk('stored photo is a JPEG without EXIF/GPS/camera data', (stored[:2] == b'\xff\xd8', b'Exif' in stored, b'E2E-Camera-Make' in stored), (True, False, False))
    s, _, body = _open(urllib.request.Request(A + f'/product-requests/{rd["requestId"]}/image', headers={'Authorization': 'Bearer ' + s1['admin']}))
    chk('manager can view the photo (200, JPEG)', (s, body[:2]), (200, b'\xff\xd8'))
    chk('other cashier of the same store cannot view it (404)', call(f'/product-requests/{rd["requestId"]}/image', c1)[0], 404)
    s, rj, _ = call(f'/product-requests/{rd["requestId"]}/reject', s1['admin'], 'POST', {'version': rd['version'], 'reason': 'Not sold in this store'})
    chk('manager rejected (200)', (s, (rj or {}).get('status')), (200, 'REJECTED'))
    s, mine, _ = call('/product-requests/mine', c2)
    row = [x for x in (mine or {}).get('items', []) if x['requestId'] == rd['requestId']]
    chk('the cashier sees REJECTED with the reason', (row[0]['status'], row[0]['decisionNote']) if row else None, ('REJECTED', 'Not sold in this store'))
    chk('rejection removed the photo (privacy)', one('SELECT image IS NULL FROM product_requests WHERE request_id=?', rd['requestId']), 1)
    chk('rejection created no product', one("SELECT COUNT(*) FROM products WHERE name='E2E Mystery Snack'"), 0)

    print('--- E. Cancel, parallel decisions, duplicates, isolation, forged fields')
    s, sub, _ = submit(c1, {'clientRequestId': cid(), 'name': 'E2E Cancel Me', 'source': 'MANUAL'}); re_ = sub['request']
    chk('other cashier cannot cancel it (404)', call(f'/product-requests/{re_["requestId"]}/cancel', c2, 'POST', {'version': 0})[0], 404)
    chk('manager cannot cancel a cashier\'s request (403)', call(f'/product-requests/{re_["requestId"]}/cancel', s1['admin'], 'POST', {'version': 0})[0], 403)
    s, cn, _ = call(f'/product-requests/{re_["requestId"]}/cancel', c1, 'POST', {'version': 0})
    chk('requester canceled (200)', (s, (cn or {}).get('status')), (200, 'CANCELED'))
    chk('canceled request cannot be approved (409)', call(f'/product-requests/{re_["requestId"]}/approve', s1['admin'], 'POST',
                                                          {'version': 1, 'name': 'X', 'category': 'other', 'sellingPrice': 1})[0], 409)
    s, sub, _ = submit(c1, {'clientRequestId': cid(), 'name': 'E2E Race Item', 'source': 'MANUAL'}); rr = sub['request']
    res = {}
    def go(kind):
        if kind == 'approve':
            res[kind] = call(f'/product-requests/{rr["requestId"]}/approve', s1['admin'], 'POST',
                             {'version': 0, 'name': 'E2E Race Item', 'generateBarcode': True, 'category': 'other', 'sellingPrice': 2, 'openingQuantity': 1, 'supplierName': 'E2E Supplier'})[0]
        else:
            res[kind] = call(f'/product-requests/{rr["requestId"]}/reject', s1['admin'], 'POST', {'version': 0, 'reason': 'race'})[0]
    ts = [threading.Thread(target=go, args=(k,)) for k in ('approve', 'reject')]
    [t.start() for t in ts]; [t.join() for t in ts]
    chk(f'parallel approve/reject: exactly one wins ({res})', sorted(res.values()), [200, 409])
    final = one('SELECT status FROM product_requests WHERE request_id=?', rr['requestId'])
    chk('product exists only if approval won', one("SELECT COUNT(*) FROM products WHERE name='E2E Race Item'"), 1 if final == 'APPROVED' else 0)
    rid = cid(); codes = []
    def dup(): codes.append(submit(c1, {'clientRequestId': rid, 'name': 'E2E Rapid Tap', 'source': 'MANUAL'})[0])
    ts = [threading.Thread(target=dup) for _ in range(4)]; [t.start() for t in ts]; [t.join() for t in ts]
    chk(f'4 rapid identical submits -> one 201, the rest replays ({sorted(codes)})', sorted(codes), [200, 200, 200, 201])
    chk('exactly one request stored for them', one("SELECT COUNT(*) FROM product_requests WHERE suggested_name='E2E Rapid Tap'"), 1)
    rapid = one("SELECT request_id FROM product_requests WHERE suggested_name='E2E Rapid Tap'")
    chk('store 2 manager cannot see store 1 request (404)', call(f'/product-requests/{rapid}', s2['admin'])[0], 404)
    chk('store 2 cashier cannot see it (404)', call(f'/product-requests/{rapid}', c_s2)[0], 404)
    chk('store 2 manager cannot approve it (404)', call(f'/product-requests/{rapid}/approve', s2['admin'], 'POST',
                                                        {'version': 0, 'name': 'X', 'category': 'other', 'sellingPrice': 1})[0], 404)
    chk('store 2 list does not contain it', rapid in [x['requestId'] for x in call('/product-requests?status=PENDING', s2['admin'])[1]['items']], False)
    for forged in ('storeId', 'status', 'requestedBy', 'sellingPrice'):
        r = submit(c1, {'clientRequestId': cid(), 'name': 'E2E Forged', 'source': 'MANUAL', forged: '1'})
        chk(f'forged field "{forged}" refused (400)', r[0], 400)
    chk('forged approval field refused (400)', call(f'/product-requests/{rapid}/approve', s1['admin'], 'POST',
                                                    {'version': 0, 'name': 'X', 'category': 'other', 'sellingPrice': 1, 'storeId': s2['id']})[0], 400)
    chk('unknown upload part refused', submit(c1, {'clientRequestId': cid(), 'name': 'E2E X', 'source': 'MANUAL'}, b'abc', 'receipt')[0] in (400, 415), True)
    chk('non-image upload refused (415/400)', submit(c1, {'clientRequestId': cid(), 'name': 'E2E X', 'source': 'MANUAL'}, b'GIF89a' + b'0' * 50)[0] in (400, 415), True)
    chk('pending request for an existing barcode refused (409)', code(submit(c1, {'clientRequestId': cid(), 'name': 'E2E Milk again',
                                                                               'barcode': known_bc, 'source': 'BARCODE_SCAN'})), 'PRODUCT_ALREADY_EXISTS')

    print('--- F. The product appears before approval: no duplicate, no money')
    late_bc = ean13('7296' + digits[:8])   # never equal to known_bc ('729' + digits[:9]); '7292' + digits[1:9] was, whenever digits started with 2
    s, sub, _ = submit(c1, {'clientRequestId': cid(), 'name': 'E2E Late Product', 'barcode': late_bc, 'source': 'BARCODE_SCAN'})
    if s != 201: print('    late-product request answered', s, sub)
    rf = sub['request']
    s, p, _ = call('/products', s1['admin'], 'POST', {'name': 'E2E Late Product (added by hand)', 'barcode': late_bc, 'category': 'other',
                                                      'sellingPrice': 4, 'costPrice': 2, 'quantity': 3, 'minStock': 1,
                                                      'supplierName': 'E2E Supplier'})
    chk('manager added the same barcode by hand (201)', s, 201)
    s, det, _ = call(f'/product-requests/{rf["requestId"]}', s1['admin'])
    chk('request detail shows the product that appeared since submission', len((det or {}).get('sameBarcodeProducts') or []), 1)
    money1 = (one('SELECT COUNT(*) FROM sales'), one('SELECT COALESCE(SUM(total), 0) FROM sales'))
    r = call(f'/product-requests/{rf["requestId"]}/approve', s1['admin'], 'POST',
             {'version': rf['version'], 'name': 'E2E Late Product', 'barcode': late_bc, 'category': 'other', 'sellingPrice': 4, 'supplierName': 'E2E Supplier'})
    chk(f'approval refused: the barcode now exists ({r[0]} {code(r)})', r[0], 409)
    chk('no duplicate product for that barcode', one('SELECT COUNT(*) FROM products WHERE barcode=?', late_bc), 1)
    chk('request still PENDING (manager can reject it)', one('SELECT status FROM product_requests WHERE request_id=?', rf['requestId']), 'PENDING')
    chk('no sale or money changed', (one('SELECT COUNT(*) FROM sales'), one('SELECT COALESCE(SUM(total), 0) FROM sales')), money1)

    print('--- H (partial). Sync outbox: the product once, never the request or the photo')
    chk('the approval put the new product into the existing sync outbox exactly once (PRODUCT_UPSERT)', outbox_b, 1)
    chk('no product-request data in the sync outbox (request ids, rejected/canceled names, decision notes)',
        one("SELECT COUNT(*) FROM sync_outbox WHERE payload LIKE '%request_id%' OR payload LIKE '%client_request%' "
            "OR payload LIKE '%E2E Mystery Snack%' OR payload LIKE '%E2E Cancel Me%' OR payload LIKE '%Not sold in this store%'"), 0)
    chk('no outbox entity type for requests', one("SELECT COUNT(*) FROM sync_outbox WHERE entity_type LIKE '%REQUEST%'"), 0)

    print('--- Integrity')
    chk('PRAGMA foreign_key_check is empty', db.execute('PRAGMA foreign_key_check').fetchall(), [])
    chk('PRAGMA integrity_check ok', one('PRAGMA integrity_check'), 'ok')
    chk('every APPROVED request has an approval event', one("SELECT COUNT(*) FROM product_requests r WHERE status='APPROVED' AND NOT EXISTS "
                                                           "(SELECT 1 FROM product_request_events e WHERE e.request_id=r.request_id AND e.action='APPROVED')"), 0)

print(f'PASS {R["pass"]}  FAIL {R["fail"]}')
sys.exit(0 if R['fail'] == 0 else 1)
