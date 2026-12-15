"""Mobile -> desktop POS link (graduation Android integration) through the real HTTP API on a disposable
demo database. Run via run.sh (suite "pos-link").

The desktop POS is played by this script exactly as lib/state/desktop_pos_link.dart + PosCart do it: it keeps
an invoice id (cart-<uuid>), polls /pos-link/desktop/poll, reloads the product from the server, adds the line
with the SERVER price (never a phone value), de-duplicates by clientItemId and acknowledges; the sale is then
completed through the normal /sales API. The phone is a second login of the same cashier.

20 steps: disposable store -> cashier -> desktop -> pairing -> mobile auth -> pair -> lookup -> confirm ->
transfer -> verify invoice -> repeat -> no duplicate -> complete sale -> receipt -> inventory -> financial
totals -> delayed request from the completed invoice -> next invoice unchanged -> cross-store attempt ->
rejection."""
from safety import require_disposable_db  # stops unless this is the disposable test database
import json, sqlite3, sys, urllib.parse, urllib.request, uuid

A = 'http://localhost:8080/api'; DB = require_disposable_db(sys.argv[1]); db = sqlite3.connect(DB); db.isolation_level = None
R = {'pass': 0, 'fail': 0}


def call(p, t=None, m='GET', b=None):
    r = urllib.request.Request(A + p, method=m, data=json.dumps(b).encode() if b is not None else None,
                               headers={'Content-Type': 'application/json', **({'Authorization': 'Bearer ' + t} if t else {})})
    try:
        x = urllib.request.urlopen(r); body = x.read(); return x.status, (json.loads(body) if body else None)
    except urllib.error.HTTPError as e:
        body = e.read()
        try: return e.code, (json.loads(body) if body else None)
        except ValueError: return e.code, None


def chk(name, a, b):
    ok = a == b; R['pass' if ok else 'fail'] += 1
    print(('PASS ' if ok else 'FAIL ') + name + ('' if ok else f'  got {a!r} expected {b!r}'))


def code(res):
    return (res[1] or {}).get('code') if isinstance(res[1], dict) else None


one = lambda s, *a: db.execute(s, a).fetchone()[0]
login = lambda u, p: call('/auth/login', m='POST', b={'username': u, 'password': p})
tag = uuid.uuid4().hex[:8]


class Desktop:
    """The desktop POS side: invoice id, lines, phone item ids (PosCart + DesktopPosLink rules)."""

    def __init__(self, token):
        self.t = token; self.cart = 'cart-' + uuid.uuid4().hex; self.lines = {}; self.seen = set()
        self.accepting = True; self.pairing = None

    def new_invoice(self):
        self.cart = 'cart-' + uuid.uuid4().hex; self.lines = {}; self.seen = set()

    def poll(self):
        s, b = call('/pos-link/desktop/poll', self.t, 'POST', {'pairingId': self.pairing, 'cartId': self.cart, 'accepting': self.accepting})
        assert s == 200, (s, b)
        results = []
        for it in b['items']:
            if it['clientItemId'] in self.seen:
                results.append({'clientItemId': it['clientItemId'], 'outcome': 'ADDED'}); continue
            if it['cartId'] != self.cart or not self.accepting:
                results.append({'clientItemId': it['clientItemId'], 'outcome': 'STALE_CART' if it['cartId'] != self.cart else 'CART_BUSY'}); continue
            ps, prod = call(f"/products/{it['productId']}", self.t)
            if ps != 200:
                results.append({'clientItemId': it['clientItemId'], 'outcome': 'NOT_FOUND'}); continue
            have = self.lines.get(prod['productId'], {'qty': 0})['qty']
            if have + it['quantity'] > prod['quantity']:
                results.append({'clientItemId': it['clientItemId'], 'outcome': 'STOCK_LIMIT'}); continue
            self.lines[prod['productId']] = {'qty': have + it['quantity'], 'price': prod['sellingPrice']}
            self.seen.add(it['clientItemId'])
            results.append({'clientItemId': it['clientItemId'], 'outcome': 'ADDED'})
        if results:
            chk('desktop acknowledgement accepted (204)', call('/pos-link/desktop/ack', self.t, 'POST',
                                                                {'pairingId': self.pairing, 'results': results})[0], 204)
        return b, results


