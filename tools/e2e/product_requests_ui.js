// Product requests (V11): the REAL desktop app in Chrome on a DISPOSABLE demo database (run.sh suite
// "product-requests-ui", backend switched on for this suite only). Requests are sent by the demo cashier through the
// real API (the phone screens are covered by Flutter widget tests); the Store Admin then reviews them in the app:
// list + pending badge, review panel, rejection with a reason, approval through the final review dialog.
// Every step is checked against the API/database and captured. All names, prices and photos are SYNTHETIC.
const { requireDisposable } = require('./safety.js');
const { out: OUT } = requireDisposable();
const { chromium } = require('playwright');
const { execSync } = require('child_process');
const fs = require('fs');
const path = require('path');

const RESULTS = []; let shotNo = 0;
function rec(area, action, expected, actual, pass, evidence = '') {
  RESULTS.push({ area, action, pass: !!pass });
  console.log(`${pass ? 'PASS' : 'FAIL'} [${area}] ${action} | expected: ${expected} | actual: ${actual}${evidence ? ' | ' + evidence : ''}`);
}
const dbJson = sql => JSON.parse(execSync(`python3 ${__dirname}/dbq.py --json "${sql.replace(/"/g, '\\"')}"`).toString());
const one = sql => { const r = dbJson(sql); return r.length ? r[0][0] : null; };
const sh = a => `'${String(a).replace(/'/g, "'\\''")}'`;
const api = (method, p, token, body) => {
  const args = ['-s', '-w', '\\n%{http_code}', '-X', method, `http://127.0.0.1:8080/api${p}`];
  if (token) args.push('-H', `Authorization: Bearer ${token}`);
  if (body) args.push('-H', 'Content-Type: application/json', '-d', JSON.stringify(body));
  const outp = execSync('curl ' + args.map(sh).join(' ')).toString();
  const i = outp.lastIndexOf('\n'); let json = null; try { json = JSON.parse(outp.slice(0, i)); } catch (e) { /* */ }
  return { status: +outp.slice(i + 1), json };
};
const submit = (token, fields, image) => {
  const args = ['-s', '-w', '\\n%{http_code}', '-X', 'POST', 'http://127.0.0.1:8080/api/product-requests', '-H', `Authorization: Bearer ${token}`];
  for (const [k, v] of Object.entries(fields)) args.push('--form-string', `${k}=${v}`);
  if (image) args.push('-F', `image=@${image};type=image/jpeg`);
  const outp = execSync('curl ' + args.map(sh).join(' ')).toString();
  const i = outp.lastIndexOf('\n'); let json = null; try { json = JSON.parse(outp.slice(0, i)); } catch (e) { /* */ }
  return { status: +outp.slice(i + 1), json };
};
const ean13 = d12 => d12 + ((10 - ([...d12].reduce((s, c, i) => s + (+c) * (i % 2 ? 3 : 1), 0) % 10)) % 10);
const token = (u, pw) => api('POST', '/auth/login', null, { username: u, password: pw }).json.token;

let browser; let CUR = null;
const shot = async (p, name) => { const f = `${String(++shotNo).padStart(2, '0')}_${name}.png`; await p.screenshot({ path: path.join(OUT, f) }); return f; };
const field = async (p, label, value) => {
  const f = p.locator(`flt-semantics-host input[aria-label^="${label}"], flt-semantics-host textarea[aria-label^="${label}"]`).first();
  await f.click({ timeout: 8000 }); await p.keyboard.press('Control+A'); await p.keyboard.press('Backspace');
  await p.keyboard.type(String(value)); await p.waitForTimeout(300);
};
const button = async (p, name, wait = 1300) => { await p.getByRole('button', { name, exact: true }).last().click({ timeout: 8000 }); await p.waitForTimeout(wait); };
const txt = async p => (await p.locator('flt-semantics-host').innerText()) + '\n' + (await p.evaluate(() =>
  [...document.querySelectorAll('flt-semantics-host [aria-label]')].map(e => e.getAttribute('aria-label')).join('\n')));
async function step(area, action, fn) {
  try { await fn(); } catch (e) {
    let f = ''; try { f = await shot(CUR, 'FAILED_step'); } catch (x) { /* */ }
    rec(area, action, 'no error', 'ERROR: ' + e.message.split('\n')[0], false, f);
  }
}

