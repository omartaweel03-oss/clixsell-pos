"""Photo identification on the REAL backend jar with NO AI key (the default installation), on a disposable
demo database, with no way out to the internet (run.sh suite "ai"). Proves that a server without an AI key
reports it clearly and that everything else keeps working. No AI service is called and no image leaves this
machine: the key variables are removed and every proxy points to a closed port.

Steps: disposable store -> users -> product -> status (NOT_CONFIGURED, no key, no model) -> identify refused
with AI_NOT_CONFIGURED for any image -> roles (anonymous 401, System Admin 403) -> nothing written ->
barcode lookup -> card sale -> stock decreased -> phone pairing still works."""
from safety import require_disposable_db  # stops unless this is the disposable test database
import json, sqlite3, sys, urllib.request, uuid

A = 'http://localhost:8080/api'; DB = require_disposable_db(sys.argv[1]); db = sqlite3.connect(DB); db.isolation_level = None
R = {'pass': 0, 'fail': 0}


def call(p, t=None, m='GET', b=None):
    r = urllib.request.Request(A + p, method=m, data=json.dumps(b).encode() if b is not None else None,
                               headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + t} if t else {})})
    return _open(r)


def _open(r):
    try:
        x = urllib.request.urlopen(r); body = x.read(); return x.status, (json.loads(body) if body else None), body
    except urllib.error.HTTPError as e:
        body = e.read()
        try: return e.code, (json.loads(body) if body else None), body
        except ValueError: return e.code, None, body


def multipart(p, t, image, request_id):
    boundary = 'e2e' + uuid.uuid4().hex
    parts = [f'--{boundary}\r\nContent-Disposition: form-data; name="clientRequestId"\r\n\r\n{request_id}\r\n'.encode(),
             f'--{boundary}\r\nContent-Disposition: form-data; name="image"; filename="p.jpg"\r\n'
             f'Content-Type: image/jpeg\r\n\r\n'.encode() + image + b'\r\n',
             f'--{boundary}--\r\n'.encode()]
    headers = {'Content-Type': f'multipart/form-data; boundary={boundary}'}
    if t: headers['Authorization'] = 'Bearer ' + t
    return _open(urllib.request.Request(A + p, method='POST', data=b''.join(parts), headers=headers))


def chk(name, a, b):
    ok = a == b; R['pass' if ok else 'fail'] += 1
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else f'  got {a!r} expected {b!r}'))


one = lambda s, *a: db.execute(s, a).fetchone()[0]
login = lambda u, p: call('/auth/login', m='POST', b={'username': u, 'password': p})
tag = uuid.uuid4().hex[:8]
FAKE_JPEG = bytes.fromhex('ffd8ffe000104a46494600010100000100010000') + b'\x00' * 200 + bytes.fromhex('ffd9')

print('--- 1. Disposable store, users, product')
sys_t = login('sysadmin', 'Admin12345')[1]['token']
s, st, _ = call('/admin/stores', sys_t, 'POST', {'name': f'E2E AI {tag}', 'address': 'Test street'})
chk('System Admin creates a disposable store (201)', s, 201); store = st['storeId']
admin_u, cash_u = f'e2eai{tag}.admin', f'e2eai{tag}.cashier'
chk('Store Admin created (201)', call(f'/admin/stores/{store}/admins', sys_t, 'POST',
                                      {'username': admin_u, 'fullName': 'E2E Admin', 'password': 'Shop-Owner-Pass-1'})[0], 201)
admin_t = login(admin_u, 'Shop-Owner-Pass-1')[1]['token']
chk('cashier created (201)', call('/store/cashiers', admin_t, 'POST',
                                  {'username': cash_u, 'fullName': 'E2E Cashier', 'password': 'Shop-Cashier-Pass-1'})[0], 201)
cash_t = login(cash_u, 'Shop-Cashier-Pass-1')[1]['token']
gel_bc = '2009100000505'
s, gel, _ = call('/products', admin_t, 'POST', {'name': 'E2E Shower Gel 500ml', 'barcode': gel_bc, 'category': 'other',
                                                'sellingPrice': 9.9, 'costPrice': 6.0, 'quantity': 10, 'minStock': 1,
                                                'supplierName': 'E2E Supplier'})
chk('product created (201)', s, 201); gel_id = gel['productId']

print('--- 2. Status without an AI key')
s, b, raw = call('/ai/status', cash_t)
chk('cashier reads the AI status (200)', s, 200)
chk('not available, NOT_CONFIGURED, no model name', (b['available'], b['state'], b.get('model')), (False, 'NOT_CONFIGURED', None))
chk('the status never contains a key field', any(k in raw.decode().lower() for k in ('apikey', 'api-key', 'api_key', 'secret')), False)
chk('Store Admin reads it too (200)', call('/ai/status', admin_t)[0], 200)

print('--- 3. Identify is refused clearly, for any image, and writes nothing')
counts = lambda: (one('select count(*) from products where store_id=?', store), one('select count(*) from sales where store_id=?', store),
                  one('select quantity from products where product_id=?', gel_id))
before = counts()
s, b, _ = multipart('/ai/identify', cash_t, FAKE_JPEG, 'e2e-' + tag + '-01')
chk('identify -> 503 AI_NOT_CONFIGURED', (s, (b or {}).get('code')), (503, 'AI_NOT_CONFIGURED'))
s, b, _ = multipart('/ai/identify', cash_t, b'not an image at all', 'e2e-' + tag + '-02')
chk('identify with garbage -> still 503 AI_NOT_CONFIGURED (no image processing without a key)', (s, (b or {}).get('code')),
    (503, 'AI_NOT_CONFIGURED'))
chk('nothing created, sold or changed by identify', counts(), before)

print('--- 4. Roles')
chk('anonymous status refused (401)', call('/ai/status')[0], 401)
chk('anonymous identify refused (401)', multipart('/ai/identify', None, FAKE_JPEG, 'e2e-' + tag + '-03')[0], 401)
chk('System Admin status refused (403)', call('/ai/status', sys_t)[0], 403)
chk('System Admin identify refused (403)', multipart('/ai/identify', sys_t, FAKE_JPEG, 'e2e-' + tag + '-04')[0], 403)

print('--- 5. Everything else keeps working')
s, lk, _ = call('/products/by-barcode?code=' + gel_bc, cash_t)
chk('barcode lookup finds the product (200)', (s, lk['product']['productId'] if s == 200 else lk), (200, gel_id))
s, sale, _ = call('/sales', cash_t, 'POST', {'items': [{'productId': gel_id, 'quantity': 2}], 'paymentMethod': 'CARD'})
chk('card sale completed (201 COMPLETED)', (s, (sale or {}).get('status')), (201, 'COMPLETED'))
chk('sale subtotal uses the database price (2 x 9.90)', round(float(sale['subtotal']), 2), 19.8)
chk('stock decreased by 2', one('select quantity from products where product_id=?', gel_id), 8)
s, pr, _ = call('/pos-link/pairings', cash_t, 'POST')
chk('desktop pairing QR still created (200)', s, 200)

print(f'\nAI (NO KEY) CHECK PASS {R["pass"]} FAIL {R["fail"]}')
sys.exit(0 if R['fail'] == 0 else 1)
