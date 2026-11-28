// Offline & Sync M1 in the real app (Chromium) on a DISPOSABLE demo database (run via run.sh).
//   node resilience_ui.js resilience        lost checkout answers, refresh + retry, indicator, saved cart
//   node resilience_ui.js offline-internet  the whole store day with the INTERNET blocked (local backend up)
const { requireDisposable } = require('./safety.js');
const { out: OUT } = requireDisposable();
const { chromium } = require('playwright');
const { execFileSync } = require('child_process');
const path = require('path');

const MODE = process.argv[2] || 'resilience';
const RESULTS = []; let shotNo = 0;
function rec(area, action, expected, actual, pass, evidence = '') {
  RESULTS.push({ area, action, pass: !!pass });
  console.log(`${pass ? 'PASS' : 'FAIL'} [${area}] ${action} | expected: ${expected} | actual: ${actual}${evidence ? ' | ' + evidence : ''}`);
}
const dbJson = sql => JSON.parse(execFileSync('python3', [`${__dirname}/dbq.py`, '--json', sql]).toString());
const one = sql => { const r = dbJson(sql); return r.length ? r[0][0] : null; };
const api = (method, p, token, body) => {
  const args = ['-s', '-w', '\\n%{http_code}', '-X', method, `http://127.0.0.1:8080/api${p}`];
  if (token) args.push('-H', `Authorization: Bearer ${token}`);
  if (body) args.push('-H', 'Content-Type: application/json', '-d', JSON.stringify(body));
  const outp = execFileSync('curl', args).toString();
  const i = outp.lastIndexOf('\n'); let json = null; try { json = JSON.parse(outp.slice(0, i)); } catch (e) { /* */ }
  return { status: +outp.slice(i + 1), json };
};
const token = (u, pw) => api('POST', '/auth/login', null, { username: u, password: pw }).json.token;

let browser; let CUR = null;
const external = []; // requests the app tried to send outside this computer
async function newPage(w = 1440, h = 1000) {
  const ctx = await browser.newContext({ viewport: { width: w, height: h }, deviceScaleFactor: 1 });
  if (MODE === 'offline-internet') {
    // no internet: only this computer (the local backend and the local web server) answers
    await ctx.route('**/*', r => {
      const host = new URL(r.request().url()).hostname;
      if (host === 'localhost' || host === '127.0.0.1') return r.continue();
      external.push(r.request().url());
      return r.abort('internetdisconnected');
    });
  }
  const p = await ctx.newPage(); CUR = p; const st = { errors: [], bad: [], tokens: [] };
  p.on('pageerror', e => st.errors.push(e.message));
  p.on('response', async r => {
    if (r.url().includes(':8080/api') && r.status() >= 500 && !r.url().endsWith('/api/health')) st.bad.push(`${r.status()} ${r.url()}`);
    if (r.url().endsWith('/api/auth/login') && r.status() === 200) {
      try { st.tokens.push((await r.json()).token); } catch (e) { /* */ }
    }
  });
  await p.goto('http://localhost:8090/', { waitUntil: 'networkidle' }); await p.waitForTimeout(3000);
  await enableSemantics(p);
  return { ctx, p, st };
}
async function enableSemantics(p) {
  await p.evaluate(() => document.querySelector('flt-semantics-placeholder')?.click()); await p.waitForTimeout(800);
}
const field = async (p, label, value) => {
  const f = p.locator(`flt-semantics-host input[aria-label^="${label}"], flt-semantics-host textarea[aria-label^="${label}"]`).first();
  await f.click({ timeout: 8000 }); await p.keyboard.press('Control+A'); await p.keyboard.press('Backspace');
  await p.keyboard.type(String(value)); await p.waitForTimeout(300);
};
const click = async (p, name, wait = 1300, nth = 0) => {
  await p.getByRole('button', { name, exact: true }).nth(nth).click({ timeout: 8000 }); await p.waitForTimeout(wait);
};
const closeReceipt = async p => {
  await p.getByRole('button', { name: 'New Invoice', exact: true }).last().click({ timeout: 8000 }); await p.waitForTimeout(1200);
};
const tile = async (p, text, wait = 900) => {
  const box = p.locator('flt-semantics-host input').first();
  await box.click({ timeout: 8000 }); await p.keyboard.press('Control+A'); await p.keyboard.press('Backspace');
  await p.keyboard.type(text); await p.waitForTimeout(900);
  await p.getByRole('button').filter({ hasText: text }).first().click({ timeout: 8000 }); await p.waitForTimeout(wait);
};
const txt = async p => (await p.locator('flt-semantics-host').innerText()) + '\n' + (await p.evaluate(() =>
  [...document.querySelectorAll('flt-semantics-host [aria-label]')].map(e => e.getAttribute('aria-label')).join('\n')));