print('--- 1. Disposable store')
sys_t = login('sysadmin', 'Admin12345')[1]['token']
s, st = call('/admin/stores', sys_t, 'POST', {'name': f'E2E PosLink {tag}', 'address': 'Test street'})
chk('System Admin creates a disposable store (201)', s, 201); store = st['storeId']

print('--- 2. Store Admin, cashier and products')
admin_u, cash_u = f'e2epl{tag}.admin', f'e2epl{tag}.cashier'
chk('Store Admin created (201)', call(f'/admin/stores/{store}/admins', sys_t, 'POST',
                                      {'username': admin_u, 'fullName': 'E2E Admin', 'password': 'Shop-Owner-Pass-1'})[0], 201)
admin_t = login(admin_u, 'Shop-Owner-Pass-1')[1]['token']
chk('cashier created (201)', call('/store/cashiers', admin_t, 'POST',
                                  {'username': cash_u, 'fullName': 'E2E Cashier', 'password': 'Shop-Cashier-Pass-1'})[0], 201)
milk_bc = '4006381333931'
s, milk = call('/products', admin_t, 'POST', {'name': 'E2E Milk 1L', 'barcode': milk_bc, 'category': 'dairy', 'sellingPrice': 5.5,
                                               'costPrice': 3.1, 'quantity': 20, 'minStock': 2, 'supplierName': 'E2E Supplier'})
chk('product with stock 20 created (201)', s, 201); milk_id = milk['productId']
stock0 = one('select quantity from products where product_id=?', milk_id)

print('--- 3. Desktop POS signs in and opens the pairing QR')
s, dl = login(cash_u, 'Shop-Cashier-Pass-1'); desk = Desktop(dl['token'])
s, pr = call('/pos-link/pairings', desk.t, 'POST')
chk('desktop creates a pairing (200)', s, 200); desk.pairing = pr['pairingId']
qr = pr['qrCode']; parts = qr.split(':')
chk('QR = CLIXSELL-PAIR:1:<id>:<secret>, holds no login token', (parts[0], parts[1], len(parts), desk.t in qr), ('CLIXSELL-PAIR', '1', 4, False))
chk('QR valid for at most 120 s', 0 < pr['expiresInSeconds'] <= 120, True)
desk.poll()

print('--- 4. Mobile authentication (second login of the same cashier)')
s, ml = login(cash_u, 'Shop-Cashier-Pass-1'); phone = ml['token']
chk('phone logs in (200), a different session from the desktop', (s, phone != desk.t), (200, True))
chk('System Admin cannot use the POS link (403)', call('/pos-link/pair', sys_t, 'POST', {'code': qr})[0], 403)
chk('anonymous cannot use the POS link (401/403)', call('/pos-link/pair', None, 'POST', {'code': qr})[0] in (401, 403), True)

print('--- 5. Pair')
s, b = call('/pos-link/pair', phone, 'POST', {'code': qr})
chk('phone pairs with the QR code (200)', s, 200)
chk('the same QR cannot be used again', code(call('/pos-link/pair', phone, 'POST', {'code': qr})), 'PAIRING_USED')
desk.poll()
s, ps = call('/pos-link/phone/state?pairingId=' + desk.pairing, phone)
chk('phone sees the desktop invoice id and accepting', (s, ps['cartId'], ps['accepting'], ps['desktopOnline']), (200, desk.cart, True, True))

print('--- 6. Barcode lookup (cashier never sees cost)')
s, lk = call('/products/by-barcode?code=' + milk_bc + '&format=EAN_13', phone)
chk('lookup finds the product in this store', (s, lk['product']['productId'] if s == 200 else lk), (200, milk_id))
chk('lookup answer: price and stock shown, cost withheld (null) for the cashier',
    (lk['product']['sellingPrice'], lk['product']['quantity'], lk['product'].get('costPrice')), (5.5, 20, None))

