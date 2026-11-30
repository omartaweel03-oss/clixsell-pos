# Foreign cash rates — operating and activation guide (V10)

ILS is the accounting currency. USD, EUR and JOD may be accepted as **cash** for a whole invoice; change is always
ILS. Every rate used at a checkout is copied into the sale (`payment_fx`) and never changes afterwards.

## 1. Where a store's daily rate comes from

Per store and currency (Settings → Foreign currencies, Store Admin only):

| Policy mode | Today's rate | Who it is attributed to |
|---|---|---|
| `MANUAL_DAILY` | entered by the Store Admin with a reason | that Store Admin |
| `PUBLISHED_MINUS_MARGIN` | newest **published** Bank of Israel representative rate not older than *max rate age* (default 4 calendar days), minus the store margin (default 0%), rounded down to 6 decimals | the system (`SYSTEM:fx-daily-rate`), no person |

A manual rate more than *max manual deviation* (default 5%) away from the latest published reference, or above it,
needs an explicit confirmation. Every change is in `fx_audit` and visible in the rate history.

## 2. Activating automatic fetching (management decision)

Automatic fetching is **off by default**: it makes the store server contact `https://edge.boi.gov.il` over the
internet. Nothing else changes when it is off.

1. Make sure the store server can reach `edge.boi.gov.il` over HTTPS (normal certificate validation; if the site
   uses an outbound proxy, set the JVM proxy properties `https.proxyHost` / `https.proxyPort`).
2. Start the store server with:

   ```
   --clixsell.fx.provider.enabled=true
   ```

   Optional: `--clixsell.fx.provider.interval-ms=3600000` (hourly, default), `--clixsell.fx.provider.lookback-days=10`
   (days fetched each time; corrections inside this window are picked up), `--clixsell.fx.provider.initial-delay-ms=60000`.
   The schedule runs inside the server's scheduler (it is on unless `clixsell.sync.scheduler=false`).
3. Check: System Admin → `GET /api/admin/fx/provider` shows `scheduleEnabled: true`; `POST /api/admin/fx/provider/fetch`
   fetches immediately and reports, per currency, the number of observations and the latest date (or the error).
4. Each store then chooses `PUBLISHED_MINUS_MARGIN` and its margin for each currency it accepts.

To deactivate: remove the option (or set it to `false`) and restart. Recorded rates stay.

## 3. What happens when the provider is unavailable

* **ILS sales never depend on it.** Checkout in ILS does not read rates at all.
* A failed fetch (network, HTTP error, unexpected format) records **nothing**, keeps every recorded rate, and is
  logged (`Bank of Israel rates for USD not fetched (...)`). The next scheduled run tries again.
* Rates already recorded keep serving `PUBLISHED_MINUS_MARGIN` until they are older than *max rate age*. The Bank
  publishes on working days only, so Friday's rate serves Saturday to Tuesday with the default of 4 days.
* After that, or before any rate was ever fetched, today's rate is **unavailable**
  (`PUBLISHED_RATE_TOO_OLD` / `NO_PUBLISHED_RATE`) and the POS offers ILS only for that currency, until the Store
  Admin enters a manual rate or switches the currency to `MANUAL_DAILY`.
* An answer that does not match the verified format (header, series, ILS per 1 unit, dates, values) is refused
  entirely — nothing is guessed.

## 4. Official corrections

A changed value for an already recorded publication date is stored as a new **revision**; any automatic store rate
built on the previous revision is withdrawn by the system (`SOURCE_REVISED`) and generated again from the correction.
Sales already completed keep the rate they were made with.