const shot = async (p, name) => { const f = `${String(++shotNo).padStart(2, '0')}_${name}.png`; await p.screenshot({ path: path.join(OUT, f) }); return f; };
async function login(p, user, pw) { await field(p, 'Username', user); await field(p, 'Password', pw); await p.keyboard.press('Enter'); await p.waitForTimeout(3500); }
async function reloadAndLogin(p, user, pw) {
  await p.reload({ waitUntil: 'networkidle' }); await p.waitForTimeout(3000); await enableSemantics(p); await login(p, user, pw);
}
async function step(area, action, fn) {
  try { await fn(); } catch (e) {
    let f = ''; try { f = await shot(CUR, 'FAILED_step'); } catch (x) { /* */ }
    rec(area, action, 'no error', 'ERROR: ' + e.message.split('\n')[0], false, f);
  }
}
const isCheckout = r => r.method() === 'POST' && new URL(r.url()).pathname === '/api/sales';
const keySales = () => one("select count(*) from sales where client_request_id like 'pos-%'");

async function resilience() {
  const AD = token('shini.admin', 'Admin-Pass-1');
  api('PUT', '/store/settings', AD, { taxRate: 0 });
  const juice = api('POST', '/products', AD, { name: 'RS Juice', barcode: '7291110000660', category: 'beverages',
    sellingPrice: 7, quantity: 50, minStock: 1, supplierName: 'RS Supplier' }).json.productId;
  rec('Setup', 'test product RS Juice 7.00 ×50', 'created', juice, !!juice);
  const stock = () => one(`select quantity from products where product_id = ${juice}`);

  let { ctx, p, st } = await newPage();
  await login(p, 'shini.cashier', 'Cashier-Pass-1');

  await step('Indicator', 'local store server connected', async () => {
    await p.waitForTimeout(1500);
    const t = await txt(p);
    rec('Indicator', 'shows "Store server connected" (the local backend — not internet, not cloud)', 'Store server connected',
      t.includes('Store server connected'), t.includes('Store server connected') && !/cloud|internet/i.test(t), await shot(p, 'indicator_connected'));
  });

  // A. the answer is lost AFTER the server saved the sale
  let invoice = null;
  await step('Lost answer', 'server saves the sale, the answer never arrives', async () => {
    await p.route('**/api/sales', async r => {
      if (!isCheckout(r.request())) return r.continue();
      const resp = await r.fetch();               // reaches the server: the sale is committed
      void resp; await r.abort('connectionreset'); // ...but the browser gets no answer
    });
    await tile(p, 'RS Juice'); await tile(p, 'RS Juice');
    await click(p, 'Credit card', 600);
    await click(p, 'Complete Sale', 3000);
    const t = await txt(p);
    const f = await shot(p, 'lost_answer_not_confirmed');
    rec('Lost answer', '"The sale was not confirmed" — never "failed"; retry and discard offered', 'banner, no receipt',
      t.includes('The sale was not confirmed'), t.includes('The sale was not confirmed') && t.includes('Retry checkout')
        && !t.includes('Receipt') && !/sale failed|checkout failed/i.test(t), f);
    rec('Lost answer', 'DB: the server DID record it (1 sale with the request id), stock -2', '1 / 48',
      `${keySales()} / ${stock()}`, keySales() === 1 && stock() === 48);
    const ls = await p.evaluate(() => JSON.stringify(Object.assign({}, localStorage)));
    rec('Saved cart', 'browser storage holds the pending checkout id but no login token and no password', 'pos-… and no token',
      ls.includes('pos-') ? 'pos- id stored' : 'missing', ls.includes('pos-') && st.tokens.length > 0
        && st.tokens.every(tk => !ls.includes(tk)) && !ls.includes('Cashier-Pass-1') && !/bearer/i.test(ls));
  });
  await step('Lost answer', 'locked while not confirmed: adding a product changes nothing', async () => {
    await tile(p, 'RS Juice', 1200);
    const t = await txt(p);
    rec('Lost answer', 'message: finish the pending checkout first', 'Finish the pending checkout first',
      t.includes('Finish the pending checkout first'), t.includes('Finish the pending checkout first'));
  });
  // B. browser refresh while not confirmed, then retry
  await step('Refresh', 'reload the page and log in again', async () => {
    await p.unroute('**/api/sales');
    await reloadAndLogin(p, 'shini.cashier', 'Cashier-Pass-1');
    const t = await txt(p);
    rec('Refresh', 'the invoice and the not-confirmed checkout come back', 'restored + banner',
      t.includes('Your unfinished invoice was restored'), t.includes('Your unfinished invoice was restored')
        && t.includes('The sale was not confirmed'), await shot(p, 'after_refresh_restored'));
  });
  await step('Retry', 'Retry checkout returns the ORIGINAL sale', async () => {
    await click(p, 'Retry checkout', 3000);
    const t = await txt(p);
    invoice = one("select invoice_number from sales where client_request_id like 'pos-%'");
    rec('Retry', `receipt of ${invoice}; still ONE sale, stock still 48`, `${invoice} / 1 / 48`,
      `${t.includes(invoice)} / ${keySales()} / ${stock()}`, t.includes(invoice) && keySales() === 1 && stock() === 48
        && one("select count(*) from payments p join sales s on s.sale_id = p.sale_id where s.client_request_id like 'pos-%'") === 1,
      await shot(p, 'retry_same_sale'));
    await closeReceipt(p);
    const ls = await p.evaluate(() => Object.keys(localStorage).filter(k => k.includes('clixsell.pos.cart')).length);
    rec('Retry', 'nothing left in browser storage after the success', 0, ls, ls === 0);
  });
  // C. the request never reached the server
  await step('No connection', 'the checkout cannot reach the server', async () => {
    await p.route('**/api/sales', r => isCheckout(r.request()) ? r.abort('connectionrefused') : r.continue());
    await tile(p, 'RS Juice');
    await click(p, 'Credit card', 600);
    await click(p, 'Complete Sale', 3000);
    const t = await txt(p);
    rec('No connection', 'not confirmed (the app cannot know); nothing recorded', 'banner / 1 sale / 48',
      `${t.includes('The sale was not confirmed')} / ${keySales()} / ${stock()}`,
      t.includes('The sale was not confirmed') && keySales() === 1 && stock() === 48, await shot(p, 'no_connection_not_confirmed'));
    await p.unroute('**/api/sales');
    await click(p, 'Retry checkout', 3000);
    const t2 = await txt(p);
    rec('No connection', 'retry when the server answers: completed once', '2 sales / 47',
      `${keySales()} / ${stock()}`, t2.includes('INV-') && keySales() === 2 && stock() === 47);
    await closeReceipt(p);
  });
  // D. an unfinished (never sent) invoice survives a refresh; an explicit cancel removes it
  await step('Saved cart', 'unfinished invoice survives a refresh, cancel removes it', async () => {
    await tile(p, 'RS Juice');
    await reloadAndLogin(p, 'shini.cashier', 'Cashier-Pass-1');
    const t = await txt(p);
    rec('Saved cart', 'restored, no banner (nothing was sent)', 'restored',
      t.includes('Your unfinished invoice was restored'), t.includes('Your unfinished invoice was restored') && !t.includes('The sale was not confirmed'),
      await shot(p, 'unfinished_cart_restored'));
    await click(p, 'Cancel Invoice', 1200);
    await p.getByRole('button', { name: 'Cancel Invoice', exact: true }).last().click({ timeout: 8000 }); await p.waitForTimeout(1200);
    await reloadAndLogin(p, 'shini.cashier', 'Cashier-Pass-1');
    const t2 = await txt(p);
    rec('Saved cart', 'after the cancel nothing is restored', 'no restore', t2.includes('restored'), !t2.includes('restored'));
  });
  // E. the indicator follows the local backend's health
  await step('Indicator', 'health unreachable → "Store server unreachable", back → connected', async () => {
    await p.route('**/api/health', r => r.abort('connectionrefused'));
    await p.waitForTimeout(12000);
    const t = await txt(p);
    rec('Indicator', 'shows "Store server unreachable"', 'Store server unreachable', t.includes('Store server unreachable'),
      t.includes('Store server unreachable'), await shot(p, 'indicator_unreachable'));
    await p.unroute('**/api/health');
    await p.waitForTimeout(12000);
    const t2 = await txt(p);
    rec('Indicator', 'back to "Store server connected"', 'Store server connected', t2.includes('Store server connected'),
      t2.includes('Store server connected'));
  });
  rec('Browser', 'no page errors / no 5xx', '0 / 0', `${st.errors.length} / ${st.bad.length} ${st.errors.join(' | ').slice(0, 200)}`,
    st.errors.length === 0 && st.bad.length === 0);
  await ctx.close();
}