(async () => {
  // ── data through the real API (synthetic) ──
  const tag = Date.now().toString().slice(-6);
  const cash = token('shini.cashier', 'Cashier-Pass-1');
  const img = path.join(OUT, '..', `synthetic-${tag}.jpg`);
  execSync(`python3 -c ${sh(`from PIL import Image, ImageDraw
i = Image.new('RGB', (640, 480), (240, 240, 235)); d = ImageDraw.Draw(i)
d.rectangle((180, 80, 460, 400), fill=(30, 120, 200)); d.text((200, 220), 'SYNTHETIC TEST PHOTO', fill=(255, 255, 255))
i.save('${img}', 'JPEG')`)}`);
  const r1 = submit(cash, { clientRequestId: `ui-a-${tag}`, name: `Synthetic Orange Juice 1L ${tag}`, brand: 'Test Farm', size: '1L',
    barcode: ean13('729123' + tag), source: 'BARCODE_SCAN' });
  const r2 = submit(cash, { clientRequestId: `ui-b-${tag}`, name: `Synthetic Mystery Snack ${tag}`, source: 'PHOTO_AI' }, img);
  fs.rmSync(img, { force: true });
  rec('Data', 'two synthetic requests sent by the demo cashier (API)', '201, 201', `${r1.status}, ${r2.status}`, r1.status === 201 && r2.status === 201);
  const idA = r1.json && r1.json.request.requestId; const idB = r2.json && r2.json.request.requestId;

  browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1440, height: 1000 }, deviceScaleFactor: 1 });
  const p = await ctx.newPage(); CUR = p; const errors = []; const bad = [];
  p.on('pageerror', e => errors.push(e.message));
  p.on('response', r => { if (r.url().includes(':8080/api') && r.status() >= 500) bad.push(`${r.status()} ${r.url()}`); });
  await p.goto('http://localhost:8090/', { waitUntil: 'networkidle' }); await p.waitForTimeout(3000);
  await p.evaluate(() => document.querySelector('flt-semantics-placeholder')?.click()); await p.waitForTimeout(800);

  await step('Manager', 'Store Admin signs in and opens Product requests', async () => {
    await field(p, 'Username', 'shini.admin'); await field(p, 'Password', 'Admin-Pass-1'); await p.keyboard.press('Enter'); await p.waitForTimeout(4000);
    const t0 = await txt(p);
    rec('Manager', 'sidebar shows "Product requests"', 'entry present', /Product requests/.test(t0) ? 'present' : 'missing', /Product requests/.test(t0));
    await p.getByRole('button', { name: /Product requests/ }).first().click({ timeout: 8000 }); await p.waitForTimeout(2500);
    const t = await txt(p);
    const f = await shot(p, 'manager_requests_list');
    rec('Manager', 'list shows both pending requests', 'both names', ['Orange Juice', 'Mystery Snack'].filter(n => t.includes(n)).join(', '),
      t.includes(`Orange Juice 1L ${tag}`) && t.includes(`Mystery Snack ${tag}`), f);
  });

  await step('Manager', 'rejects the photo request with a reason', async () => {
    await p.getByRole('button', { name: new RegExp(`Mystery Snack ${tag}`) }).first().click({ timeout: 8000 }); await p.waitForTimeout(2500);
    const f = await shot(p, 'manager_review_photo_request');
    const t = await txt(p);
    rec('Manager', 'review panel shows the proposed data (separate from product data)', 'name shown', t.includes(`Mystery Snack ${tag}`) ? 'shown' : 'missing', t.includes(`Mystery Snack ${tag}`), f);
    await button(p, 'Reject', 1200);
    await field(p, 'Reason for the cashier', 'Synthetic test: not sold in this store');
    await shot(p, 'manager_reject_dialog');
    await p.getByRole('button', { name: 'Reject', exact: true }).last().click({ timeout: 8000 }); await p.waitForTimeout(2500);
    const st = one(`SELECT status || '|' || COALESCE(decision_note,'') || '|' || (image IS NULL) FROM product_requests WHERE request_id = ${idB}`);
    const f2 = await shot(p, 'manager_after_reject');
    rec('Manager', 'request REJECTED with the reason; photo removed (privacy)', 'REJECTED|Synthetic test: not sold in this store|1', st,
      st === 'REJECTED|Synthetic test: not sold in this store|1', f2);
    const mine = api('GET', '/product-requests/mine', cash).json;
    const row = mine && mine.items.find(x => x.requestId === idB);
    rec('Cashier', 'the cashier sees the reason (API)', 'REJECTED + reason', row ? `${row.status} + ${row.decisionNote}` : 'missing',
      !!row && row.status === 'REJECTED' && row.decisionNote === 'Synthetic test: not sold in this store');
  });

  await step('Manager', 'approves the barcode request through the final review', async () => {
    await p.getByRole('button', { name: new RegExp(`Orange Juice 1L ${tag}`) }).first().click({ timeout: 8000 }); await p.waitForTimeout(2500);
    await p.locator('flt-semantics-host').getByText('Category', { exact: true }).first().click({ timeout: 8000 }); await p.waitForTimeout(900);
    let picked = false;
    for (const role of ['option', 'menuitem', 'button']) {
      const l = p.getByRole(role, { name: 'Beverages', exact: true });
      if (await l.count()) { await l.last().click({ timeout: 8000 }); picked = true; break; }
    }
    if (!picked) await p.keyboard.press('ArrowDown').then(() => p.keyboard.press('ArrowDown')).then(() => p.keyboard.press('Enter'));
    await p.waitForTimeout(800);
    await field(p, 'Price (₪)', '7.50');
    await field(p, 'Supplier', 'Synthetic Supplier');
    await field(p, 'Opening stock', '12');
    await shot(p, 'manager_approve_form');
    await p.getByRole('button', { name: 'Approve and add product', exact: true }).first().click({ timeout: 8000 }); await p.waitForTimeout(1500);
    const f = await shot(p, 'manager_final_review_dialog');
    const t = await txt(p);
    rec('Manager', 'final review dialog before anything is saved', 'dialog shown', /Add this product\?/.test(t) ? 'shown' : 'missing', /Add this product\?/.test(t), f);
    rec('Manager', 'nothing created before the final confirmation', 'PENDING', one(`SELECT status FROM product_requests WHERE request_id = ${idA}`),
      one(`SELECT status FROM product_requests WHERE request_id = ${idA}`) === 'PENDING');
    await p.getByRole('button', { name: 'Approve and add product', exact: true }).last().click({ timeout: 8000 }); await p.waitForTimeout(3000);
    const f2 = await shot(p, 'manager_after_approve');
    const pid = one(`SELECT created_product_id FROM product_requests WHERE request_id = ${idA} AND status = 'APPROVED'`);
    rec('Manager', 'request APPROVED and linked to a new product', 'product id', String(pid), !!pid, f2);
    if (pid) {
      const prod = dbJson(`SELECT selling_price, quantity, store_id FROM products WHERE product_id = ${pid}`)[0];
      rec('Manager', "product has the manager's price and opening stock in the same store", '7.5 / 12', `${prod[0]} / ${prod[1]}`, prod[0] === 7.5 && prod[1] === 12);
      rec('Manager', 'approval is not a sale', '0 sales of it', String(one(`SELECT COUNT(*) FROM sale_items WHERE product_id = ${pid}`)),
        one(`SELECT COUNT(*) FROM sale_items WHERE product_id = ${pid}`) === 0);
    }
  });

  await step('Language', 'Arabic (RTL) view of the same page', async () => {
    await p.getByRole('button', { name: /العربية/ }).first().click({ timeout: 8000 }); await p.waitForTimeout(2500);
    const t = await txt(p);
    const f = await shot(p, 'manager_requests_arabic_rtl');
    const dir = await p.evaluate(() => getComputedStyle(document.querySelector('flt-glass-pane') || document.body).direction);
    rec('Language', 'page title in Arabic', 'طلبات المنتجات', t.includes('طلبات المنتجات') ? 'shown' : 'missing', t.includes('طلبات المنتجات'), f);
    await p.getByRole('button', { name: /English/ }).first().click({ timeout: 8000 }).catch(() => {}); await p.waitForTimeout(1500);
  });

  await step('Layout', 'narrow window (900 px)', async () => {
    await p.setViewportSize({ width: 900, height: 900 }); await p.waitForTimeout(1200);
    const f = await shot(p, 'manager_requests_narrow_900');
    rec('Layout', 'page still usable at 900 px', 'no page error', errors.length ? errors[0] : 'none', errors.length === 0, f);
  });

  rec('App', 'no page error and no server error (5xx) during the run', 'none', [...errors, ...bad].join(' | ') || 'none', errors.length === 0 && bad.length === 0);
  await browser.close();
  const pass = RESULTS.filter(r => r.pass).length; const fail = RESULTS.length - pass;
  console.log(`PRODUCT REQUESTS UI PASS ${pass} FAIL ${fail}`);
  console.log('NOTE: screenshots show SYNTHETIC test data on a disposable database (not a real store).');
  process.exit(fail ? 1 : 0);
})().catch(e => { console.error('FAILED:', e); process.exit(1); });