print('--- 7. Confirm + 8. Transfer to the current invoice')
item1 = 'm-' + uuid.uuid4().hex
s, tr = call('/pos-link/phone/transfers', phone, 'POST', {'pairingId': desk.pairing, 'clientItemId': item1, 'cartId': ps['cartId'],
                                                          'productId': milk_id, 'packageId': None, 'quantity': 2})
chk('transfer of 2 queued (200 QUEUED)', (s, tr['status']), (200, 'QUEUED'))
desk.poll()
s, ts = call(f'/pos-link/phone/transfers/{item1}?pairingId={desk.pairing}', phone)
chk('phone gets the result DONE/ADDED', (ts['status'], ts['outcome']), ('DONE', 'ADDED'))

print('--- 9/10. Verify the desktop invoice')
chk('desktop invoice: 2 x milk at the server price 5.5', desk.lines.get(milk_id), {'qty': 2, 'price': 5.5})

print('--- 11. Repeat (another scan)')
item2 = 'm-' + uuid.uuid4().hex
s, tr = call('/pos-link/phone/transfers', phone, 'POST', {'pairingId': desk.pairing, 'clientItemId': item2, 'cartId': desk.cart,
                                                          'productId': milk_id, 'quantity': 1})
chk('second transfer queued', (s, tr['status']), (200, 'QUEUED'))
desk.poll()
chk('desktop invoice now 3 x milk', desk.lines[milk_id]['qty'], 3)

print('--- 12. No duplicate on resend')
s, again = call('/pos-link/phone/transfers', phone, 'POST', {'pairingId': desk.pairing, 'clientItemId': item2, 'cartId': desk.cart,
                                                             'productId': milk_id, 'quantity': 1})
chk('resend of the same clientItemId returns the finished result', (s, again['outcome']), (200, 'ADDED'))
b, _ = desk.poll()
chk('nothing delivered again; invoice still 3 x milk', (len(b['items']), desk.lines[milk_id]['qty']), (0, 3))
chk('same id with other content is refused (ITEM_ID_REUSED)',
    code(call('/pos-link/phone/transfers', phone, 'POST', {'pairingId': desk.pairing, 'clientItemId': item2, 'cartId': desk.cart,
                                                           'productId': milk_id, 'quantity': 5})), 'ITEM_ID_REUSED')

print('--- 13. Complete the sale (nothing accepted during payment)')
desk.accepting = False; desk.poll()
chk('during payment the phone is refused (CART_BUSY)',
    code(call('/pos-link/phone/transfers', phone, 'POST', {'pairingId': desk.pairing, 'clientItemId': 'm-' + uuid.uuid4().hex,
                                                           'cartId': desk.cart, 'productId': milk_id, 'quantity': 1})), 'CART_BUSY')
chk('desktop invoice unchanged during payment', desk.lines[milk_id]['qty'], 3)
sales_before = one('select count(*) from sales where store_id=?', store)
s, sale = call('/sales', desk.t, 'POST', {'items': [{'productId': p, 'quantity': l['qty']} for p, l in desk.lines.items()],
                                          'paymentMethod': 'CARD'})
chk('sale completed (201 COMPLETED)', (s, sale.get('status')), (201, 'COMPLETED'))
completed_cart = desk.cart
desk.new_invoice(); desk.accepting = True; desk.poll()

print('--- 14. Receipt')
s, rc = call('/sales/lookup?code=' + urllib.parse.quote(sale['receiptCode']), desk.t)
chk('receipt lookup returns the same invoice and total', (s, rc['saleId'], rc['total']), (200, sale['saleId'], sale['total']))
chk('receipt line: 3 x milk at 5.5', [(i['quantity'], i['unitPrice']) for i in rc['items']], [(3, 5.5)])

print('--- 15. Inventory')
chk('DB: stock 20 -> 17', one('select quantity from products where product_id=?', milk_id), stock0 - 3)

print('--- 16. Financial totals (unchanged rules)')
tax = one('select tax_rate from stores where store_id=?', store)
sid = sale['saleId']
chk('DB: exactly one new sale', one('select count(*) from sales where store_id=?', store), sales_before + 1)
chk('DB: subtotal = 3 x 5.5', one('select subtotal from sales where sale_id=?', sid), 16.5)
chk('DB: total = subtotal + tax (store rate)', one('select total from sales where sale_id=?', sid), round(16.5 * (1 + tax / 100) + 1e-9, 2))
chk('DB: line unit price is the product price', one('select unit_price from sale_items where sale_id=?', sid), 5.5)
chk('DB: one payment equal to the total', (one('select count(*) from payments where sale_id=?', sid),
                                           one('select amount from payments where sale_id=?', sid)), (1, sale['total']))