async function offlineInternet() {
  const AD = token('shini.admin', 'Admin-Pass-1');
  api('PUT', '/store/settings', AD, { taxRate: 0 });
  const juice = api('POST', '/products', AD, { name: 'OI Juice', barcode: '7291110000677', category: 'beverages',
    sellingPrice: 7, quantity: 30, minStock: 1, supplierName: 'OI Supplier' }).json.productId;
  const drawer = api('POST', '/drawers', AD, { name: 'OI Till' }).json.drawerId;
  rec('Setup', 'product OI Juice 7.00 ×30 and a drawer (local API)', 'created', `${juice}/${drawer}`, !!(juice && drawer));
  const stock = () => one(`select quantity from products where product_id = ${juice}`);

  let { ctx, p, st } = await newPage();
  await step('Login', 'cashier logs in with the internet blocked', async () => {
    await login(p, 'shini.cashier', 'Cashier-Pass-1');
    const t = await txt(p);
    rec('Login', 'POS opens', 'Point of Sale (POS)', t.includes('Point of Sale (POS)'), t.includes('Point of Sale (POS)'), await shot(p, 'offline_login_pos'));
  });
  await step('Search', 'product search', async () => {
    const box = p.locator('flt-semantics-host input').first();
    await box.click({ timeout: 8000 }); await p.keyboard.type('OI Juice'); await p.waitForTimeout(900);
    const t = await txt(p);
    rec('Search', 'OI Juice found', 'OI Juice', t.includes('OI Juice'), t.includes('OI Juice'));
    await p.keyboard.press('Control+A'); await p.keyboard.press('Backspace');
  });
  await step('Shift', 'open a cash shift with 100.00', async () => {
    await click(p, 'Open shift', 1200);
    await field(p, 'Opening cash', '100');
    await click(p, 'Open', 1800);
    const s = one("select opening_cash_minor || '/' || status from cash_shifts order by shift_id desc limit 1");
    rec('Shift', 'DB: shift OPEN 100.00', '10000/OPEN', s, s === '10000/OPEN');
  });
  let inv = null;
  await step('Cash sale', 'cash sale with change, invoice and receipt', async () => {
    await tile(p, 'OI Juice'); await tile(p, 'OI Juice');
    await click(p, 'Cash', 600);
    await click(p, 'Complete Sale', 1500);
    await field(p, 'Amount received', '20');
    await click(p, 'Complete payment', 3000);
    inv = one(`select s.invoice_number from sales s join sale_items i on i.sale_id = s.sale_id where i.product_id = ${juice} order by s.sale_id desc limit 1`);
    const t = await txt(p);
    rec('Cash sale', `receipt of ${inv} with change 6.00; stock 30 → 28`, `${inv} / 6.00 / 28`,
      `${t.includes(inv || '?')} / ${t.includes('6.00')} / ${stock()}`, !!inv && t.includes(inv) && t.includes('6.00') && stock() === 28,
      await shot(p, 'offline_cash_sale_receipt'));
    rec('Cash sale', 'DB: one CASH payment 14.00 in the open shift', 'CASH/14.0/shift',
      one(`select p.payment_method || '/' || p.amount || '/' || (s.shift_id is not null) from payments p join sales s on s.sale_id = p.sale_id where s.invoice_number = '${inv}'`),
      one(`select p.payment_method || '/' || p.amount || '/' || (s.shift_id is not null) from payments p join sales s on s.sale_id = p.sale_id where s.invoice_number = '${inv}'`) === 'CASH/14.0/1');
    await closeReceipt(p);
  });
  await step('Return', 'cash return of one piece from the drawer', async () => {
    await click(p, 'Return', 1300);
    await field(p, 'Invoice number or receipt code', inv); await click(p, 'Find', 1600);
    await field(p, 'Reason', 'Offline test return');
    await click(p, 'Confirm Return', 2500);
    const t = await txt(p);
    rec('Return', 'Return completed; stock 28 → 29; refund in the shift', 'completed / 29 / CASH',
      `${t.includes('Return completed')} / ${stock()} / ${one('select refund_method from returns order by return_id desc limit 1')}`,
      t.includes('Return completed') && stock() === 29 && one('select refund_method from returns order by return_id desc limit 1') === 'CASH',
      await shot(p, 'offline_return'));
    await click(p, 'Done', 1000).catch(() => {});
  });
  await step('Inventory', 'Store Admin changes stock through the local API', async () => {
    const r = api('PUT', `/products/${juice}`, AD, { name: 'OI Juice', barcode: '7291110000677', category: 'beverages',
      sellingPrice: 7, quantity: 40, minStock: 1, supplierName: 'OI Supplier' });
    rec('Inventory', 'stock set to 40', '200 / 40', `${r.status} / ${stock()}`, r.status === 200 && stock() === 40);
  });
  await step('Shift', 'close the shift: expected 107.00 = 100 + 14 − 7', async () => {
    await click(p, 'Close shift', 1500);
    await field(p, 'Counted cash', '107');
    await click(p, 'Close the shift', 2000);
    const r = one("select status || '/' || expected_cash_minor || '/' || difference_minor from cash_shifts order by shift_id desc limit 1");
    rec('Shift', 'DB: CLOSED, expected 10700, difference 0', 'CLOSED/10700/0', r, r === 'CLOSED/10700/0', await shot(p, 'offline_shift_closed'));
  });
  rec('Internet', 'requests the app tried to send outside this computer (all blocked)', 0,
    `${external.length} ${external.slice(0, 3).join(' ')}`, external.length === 0);
  rec('Browser', 'no page errors / no 5xx', '0 / 0', `${st.errors.length} / ${st.bad.length} ${st.errors.join(' | ').slice(0, 200)}`,
    st.errors.length === 0 && st.bad.length === 0);
  await ctx.close();
}

(async () => {
  browser = await chromium.launch();
  if (MODE === 'offline-internet') await offlineInternet(); else await resilience();
  await browser.close();
  const pass = RESULTS.filter(r => r.pass).length; const fail = RESULTS.length - pass;
  console.log(`\n${MODE === 'offline-internet' ? 'OFFLINE INTERNET UI' : 'RESILIENCE UI'} PASS ${pass} FAIL ${fail}`);
  process.exit(fail ? 1 : 0);
})().catch(e => { console.error('FAILED:', e); process.exit(1); });
