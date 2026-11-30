// Multi-currency (V10): the real app in Chromium on a DISPOSABLE demo database (run via run.sh fx-ui).
// The Store Admin's USD policy and manual test-fixture rate (3.20 — not a market rate), the cashier adds USD to the
// open shift, sells a 200.00 ILS invoice for 100.00 USD (320.00 ILS, change 120.00 ILS), sees an unpayable change
// refused, closes the shift counting ILS and USD; the Store Admin's settings panel. Test data only.
const { requireDisposable } = require('./safety.js');
const { out: OUT } = requireDisposable();
const { chromium } = require('playwright');
const { execFileSync } = require('child_process');
const path = require('path');

const RESULTS = []; let shotNo = 0;
function rec(area, action, expected, actual, pass, evidence = '') {
  RESULTS.push({ area, action, pass: !!pass });
  console.log(`${pass ? 'PASS' : 'FAIL'} [${area}] ${action} | expected: ${expected} | actual: ${actual}${evidence ? ' | ' + evidence : ''}`);
}
const dbJson = sql => JSON.parse(execFileSync('python3', [`${__dirname}/dbq.py`, '--json', sql]).toString());
const one = sql => { const r = dbJson(sql); return r.length ? r[0][0] : null; };
const row = sql => { const r = dbJson(sql); return r.length ? r[0] : null; };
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
async function newPage(w = 1440, h = 1000) {
  const ctx = await browser.newContext({ viewport: { width: w, height: h }, deviceScaleFactor: 1 });
  const p = await ctx.newPage(); CUR = p; const st = { errors: [], bad: [], sales: [] };
  p.on('pageerror', e => st.errors.push(e.message));
  p.on('response', async r => {
    const u = r.url();
    if (u.includes(':8080/api') && r.status() >= 500) st.bad.push(`${r.status()} ${u}`);
    if (/\/api\/sales$/.test(u) && r.request().method() === 'POST') {
      let body = null; try { body = JSON.parse(r.request().postData() || 'null'); } catch (e) { /* */ }
      st.sales.push({ status: r.status(), body });
    }
  });
  await p.goto('http://localhost:8090/', { waitUntil: 'networkidle' }); await p.waitForTimeout(3000);
  await p.evaluate(() => document.querySelector('flt-semantics-placeholder')?.click()); await p.waitForTimeout(800);
  return { ctx, p, st };
}
const field = async (p, label, value) => {
  const f = p.locator(`flt-semantics-host input[aria-label^="${label}"], flt-semantics-host textarea[aria-label^="${label}"]`).first();
  await f.click({ timeout: 8000 }); await p.keyboard.press('Control+A'); await p.keyboard.press('Backspace');
  await p.keyboard.type(String(value)); await p.waitForTimeout(500);
};
const click = async (p, name, wait = 1300, nth = 0) => {
  await p.getByRole('button', { name, exact: true }).nth(nth).click({ timeout: 8000 }); await p.waitForTimeout(wait);
};
/** A chip / toggle by its exact label (its semantics role differs between Flutter versions). */
const chip = async (p, label, wait = 900) => {
  for (const role of ['button', 'checkbox', 'radio', 'tab', 'switch', 'option']) {
    const l = p.getByRole(role, { name: label, exact: true });
    if (await l.count()) { await l.first().click({ timeout: 8000 }); await p.waitForTimeout(wait); return; }
  }
  const t = p.locator(`flt-semantics-host [aria-label="${label}"], flt-semantics-host flt-semantics:text-is("${label}")`);
  if (await t.count()) { await t.first().click({ timeout: 8000, force: true }); await p.waitForTimeout(wait); return; }
  const roles = await p.evaluate(() => [...document.querySelectorAll('flt-semantics-host [role]')].map(e => e.getAttribute('role') + ':' +
    (e.getAttribute('aria-label') || e.textContent || '').slice(0, 20)).join(' | '));
  throw new Error(`chip ${label} not found; roles: ${roles.slice(0, 600)}`);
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
async function step(area, action, fn) {
  try { await fn(); } catch (e) {
    let f = ''; try { f = await shot(CUR, 'FAILED_step'); } catch (x) { /* */ }
    rec(area, action, 'no error', 'ERROR: ' + e.message.split('\n')[0], false, f);
  }
}

(async () => {
  // ── test data through the real API (Shini Supermarket of the demo profile) ──
  const AD = token('shini.admin', 'Admin-Pass-1');
  const CA = token('shini.cashier', 'Cashier-Pass-1');
  api('PUT', '/store/settings', AD, { taxRate: 0, cashRoundingMinor: 0 });
  const kettle = api('POST', '/products', AD, { name: 'FX Kettle', barcode: '7291110000611', category: 'groceries',
    sellingPrice: 200, quantity: 10, minStock: 1, supplierName: 'FX Supplier' }).json.productId;
  const pol = api('PUT', '/fx/policies/USD', AD, { acceptCash: true, mode: 'MANUAL_DAILY' });
  const rate = api('POST', '/fx/rates/manual', AD, { currency: 'USD', rate: '3.20', reason: 'E2E test fixture rate', confirmDeviation: true });
  const drawer = api('POST', '/drawers', AD, { name: 'FX Till' }).json.drawerId;
  const shift = api('POST', '/shifts', CA, { drawerId: drawer, openingCash: 500 }).json;
  rec('Setup', 'product 200.00, USD policy, manual rate 3.20 (test fixture), cashier shift with 500.00 ILS',
    'created', `${kettle}/${pol.status}/${rate.status}/${shift && shift.shiftId}`, !!(kettle && pol.status === 200 && rate.status === 200 && shift.shiftId));

  browser = await chromium.launch();
  let { ctx, p, st } = await newPage();
  await login(p, 'shini.cashier', 'Cashier-Pass-1');

  await step('1 Shift currency', 'the cashier adds USD (0 counted) to the open shift in the browser', async () => {
    await click(p, 'Add a currency', 1500);
    const f = await shot(p, 'cashier_add_currency');
    await click(p, 'Save', 1800);
    const r = row(`select currency, opening_minor from shift_currency_cash where shift_id = ${shift.shiftId}`);
    rec('1 Shift currency', 'USD in the shift, opening 0, audited', 'USD/0/1',
      `${r && r.join('/')}/${one("select count(*) from fx_audit where action = 'SHIFT_CURRENCY_INITIALIZED'")}`,
      r && r[0] === 'USD' && r[1] === 0 && one("select count(*) from fx_audit where action = 'SHIFT_CURRENCY_INITIALIZED'") === 1, f);
  });

  await step('2 USD sale', '200.00 ILS paid with 100.00 USD at 3.20: value 320.00 ILS, change 120.00 ILS', async () => {
    await tile(p, 'FX Kettle', 900);
    await click(p, 'Complete Sale', 1800);
    await chip(p, 'USD');
    await field(p, 'Amount received (USD)', '100');
    const t = await txt(p);
    const f = await shot(p, 'cashier_usd_payment');
    rec('2 USD sale', 'the dialog shows the rate, its source and the ILS value and change', '1 USD = 3.20 ILS, Manual rate, 320.00, 120.00',
      ['1 USD = 3.20 ILS', 'Manual rate', '320.00', '120.00'].map(x => t.includes(x)).join(','),
      ['1 USD = 3.20 ILS', 'Manual rate', '320.00', '120.00'].every(x => t.includes(x)), f);
    await click(p, 'Complete payment', 3000);
    const fx = row(`select f.currency, f.tendered_foreign_minor, f.ils_per_unit_ppm, f.converted_ils_minor, f.payable_ils_minor,
      f.change_ils_minor, p.amount, s.cash_currency from payment_fx f join payments p on p.sale_id = f.sale_id
      join sales s on s.sale_id = f.sale_id order by f.sale_id desc limit 1`);
    const rt = await txt(p);
    const f2 = await shot(p, 'receipt_usd');
    rec('2 USD sale', 'locked in the database: 100.00 USD x 3.20 = 320.00, due 200.00, change 120.00; revenue 200.00 ILS',
      'USD/10000/3200000/32000/20000/12000/200/USD', fx && fx.join('/'),
      fx && fx.join('/') === 'USD/10000/3200000/32000/20000/12000/200/USD', f2);
    rec('2 USD sale', 'the receipt shows the currency, amount, rate and ILS change', '100.00 USD, 1 USD = 3.20 ILS, 120.00',
      ['100.00 USD', '1 USD = 3.20 ILS', '120.00'].map(x => rt.includes(x)).join(','), ['100.00 USD', '1 USD = 3.20 ILS', '120.00'].every(x => rt.includes(x)));
    const body = st.sales[st.sales.length - 1].body;
    rec('2 USD sale', 'the request carried the currency, exact amount text and the rate shown', 'USD/100.00/' + rate.json.appliedRateId,
      `${body.cashCurrency}/${body.cashReceivedForeign}/${body.appliedRateId}`,
      body.cashCurrency === 'USD' && body.cashReceivedForeign === '100.00' && body.appliedRateId === rate.json.appliedRateId);
    await p.keyboard.press('Escape'); await p.waitForTimeout(1000);
  });

  await step('3 Unpayable change', 'a change ILS coins cannot pay is refused before sending (never rounded)', async () => {
    const r2 = api('POST', '/fx/rates/manual', AD, { currency: 'USD', rate: '3.2345', reason: 'E2E second test fixture rate', confirmDeviation: true });
    const before = one('select count(*) from payment_fx');
    await tile(p, 'FX Kettle', 900);
    await click(p, 'Complete Sale', 1800);
    await chip(p, 'USD');
    await field(p, 'Amount received (USD)', '100'); // 323.45 -> change 123.45, smallest coin 0.10
    const t = await txt(p);
    const f = await shot(p, 'cashier_change_not_payable');
    rec('3 Unpayable change', 'warning shown, nothing sent, nothing recorded', 'warning, 0 new rows',
      `${t.includes('cannot be paid with ILS coins')}, ${one('select count(*) from payment_fx') - before}`,
      r2.status === 200 && t.includes('cannot be paid with ILS coins') && one('select count(*) from payment_fx') === before, f);
    await click(p, 'Cancel', 1000);
    await p.keyboard.press('Escape'); await p.waitForTimeout(600);
  });

  await step('4 Close', 'the cashier closes the shift counting ILS (380.00) and USD (100.00)', async () => {
    await click(p, 'Close shift', 2000);
    await field(p, 'Counted cash', '380');
    await field(p, 'Counted USD', '100');
    const f = await shot(p, 'cashier_close_two_currencies');
    await click(p, 'Close the shift', 2500);
    const s = row(`select s.status, s.expected_cash_minor, s.counted_cash_minor, c.expected_minor, c.counted_minor, c.difference_minor
      from cash_shifts s join shift_currency_cash c on c.shift_id = s.shift_id where s.shift_id = ${shift.shiftId}`);
    rec('4 Close', 'closed; ILS expected 380.00 = counted; USD expected 100.00 = counted', 'CLOSED/38000/38000/10000/10000/0',
      s && s.join('/'), s && s.join('/') === 'CLOSED/38000/38000/10000/10000/0', f);
  });
  rec('Browser', 'no page errors / no 5xx (cashier)', '0 / 0', `${st.errors.length} / ${st.bad.length} ${st.errors.join(' | ').slice(0, 200)}`,
    st.errors.length === 0 && st.bad.length === 0);
  await ctx.close();

  ({ ctx, p, st } = await newPage());
  await login(p, 'shini.admin', 'Admin-Pass-1');
  await step('5 Store Admin', 'the foreign currency panel in Settings shows today\'s USD rate and the provider note', async () => {
    await click(p, 'Settings', 2500);
    await p.mouse.wheel(0, 3000); await p.waitForTimeout(1200);
    const t = await txt(p);
    const f = await shot(p, 'admin_fx_settings');
    rec('5 Store Admin', 'panel: Foreign currencies, USD rate 3.2345, provider stated', 'all present',
      ['Foreign currencies', '1 USD = 3.2345 ILS', 'Bank of Israel representative rates'].map(x => t.includes(x)).join(','),
      ['Foreign currencies', '1 USD = 3.2345 ILS', 'Bank of Israel representative rates'].every(x => t.includes(x)), f);
  });
  rec('Browser', 'no page errors / no 5xx (Store Admin)', '0 / 0', `${st.errors.length} / ${st.bad.length}`, st.errors.length === 0 && st.bad.length === 0);
  await ctx.close();
  await browser.close();

  const failed = RESULTS.filter(r => !r.pass).length;
  console.log(`FX UI PASS ${RESULTS.length - failed} FAIL ${failed}`);
  process.exit(failed ? 1 : 0);
})().catch(async e => { console.error(e); try { await browser.close(); } catch (x) { /* */ } process.exit(1); });