print('--- 17. Delayed request bound to the completed invoice')
late = 'm-' + uuid.uuid4().hex
r = call('/pos-link/phone/transfers', phone, 'POST', {'pairingId': desk.pairing, 'clientItemId': late, 'cartId': completed_cart,
                                                      'productId': milk_id, 'quantity': 1})
chk('late item for the completed invoice is refused (409 STALE_CART)', (r[0], code(r)), (409, 'STALE_CART'))

print('--- 18. The next invoice is unchanged')
b, _ = desk.poll()
chk('nothing delivered to the new invoice; it stays empty', (len(b['items']), desk.lines), (0, {}))
chk('DB: no second sale, stock still 17', (one('select count(*) from sales where store_id=?', store),
                                           one('select quantity from products where product_id=?', milk_id)), (sales_before + 1, stock0 - 3))

print('--- 19. Cross-store attempt')
other = login('neshan.cashier', 'Cashier-Pass-1')[1]['token']
other_store = one("select store_id from users where username='neshan.cashier'")
other_sales = one('select count(*) from sales where store_id=?', other_store)
# a pairing QR from another desktop of THIS store (the Store Admin's), so the cashier's link stays open
s, pr2 = call('/pos-link/pairings', admin_t, 'POST')
call('/pos-link/desktop/poll', admin_t, 'POST', {'pairingId': pr2['pairingId'], 'cartId': 'cart-' + uuid.uuid4().hex, 'accepting': True})
r_pair = call('/pos-link/pair', other, 'POST', {'code': pr2['qrCode']})
r_state = call('/pos-link/phone/state?pairingId=' + desk.pairing, other)
r_send = call('/pos-link/phone/transfers', other, 'POST', {'pairingId': desk.pairing, 'clientItemId': 'm-' + uuid.uuid4().hex,
                                                           'cartId': desk.cart, 'productId': milk_id, 'quantity': 1})
foreign = one('select product_id from products where store_id=? limit 1', other_store)

print('--- 20. Rejection')
chk('other store cannot pair with this store\'s QR (404 PAIRING_NOT_FOUND)', (r_pair[0], code(r_pair)), (404, 'PAIRING_NOT_FOUND'))
chk('other store cannot read the link', code(r_state), 'PAIRING_NOT_FOUND')
chk('other store cannot send to the link', code(r_send), 'PAIRING_NOT_FOUND')
chk('a product of another store is refused on the real link',
    code(call('/pos-link/phone/transfers', phone, 'POST', {'pairingId': desk.pairing, 'clientItemId': 'm-' + uuid.uuid4().hex,
                                                           'cartId': desk.cart, 'productId': foreign, 'quantity': 1})), 'PRODUCT_NOT_FOUND')
chk('other store\'s lookup does not find this store\'s barcode', call('/products/by-barcode?code=' + milk_bc, other)[0] in (404,), True)
b, _ = desk.poll()
chk('desktop invoice still empty; no sale in either store',
    (desk.lines, one('select count(*) from sales where store_id=?', store), one('select count(*) from sales where store_id=?', other_store)),
    ({}, sales_before + 1, other_sales))
chk('logout of the phone ends the link for the desktop', call('/auth/logout', phone, 'POST')[0] in (200, 204), True)
b, _ = desk.poll()
chk('desktop sees the link closed', b['state'], 'CLOSED')
import os
log = open(os.path.join(os.environ['CLIXSELL_E2E_OUT'], 'backend.log'), errors='replace').read()
chk('backend log holds no login token, QR secret or pairing secret', any(x in log for x in (desk.t, phone, qr.split(':')[3], pr2['qrCode'].split(':')[3])), False)

print(f"PASS {R['pass']}  FAIL {R['fail']}")
sys.exit(0 if R['fail'] == 0 else 1)
