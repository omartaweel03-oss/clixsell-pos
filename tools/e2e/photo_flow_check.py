"""Photo identification + phone-to-desktop invoice flow on the REAL backend jar over real HTTP, with a TEST-ONLY local
replacement for the Gemini API (a small HTTP server on 127.0.0.1 owned by this test). No real Gemini request, no API
key (a dummy placeholder is passed so the server takes the configured path), no internet, synthetic images only.
The jar's endpoint property clixsell.ai.gemini.endpoint points to the replacement: the application code is unchanged.

usage: python3 tools/e2e/photo_flow_check.py <store jar> [--out results.json]

Stable assertion IDs PH-nn. Scenarios: known product -> confirmation -> paired invoice exactly once; unknown; ambiguous;
missing size; Pampers 5 (not 4); Diet vs Zero; manual fallback; AI refusal; phone cancellation (nothing written);
timeout after commit (retry, one line); re-pairing; stale-invoice protection; AI timeout (bounded retry); request photo
retention after cancel and the cleanup policy. Matching accuracy against REAL photos is NOT measured here.
"""
import io, json, os, shutil, sqlite3, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), '..', '..'))
JAR = os.path.realpath(sys.argv[1])
OUT = sys.argv[sys.argv.index('--out') + 1] if '--out' in sys.argv else None
PORT, FAKE_PORT = 8182, 8199
DUMMY_KEY = 'TEST-ONLY-PLACEHOLDER-NOT-A-KEY'
WORK = tempfile.mkdtemp(prefix='clixsell-photo-e2e.')
assert not WORK.startswith(ROOT + os.sep)
DB = os.path.join(WORK, 'store.db')
results, procs = [], {}


def check(cid, name, cond, detail=''):
    results.append({'id': cid, 'status': 'PASS' if cond else 'FAIL', 'text': name, 'detail': '' if cond else str(detail)[:400]})
    print(('PASS  ' if cond else 'FAIL  ') + f'[{cid}] ' + name + ('' if cond else '  ' + str(detail)[:400]), flush=True)


# ── the test-only Gemini replacement: the image's colour selects a canned model answer ───────────
def rec(name, brand, category, size=None, unit=None, flavor=None, certainty='HIGH', product=True):
    d = {'isProduct': product, 'productName': name, 'productNameEn': name, 'brand': brand, 'category': category, 'certainty': certainty}
    if size is not None: d.update(sizeValue=size, sizeUnit=unit)
    if flavor: d['flavor'] = flavor
    return d


ANSWERS = {
    (200, 30, 30): rec('E2E Milk Fresh 1L', 'E2E Dairy', 'dairy', 1, 'L'),
    (30, 200, 30): rec('Mystery Herbal Tea', 'Unknown Leaf', 'tea', 20, 'pcs'),
    (30, 30, 200): rec('Choco Wafer', 'E2E Crunch', 'snacks', certainty='MEDIUM'),
    (200, 200, 30): rec('Pampers Baby-Dry', 'Pampers', 'baby', certainty='MEDIUM'),
    (200, 30, 200): rec('Pampers Baby-Dry Size 5', 'Pampers', 'baby', 5, 'size'),
    (30, 200, 200): rec('Coca-Cola Zero 330ml', 'Coca-Cola', 'drinks', 330, 'ml', flavor='Zero'),
}
REFUSE, SLOW = (120, 120, 120), (10, 10, 10)
fake = {'calls': 0, 'badKey': 0, 'keyInUrl': 0, 'slowCalls': 0}


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def do_POST(self):
        fake['calls'] += 1
        if self.headers.get('x-goog-api-key') != DUMMY_KEY: fake['badKey'] += 1
        if 'key=' in self.path: fake['keyInUrl'] += 1
        body = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))) or b'{}')
        import base64
        from PIL import Image
        data = base64.b64decode(body['contents'][0]['parts'][0]['inlineData']['data'])
        px = Image.open(io.BytesIO(data)).convert('RGB').getpixel((10, 10))
        key = min(list(ANSWERS) + [REFUSE, SLOW], key=lambda c: sum((a - b) ** 2 for a, b in zip(c, px)))
        if key == SLOW:
            fake['slowCalls'] += 1
            time.sleep(4)
        if key == REFUSE:
            out = {'promptFeedback': {'blockReason': 'SAFETY'}}
        else:
            out = {'candidates': [{'finishReason': 'STOP', 'content': {'parts': [{'text': json.dumps(ANSWERS.get(key, {}))}]}}]}
        b = json.dumps(out).encode()
        try:
            self.send_response(200); self.send_header('Content-Type', 'application/json'); self.send_header('Content-Length', str(len(b)))
            self.end_headers(); self.wfile.write(b)
        except OSError:
            pass


