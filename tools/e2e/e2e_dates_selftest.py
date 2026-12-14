"""Deterministic check of the calendar rules the Guardian scenarios rely on (no backend, no clock).

    python3 tools/e2e/e2e_dates_selftest.py

For EVERY day from 1 January 2026 to 31 December 2029 (so every 1st of a month, every month end,
December -> January and 29 February 2028) it rebuilds the dates guardian_scenario.py chooses and checks:
  * 6 history days are always inserted (none skipped on the 1st .. 6th);
  * "yesterday" is looked up in its own month (last month on the 1st);
  * the zero-sales day (U1) never gets a completed sale from the other inserted rows;
  * the G8b rows: Juice Box reaches 3 returns in 7 days in THIS month, Jam Jar in LAST month;
  * no inserted row is dated in the future, whatever time the run starts (00:00:30, 08:30, 23:59);
  * the browser helper (e2e_dates.js) names the same current / previous month (Node.js).
Exit code 0 = all good.
"""
import datetime as dt, json, os, subprocess, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import e2e_dates as ED  # noqa: E402

fails = []
checked = 0


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        fails.append(what)


def scenario_dates(today):
    """The same choices as guardian_scenario.py, without the database."""
    yesterday = today - dt.timedelta(days=1)
    history = ED.history_days(today)
    zero_day = today - dt.timedelta(days=8)
    first, lme = ED.month_start(today), ED.previous_month_end(today)
    old_sale_day = lme - dt.timedelta(days=5 if lme - dt.timedelta(days=5) != zero_day else 6)
    juice = [lme - dt.timedelta(days=1), lme, first]
    jam = [lme - dt.timedelta(days=2), lme - dt.timedelta(days=1), lme, first]
    return yesterday, history, zero_day, first, lme, old_sale_day, juice, jam


def third_return_in_7_days(days):
    ts = sorted(days)
    for j in range(len(ts)):
        if sum(1 for t in ts[:j + 1] if t > ts[j] - dt.timedelta(days=7)) >= 3:
            return ts[j]
    return None


day = dt.date(2026, 1, 1)
nav_inputs = []
while day <= dt.date(2029, 12, 31):
    y, hist, zero, first, lme, old_day, juice, jam = scenario_dates(day)
    tag = day.isoformat()
    check(len(hist) == 6 and hist[0] == y and all(hist[i] - hist[i + 1] == dt.timedelta(days=1) for i in range(5)), f'{tag}: 6 consecutive history days')
    check(ED.same_month(y, day) == (day.day != 1), f'{tag}: yesterday is last month exactly on the 1st')
    check(zero not in hist and zero != old_day, f'{tag}: the zero-sales day gets no completed sale')
    check(old_day < min(jam + juice), f'{tag}: the products are sold before they are returned')
    check(old_day != y, f'{tag}: yesterday gets no extra completed sale')
    jr, mr = third_return_in_7_days(juice), third_return_in_7_days(jam)
    check(jr is not None and ED.same_month(jr, day), f'{tag}: Juice Box reaches 3 returns this month')
    check(mr is not None and ED.same_month(mr, lme) and not ED.same_month(mr, day), f'{tag}: Jam Jar reaches 3 returns last month')
    s, e = ED.month_bounds(day)
    check(s == first.isoformat() + 'T00:00:00' and e == ED.next_month_start(day).isoformat() + 'T00:00:00' and ED.next_month_start(day) > day,
          f'{tag}: month bounds')
    check(ED.next_month_start(lme) == first and (first - lme).days == 1, f'{tag}: last month ends the day before the 1st')
    for hh, mm, ss in ((0, 0, 30), (8, 30, 0), (23, 59, 59)):
        now = dt.datetime.combine(day, dt.time(hh, mm, ss))
        for d in juice + jam:
            at = ED.not_after(dt.datetime.combine(d, dt.time(9, 0)), now)
            check(at < now and at.date() == d, f'{tag} {hh:02}:{mm:02}: return row on {d} not in the future and on its own day')
    if day.day in (1, 2, 28, 29, 30, 31):
        nav_inputs.append(day.isoformat())
    day += dt.timedelta(days=1)

# fixed spot checks (readable failures)
check(ED.previous_month_end(dt.date(2027, 1, 1)) == dt.date(2026, 12, 31), 'Jan 1 -> Dec 31 of the year before')
check(ED.previous_month_end(dt.date(2028, 3, 1)) == dt.date(2028, 2, 29), 'Mar 1 2028 -> Feb 29 (leap year)')
check(ED.previous_month_end(dt.date(2027, 3, 1)) == dt.date(2027, 2, 28), 'Mar 1 2027 -> Feb 28')
check(ED.next_month_start(dt.date(2028, 2, 29)) == dt.date(2028, 3, 1), 'Feb 29 2028 -> Mar 1')
check(ED.next_month_start(dt.date(2026, 12, 31)) == dt.date(2027, 1, 1), 'Dec 31 -> Jan 1')
check(ED.month_label(dt.date(2026, 12, 14)) == 'December 2026', 'month label')

# the browser helper, same dates
js = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'e2e_dates.js')
code = ("const {monthNav,yesterdayInMonth}=require(process.argv[1]);const out={};"
        "for(const d of JSON.parse(process.argv[2])) out[d]={...monthNav(d),yIn:yesterdayInMonth(d)}; console.log(JSON.stringify(out));")
try:
    res = json.loads(subprocess.run(['node', '-e', code, js, json.dumps(nav_inputs)], capture_output=True, text=True, check=True).stdout)
    for iso, nav in res.items():
        d = dt.date.fromisoformat(iso); prev = ED.previous_month_end(d)
        check(nav['current'] == {'year': d.year, 'month': d.month, 'name': ED.MONTHS_EN[d.month - 1]}, f'{iso}: JS current month')
        check(nav['previous'] == {'year': prev.year, 'month': prev.month, 'name': ED.MONTHS_EN[prev.month - 1]}, f'{iso}: JS previous month')
        check(nav['yearChanges'] == (d.month == 1), f'{iso}: JS year changes only in January')
        check(nav['yIn'] == ED.same_month(d - dt.timedelta(days=1), d), f'{iso}: JS yesterdayInMonth = Python same_month')
except FileNotFoundError:
    fails.append('node not found: the browser helper was NOT checked')

print(f'E2E DATES SELFTEST PASS {checked - len(fails)} FAIL {len(fails)}')
for f in fails[:30]:
    print('  FAILED:', f)
sys.exit(1 if fails else 0)
