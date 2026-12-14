"""Calendar helpers for the end-to-end scenarios (no I/O, no clock of their own).

Every function takes "today" / "now" from the caller, so the same scenario gives the same data on any
day of the year: the 1st of a month, the last day of a month, December -> January and 29 February.
e2e_dates_selftest.py checks them on fixed dates.
"""
import datetime as dt

MONTHS_EN = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September',
             'October', 'November', 'December']


def month_start(d: dt.date) -> dt.date:
    return d.replace(day=1)


def next_month_start(d: dt.date) -> dt.date:
    return (d.replace(day=28) + dt.timedelta(days=4)).replace(day=1)


def previous_month_end(d: dt.date) -> dt.date:
    """Last day of the month before the month of d (31 December for any day of January)."""
    return month_start(d) - dt.timedelta(days=1)


def same_month(a: dt.date, b: dt.date) -> bool:
    return (a.year, a.month) == (b.year, b.month)


def month_bounds(d: dt.date):
    """[first day 00:00, first day of the next month 00:00) of the month of d, as ISO strings."""
    return month_start(d).isoformat() + 'T00:00:00', next_month_start(d).isoformat() + 'T00:00:00'


def history_days(today: dt.date, n: int = 6):
    """The n days before today, newest first. They are always inserted, even when some of them belong to the
    previous month (on the 1st all of them do): the checks then read that month through ?year=&month=."""
    return [today - dt.timedelta(days=k) for k in range(1, n + 1)]


def not_after(at: dt.datetime, now: dt.datetime) -> dt.datetime:
    """A history row is never dated in the future (e.g. 09:00 on the 1st when the run starts at 08:30)."""
    limit = now.replace(microsecond=0) - dt.timedelta(seconds=1)
    if at <= limit:
        return at
    return max(limit, dt.datetime.combine(at.date(), dt.time(0, 0)))  # never moved to the day before


def month_label(d: dt.date) -> str:
    return f'{MONTHS_EN[d.month - 1]} {d.year}'


def day_label(d: dt.date) -> str:
    return f'{MONTHS_EN[d.month - 1][:3]} {d.day}'
