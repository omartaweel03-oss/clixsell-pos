// Calendar helpers for the browser scenarios (no clock of their own): the month the backend reports and the
// month before it, with the names the Flutter month selector shows (guardian_widgets.dart _monthName).
// e2e_dates_selftest.py checks them on fixed dates (1 January, 1 March of a leap year, ...).
const MONTHS_EN = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September',
  'October', 'November', 'December'];

// isoDay: 'YYYY-MM-DD' (e.g. the dashboard's "to" = the backend's today)
function monthNav(isoDay) {
  const [y, m] = isoDay.split('-').map(Number);
  const prev = m === 1 ? { year: y - 1, month: 12 } : { year: y, month: m - 1 };
  return {
    current: { year: y, month: m, name: MONTHS_EN[m - 1] },
    previous: { year: prev.year, month: prev.month, name: MONTHS_EN[prev.month - 1] },
    yearChanges: prev.year !== y,
  };
}

// true unless isoDay is the 1st (then yesterday belongs to the previous month)
function yesterdayInMonth(isoDay) {
  return Number(isoDay.split('-')[2]) > 1;
}

// Simulated date runs (run.sh CLIXSELL_E2E_FAKETIME): libfaketime fakes the clock of Node and the backend, but the
// Flutter app does not load in a Chromium started under libfaketime. So the browser is started WITHOUT it and
// gets the same simulated time from Playwright's clock instead. Without a simulated date both do nothing.
function browserLaunchEnv() {
  if (!process.env.FAKETIME) return undefined;
  const env = { ...process.env }; delete env.LD_PRELOAD; delete env.FAKETIME; delete env.FAKETIME_DONT_FAKE_MONOTONIC;
  return env;
}
// Only Date is shifted, by the same offset libfaketime gives Node and the backend (FAKETIME="+seconds" or "-seconds", see run.sh):
// Playwright's page clock (install / setFixedTime) also takes over the page's timers, which made Flutter dialogs and
// navigations time out on 2027-01-01. setTimeout, requestAnimationFrame and performance.now stay real.
async function syncBrowserClock(context) {
  const f = process.env.FAKETIME;
  if (!f) return;
  const m = /^([+-]\d+)$/.exec(f.trim());
  if (!m) throw new Error(`FAKETIME must be the "+seconds" / "-seconds" offset run.sh sets, got ${f}`);
  await context.addInitScript(offsetMs => {
    const Real = Date;
    class Shifted extends Real {
      constructor(...a) { if (a.length === 0) super(Real.now() + offsetMs); else super(...a); }
      static now() { return Real.now() + offsetMs; }
    }
    globalThis.Date = Shifted;
  }, Number(m[1]) * 1000);
}

module.exports = { MONTHS_EN, monthNav, yesterdayInMonth, browserLaunchEnv, syncBrowserClock };