# the real transport accepts HTTPS only: the replacement serves HTTPS with a throwaway self-signed certificate made
# here, trusted ONLY by this test's JVM (its own trust store in the work folder); nothing is installed system-wide
import ssl
TLS = os.path.join(WORK, 'tls'); os.makedirs(TLS)
subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=127.0.0.1',
                '-addext', 'subjectAltName=IP:127.0.0.1', '-keyout', f'{TLS}/key.pem', '-out', f'{TLS}/cert.pem'], check=True, capture_output=True)
TRUST_PW = uuid.uuid4().hex
subprocess.run(['keytool', '-importcert', '-noprompt', '-alias', 'e2e-fake-gemini', '-file', f'{TLS}/cert.pem', '-keystore', f'{TLS}/trust.p12',
                '-storetype', 'PKCS12', '-storepass', TRUST_PW], check=True, capture_output=True)
srv = ThreadingHTTPServer(('127.0.0.1', FAKE_PORT), Fake)
_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); _ctx.load_cert_chain(f'{TLS}/cert.pem', f'{TLS}/key.pem')
srv.socket = _ctx.wrap_socket(srv.socket, server_side=True)
threading.Thread(target=srv.serve_forever, daemon=True).start()


def jpeg(rgb):
    from PIL import Image
    o = io.BytesIO(); Image.new('RGB', (320, 240), rgb).save(o, 'JPEG', quality=95); return o.getvalue()


# ── store server ────────────────────────────────────────────────────────────────────────────────
def http(path, token=None, body=None, method=None, raw=None, ctype='application/json', timeout=30):
    data = raw if raw is not None else (None if body is None else json.dumps(body).encode())
    r = urllib.request.Request(f'http://127.0.0.1:{PORT}/api{path}', data=data, method=method,
                               headers={'Content-Type': ctype, **({'Authorization': 'Bearer ' + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            b = resp.read(); return resp.status, (json.loads(b) if b[:1] in (b'{', b'[') else None)
    except urllib.error.HTTPError as e:
        b = e.read()
        try: return e.code, json.loads(b) if b else None
        except ValueError: return e.code, None


def identify(token, rgb, rid=None):
    b = 'ph' + uuid.uuid4().hex
    raw = (f'--{b}\r\nContent-Disposition: form-data; name="clientRequestId"\r\n\r\n{rid or "ph-" + uuid.uuid4().hex[:20]}\r\n'.encode()
           + f'--{b}\r\nContent-Disposition: form-data; name="image"; filename="p.jpg"\r\nContent-Type: image/jpeg\r\n\r\n'.encode()
           + jpeg(rgb) + f'\r\n--{b}--\r\n'.encode())
    return http('/ai/identify', token, raw=raw, method='POST', ctype=f'multipart/form-data; boundary={b}')


def submit_request(token, fields, image):
    b = 'pr' + uuid.uuid4().hex
    parts = [f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode() for k, v in fields.items()]
    parts.append(f'--{b}\r\nContent-Disposition: form-data; name="image"; filename="p.jpg"\r\nContent-Type: image/jpeg\r\n\r\n'.encode() + image + b'\r\n')
    parts.append(f'--{b}--\r\n'.encode())
    return http('/product-requests', token, raw=b''.join(parts), method='POST', ctype=f'multipart/form-data; boundary={b}')


def one(sql, *a):
    c = sqlite3.connect(f'file:{DB}?mode=ro', uri=True); r = c.execute(sql, a).fetchone(); c.close(); return r[0] if r else None


env = {k: v for k, v in os.environ.items() if k not in ('CLIXSELL_GEMINI_API_KEY', 'CLIXSELL_GEMINI_API_KEY_FILE')}
for k in ('HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy'): env.pop(k, None)
env['JAVA_TOOL_OPTIONS'] = (f'-Djavax.net.ssl.trustStore={TLS}/trust.p12 -Djavax.net.ssl.trustStoreType=PKCS12 -Djavax.net.ssl.trustStorePassword={TRUST_PW} '
                            '-Dhttps.proxyHost=127.0.0.1 -Dhttps.proxyPort=9 -Dhttp.proxyHost=127.0.0.1 -Dhttp.proxyPort=9 -Dhttp.nonProxyHosts=127.0.0.1|localhost')
log = open(os.path.join(WORK, 'store.log'), 'w')
procs['store'] = subprocess.Popen(['java', '-jar', JAR, '--spring.profiles.active=demo', f'--server.port={PORT}',
                                   f'--spring.datasource.url=jdbc:sqlite:{DB}?foreign_keys=on', '--clixsell.db.create-if-missing=true',
                                   f'--clixsell.backup.dir={WORK}/backups', f'--clixsell.ai.gemini.endpoint=https://127.0.0.1:{FAKE_PORT}/v1beta',
                                   f'--clixsell.ai.gemini.api-key={DUMMY_KEY}', '--clixsell.ai.timeout-seconds=2',
                                   '--clixsell.ai.limit.user-per-minute=200', '--clixsell.ai.limit.store-per-minute=200',
                                   '--clixsell.product-requests.enabled=true'], stdout=log, stderr=subprocess.STDOUT, cwd=WORK, env=env)
try:
    for _ in range(240):
        try:
            if http('/auth/login', body={'username': 'sysadmin', 'password': 'Admin12345'})[0] == 200: break
        except Exception: pass
        time.sleep(0.5)
    sys_t = http('/auth/login', body={'username': 'sysadmin', 'password': 'Admin12345'})[1]['token']
    tag = uuid.uuid4().hex[:6]
    _, st = http('/admin/stores', sys_t, {'name': f'E2E Photo {tag}', 'address': 'Test street'}, 'POST')
    adm_u, cash_u = f'ph{tag}.admin', f'ph{tag}.cashier'
    http(f'/admin/stores/{st["storeId"]}/admins', sys_t, {'username': adm_u, 'fullName': 'Photo Manager', 'password': 'Shop-Owner-Pass-1'}, 'POST')
    adm = http('/auth/login', body={'username': adm_u, 'password': 'Shop-Owner-Pass-1'})[1]['token']
    http('/store/cashiers', adm, {'username': cash_u, 'fullName': 'Photo Cashier', 'password': 'Cashier-Pass-1'}, 'POST')
    login_c = lambda: http('/auth/login', body={'username': cash_u, 'password': 'Cashier-Pass-1'})[1]['token']
    cash, phone = login_c(), login_c()
    prods = {}
    for name, bc, price in (('E2E Milk Fresh 1L', '7290001000017', 5.5), ('E2E Choco Wafer 40g', '7290001000024', 3.0),
                            ('E2E Choco Wafer 45g', '7290001000031', 3.2), ('Pampers Baby-Dry Size 4 x 46', '7290001000048', 45.0),
                            ('Pampers Baby-Dry Size 5 x 40', '7290001000055', 47.0), ('Coca-Cola Diet 330ml', '7290001000062', 3.5),
                            ('Coca-Cola Zero 330ml', '7290001000079', 3.5)):
        s, p = http('/products', adm, {'name': name, 'barcode': bc, 'category': 'other', 'sellingPrice': price, 'costPrice': price / 2,
                                       'quantity': 30, 'minStock': 1, 'supplierName': 'E2E Supplier'}, 'POST')
        prods[name] = p['productId']
    s, ai = http('/ai/status', cash)
    check('PH-01', f'AI status uses the configured path against the LOCAL test replacement (state {(ai or {}).get("state")})',
          s == 200 and (ai or {}).get('available') is True, ai)
    money0 = (one('SELECT COUNT(*) FROM sales'), one('SELECT COUNT(*) FROM products'), one('SELECT COUNT(*) FROM sync_outbox'))

    # P1 known product -> confirmation -> paired invoice exactly once
    s, r = identify(phone, (200, 30, 30))
    top = (r or {}).get('candidates', [{}])[0] if (r or {}).get('candidates') else {}
    check('PH-02', f'known product: outcome {(r or {}).get("outcome")}, first candidate "{top.get("name")}" with price and stock from the database',
          s == 200 and r['outcome'] == 'MATCHED' and top.get('productId') == prods['E2E Milk Fresh 1L'] and top.get('sellingPrice') == 5.5, r)
    s, pr = http('/pos-link/pairings', cash, method='POST'); cart = 'cart-' + uuid.uuid4().hex
    http('/pos-link/desktop/poll', cash, {'pairingId': pr['pairingId'], 'cartId': cart, 'accepting': True}, 'POST')
    s, pb = http('/pos-link/pair', phone, {'code': pr['qrCode']}, 'POST')
    item = 'm-' + uuid.uuid4().hex
    body = {'pairingId': pr['pairingId'], 'clientItemId': item, 'cartId': cart, 'productId': top.get('productId'), 'packageId': None, 'quantity': 1}
    s1, t1 = http('/pos-link/phone/transfers', phone, body, 'POST')
    # timeout after commit: the phone never saw the answer and sends the SAME item again
    s2, t2 = http('/pos-link/phone/transfers', phone, body, 'POST')
    _, poll = http('/pos-link/desktop/poll', cash, {'pairingId': pr['pairingId'], 'cartId': cart, 'accepting': True}, 'POST')
    got = [i for i in (poll or {}).get('items', []) if i.get('clientItemId') == item]
    check('PH-03', 'cashier confirmed on the phone -> the desktop invoice receives exactly ONE line (2 sends of the same item)',
          s1 == 200 and s2 == 200 and len(got) == 1 and got[0]['productId'] == prods['E2E Milk Fresh 1L'], (s1, s2, got))
    check('PH-04', 'timeout after commit: the resend is a replay of the same item (no second line)',
          (t2 or {}).get('clientItemId') == item and (t2 or {}).get('status') in ('QUEUED', 'DELIVERED', 'DONE'), t2)
    http('/pos-link/desktop/ack', cash, {'pairingId': pr['pairingId'], 'results': [{'clientItemId': item, 'outcome': 'ADDED'}]}, 'POST')
    _, poll2 = http('/pos-link/desktop/poll', cash, {'pairingId': pr['pairingId'], 'cartId': cart, 'accepting': True}, 'POST')
    check('PH-05', 'after the desktop acknowledged ADDED, later polls deliver nothing again',
          not [i for i in (poll2 or {}).get('items', []) if i.get('clientItemId') == item], poll2)

    # stale invoice: the desktop moved to a new invoice; an item meant for the old one is refused, never redirected
    cart2 = 'cart-' + uuid.uuid4().hex
    http('/pos-link/desktop/poll', cash, {'pairingId': pr['pairingId'], 'cartId': cart2, 'accepting': True}, 'POST')
    s, x = http('/pos-link/phone/transfers', phone, {**body, 'clientItemId': 'm-' + uuid.uuid4().hex}, 'POST')
    _, poll3 = http('/pos-link/desktop/poll', cash, {'pairingId': pr['pairingId'], 'cartId': cart2, 'accepting': True}, 'POST')
    check('PH-06', f'stale invoice protection: item for the previous invoice refused (HTTP {s}, {(x or {}).get("code")}), new invoice gets nothing',
          s == 409 and (x or {}).get('code') == 'STALE_CART' and not (poll3 or {}).get('items'), (s, x, poll3))

    # re-pairing: the old pairing is ended; the phone pairs again and works on the new one only
    http(f'/pos-link/pairings/{pr["pairingId"]}', cash, method='DELETE')
    s, x = http('/pos-link/phone/transfers', phone, {**body, 'cartId': cart2, 'clientItemId': 'm-' + uuid.uuid4().hex}, 'POST')
    s_new, pr2 = http('/pos-link/pairings', cash, method='POST')
    http('/pos-link/desktop/poll', cash, {'pairingId': pr2['pairingId'], 'cartId': cart2, 'accepting': True}, 'POST')
    sp, _ = http('/pos-link/pair', phone, {'code': pr2['qrCode']}, 'POST')
    item2 = 'm-' + uuid.uuid4().hex
    s3, _ = http('/pos-link/phone/transfers', phone, {'pairingId': pr2['pairingId'], 'clientItemId': item2, 'cartId': cart2,
                                                       'productId': prods['E2E Milk Fresh 1L'], 'packageId': None, 'quantity': 1}, 'POST')
    _, poll4 = http('/pos-link/desktop/poll', cash, {'pairingId': pr2['pairingId'], 'cartId': cart2, 'accepting': True}, 'POST')
    check('PH-07', f're-pairing: the ended pairing is refused (HTTP {s}), the new pairing delivers exactly one line',
          s in (403, 404, 409, 410) and sp == 200 and s3 == 200 and len([i for i in (poll4 or {}).get('items', []) if i.get('clientItemId') == item2]) == 1,
          (s, sp, s3, poll4))

    # matching cases (the matcher works on the replacement's answers; real-photo accuracy is NOT claimed)
    s, r = identify(phone, (30, 200, 30))
    check('PH-08', f'unknown product: outcome {(r or {}).get("outcome")} (no confident candidate)', s == 200 and r['outcome'] in ('NO_MATCH',), r)
    s, r = identify(phone, (30, 30, 200))
    names = [c['name'] for c in (r or {}).get('candidates', [])]
    check('PH-09', f'ambiguous (Choco Wafer, size not visible): outcome {(r or {}).get("outcome")}, candidates {names[:3]}',
          s == 200 and r['outcome'] in ('AMBIGUOUS', 'INSUFFICIENT_INFO') and r['outcome'] != 'MATCHED', r)
    s, r = identify(phone, (200, 200, 30))
    check('PH-10', f'missing size (Pampers, no size): NOT matched automatically (outcome {(r or {}).get("outcome")})',
          s == 200 and r['outcome'] in ('AMBIGUOUS', 'INSUFFICIENT_INFO'), r)
    s, r = identify(phone, (200, 30, 200))
    c0 = ((r or {}).get('candidates') or [{}])[0]
    check('PH-11', f'Pampers 5: first candidate "{c0.get("name")}" (outcome {(r or {}).get("outcome")}), never Size 4 first',
          s == 200 and c0.get('productId') == prods['Pampers Baby-Dry Size 5 x 40'], r)
    s, r = identify(phone, (30, 200, 200))
    c0 = ((r or {}).get('candidates') or [{}])[0]
    check('PH-12', f'Diet vs Zero: answer "Zero" -> first candidate "{c0.get("name")}" (outcome {(r or {}).get("outcome")})',
          s == 200 and c0.get('productId') == prods['Coca-Cola Zero 330ml'], r)
    s, r = http('/products/by-barcode?code=7290001000062', phone)
    check('PH-13', 'manual fallback: the cashier scans / types the barcode and gets the exact product (Diet)',
          s == 200 and ((r or {}).get('product') or {}).get('productId') == prods['Coca-Cola Diet 330ml'], r)
    s, r = identify(phone, REFUSE)
    check('PH-14', f'AI refusal (safety block): clear error (HTTP {s}, {(r or {}).get("code")}), nothing matched', s >= 400 and 'REFUS' in str((r or {}).get('code', '')).upper(), (s, r))
    slow0 = fake['slowCalls']
    t0 = time.time(); s, r = identify(phone, SLOW); el = time.time() - t0
    check('PH-15', f'AI timeout: clear error after {el:.1f} s (HTTP {s}, {(r or {}).get("code")}), bounded: {fake["slowCalls"] - slow0} provider call(s)',
          s >= 500 and fake['slowCalls'] - slow0 <= 2 and el < 20, (s, r, fake['slowCalls'] - slow0, el))
    money1 = (one('SELECT COUNT(*) FROM sales'), one('SELECT COUNT(*) FROM products'), one('SELECT COUNT(*) FROM sync_outbox'))
    check('PH-16', 'phone cancellation / identification alone writes nothing: no sale, no product, no outbox event',
          money1 == money0, (money0, money1))
    check('PH-17', f'the replacement saw the dummy key ONLY in the x-goog-api-key header, never in the URL ({fake["calls"]} calls)',
          fake['badKey'] == 0 and fake['keyInUrl'] == 0 and fake['calls'] > 0, fake)

    # request photo retention after cancellation (cleanup policy)
    s, sub = submit_request(cash, {'clientRequestId': 'ph-' + uuid.uuid4().hex[:16], 'name': 'E2E Canceled Photo Item', 'source': 'PHOTO_AI'},
                            jpeg((90, 160, 40)))
    rq = (sub or {}).get('request', {})
    s, cn = http(f'/product-requests/{rq.get("requestId")}/cancel', cash, {'version': rq.get('version', 0)}, 'POST')
    kept = one('SELECT image IS NOT NULL FROM product_requests WHERE request_id = ?', rq.get('requestId'))
    served = http(f'/product-requests/{rq.get("requestId")}/image', adm)[0]
    check('PH-18', f'canceled request: photo no longer served (HTTP {served}); still stored until the next manager decision ({bool(kept)})',
          s == 200 and served in (403, 404, 410) and kept == 1, (s, served, kept))
    s, sub2 = submit_request(cash, {'clientRequestId': 'ph-' + uuid.uuid4().hex[:16], 'name': 'E2E Rejected Photo Item', 'source': 'PHOTO_AI'},
                             jpeg((160, 40, 90)))
    rq2 = (sub2 or {}).get('request', {})
    http(f'/product-requests/{rq2.get("requestId")}/reject', adm, {'version': rq2.get('version', 0), 'reason': 'Not sold here'}, 'POST')
    gone = (one('SELECT image IS NULL FROM product_requests WHERE request_id = ?', rq.get('requestId')),
            one('SELECT image IS NULL FROM product_requests WHERE request_id = ?', rq2.get('requestId')),
            one("SELECT COUNT(*) FROM product_request_events WHERE action = 'IMAGE_PURGED'"))
    check('PH-19', f'cleanup policy: the next manager decision removes the decided photo AND the canceled one (IMAGE_PURGED events {gone[2]})',
          gone[0] == 1 and gone[1] == 1 and gone[2] >= 2, gone)
except BaseException as x:
    import traceback
    check('PH-ERR', f'the test stopped with an error: {type(x).__name__}: {x}', False, traceback.format_exc()[-600:])
finally:
    p = procs.get('store')
    if p and p.poll() is None:
        p.terminate(); p.wait(60)
    srv.shutdown()
    passes = sum(1 for r in results if r['status'] == 'PASS'); fails = len(results) - passes
    print(f'RESULT: {"ALL PASSED" if fails == 0 else f"{fails} FAILURE(S)"} ({passes} checks passed, {fails} failed)')
    if OUT:
        with open(OUT, 'w', encoding='utf-8') as fh:
            json.dump({'suite': 'photo_flow_check', 'jar': os.path.basename(JAR), 'gemini': 'test-only local replacement (no real request, dummy key)',
                       'results': results}, fh, ensure_ascii=False, indent=1)
    shutil.rmtree(WORK, ignore_errors=True)
    sys.exit(1 if fails or not results else 0)
