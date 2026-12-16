# ClixSell Android companion (graduation build)

The Android app is a **companion** to the desktop POS, not a second POS. A Store Admin or Cashier signs in
on the phone, scans product barcodes, and sends the confirmed product to the **current invoice of a desktop
POS** that they paired with a QR code. The desktop applies its normal POS rules (stock, packages, prices
loaded from the server). The phone never sees costs and never decides a price.

## Screens

| Screen | What it does |
| --- | --- |
| Server connection | Enter the store server address (for example `http://192.168.1.20:8080`). **Test** checks `/api/health` and says ready, still starting, unreachable or "not a ClixSell server". |
| Login | Store Admin or Cashier. System Admin is refused (no store). The password is never stored. The session token stays in memory only, so closing the app signs out. |
| Home | Server status banner, desktop link status, and actions: **Scan barcode**, **Connect to desktop POS**, **Settings**. **Identify by photo** (enabled only when the store server reports it READY; otherwise the reason is shown). **My product requests** is shown as *not available yet* (no fake screens). |
| Scan barcode | Camera (ML Kit, on the phone) for EAN-13, EAN-8, UPC-A, UPC-E and Code 128, flash, duplicate guard (2 s), manual entry. A desktop pairing QR code is never looked up as a product. |
| Confirm product | Name, barcode, price and stock (no cost). Quantity 1..min(stock, 99). **Send to desktop invoice** shows the result: added, refused (stock, invoice changed, desktop busy in payment), unconfirmed, or connection lost. |
| Connect to desktop POS | Scans the QR code shown by the desktop (**POS → phone icon → Connect mobile device**). |
| Settings | Language (English / العربية, RTL), change server, disconnect from desktop, log out. |

## Pairing and transfer security

* The desktop asks the server for a pairing; the QR holds `CLIXSELL-PAIR:1:<id>:<secret>` (two 128-bit random
  values). **No token is in the QR.** It is valid for 120 seconds, single use, and locks after 5 wrong secrets.
* Pairing works only for the **same user account in the same store** as the desktop (cross-account pairing is
  designed but switched off: `PosLinkService.ALLOW_OTHER_ACCOUNT = false`). Different stores are always refused.
* The link is bound to both login sessions. Logging out on either side, a session expiring, **Disconnect** on
  either side, or a server restart ends it.
* Every transfer carries the desktop **invoice id** (`cart-<uuid>`) that the phone saw. The server and the desktop
  both check it. If the invoice changed (sale completed, new invoice, suspended, cancelled) the item is refused
  as *invoice changed* and is **never moved to another invoice**. Nothing is added while the payment dialog is
  open, while a sale is being completed, suspended or cleared.
* `clientItemId` makes a resend safe (the desktop adds an item once per id). Delivery is at-least-once with
  de-duplication; it is **not** claimed to be exactly-once. If the phone cannot confirm the result it says
  *unconfirmed* and the cashier checks the desktop screen.
* All state is in memory with fixed limits (500 links, 4 open per user, 10 queued items per link). No database
  table and no migration were added.

## Builds

| Build | How | Network |
| --- | --- | --- |
| **DEMO (test)** | `flutter build apk --release --android-project-arg=clixsellDemo=true --dart-define=CLIXSELL_DEMO=true` | App id `com.clixsell.clixsell_pos.demo`, label **ClixSell DEMO**, a DEMO badge in the app. Plain HTTP is accepted only to private-network addresses (10.x, 172.16–31.x, 192.168.x) and localhost. |
| Production configuration | `flutter build apk --release` | HTTPS only (`cleartextTrafficPermitted="false"`); the app also refuses `http://` addresses. Needs a server with a TLS certificate, which this project does not ship. |

* **Signing:** TEST SIGNING ONLY. Release builds are signed with the Android debug key. There is no production
  key in this project and the APK is not for Google Play or any store.
* **Android versions:** Android 7.0 (API 24) or newer; built against API 36.
* **Permissions:** `INTERNET`, `CAMERA` (asked when the scanner opens), `ACCESS_NETWORK_STATE` (from the scanner
  library). `android:allowBackup="false"`.
* **CI:** `.github/workflows/android-apk.yml` runs analyze, all Flutter tests, builds both configurations, checks
  the manifest, permissions, network config, signing certificate and that no secrets are packed, and uploads the
  DEMO APK as a workflow artifact (30 days). It never creates a GitHub Release.

## Network notes for the owner

The phone and the server computer must be on the same Wi-Fi/LAN. The desktop pairing dialog lists the server's
LAN addresses. If the phone cannot reach the server, the Windows firewall on the server computer may be blocking
the port; ClixSell does not change firewall, router or network settings.

## Photo identification

Implemented on branch `feature/graduation-gemini-identification`; see [AI_IDENTIFICATION.md](AI_IDENTIFICATION.md).
The phone holds no AI key and calls no AI service: it sends a resized photo, with EXIF and GPS removed,
to the store server (`POST /api/ai/identify`). The server owns the key, asks Gemini and returns up to 5
real products of the store. The cashier chooses one, and the normal confirmation screen and desktop
transfer follow. Without a key on the server, the action explains why it is unavailable, and
everything else works. Verified with automated tests and a provider test double only. **No live
Gemini test and no physical-device photo test have been done yet.**

## Physical-device results (owner-reported)

Reported by the project owner after a manual test with the DEMO APK from CI (commit `03d38cc`) on a
Samsung Galaxy A13 (SM-A137F), a real Windows installation of the ClixSell store server and desktop POS, on a
private LAN, with disposable demo stores and accounts:

| # | Check | Result |
| --- | --- | --- |
| 1 | APK installation | PASS |
| 2 | App launch | PASS |
| 3 | LAN server connection | PASS (after the owner added a restricted temporary Windows Firewall rule himself) |
| 4 | Cashier sign-in | PASS |
| 5 | Desktop POS QR pairing | PASS |
| 6 | Camera start | PASS |
| 7 | Manual barcode lookup | PASS |
| 8 | Camera barcode scan (EAN-13 shown on a computer screen) | PASS |
| 9 | Correct product found by barcode | PASS |
| 10 | Product name and price match | PASS |
| 11 | Product sent to the desktop invoice | PASS |
| 12 | Quantity above 1 sent | PASS |
| 13 | Cash test sale completed | PASS |
| 14 | Receipt and total checked | PASS |

Test product: "Shower Gel 500ml", EAN-13 `2009100000505`, 9.90 ILS. Other checks in the phone test guide
(expiry, payment lock, stale invoice, disconnect, server restart, Arabic) have not been reported yet.
Observation: the cashier's name in the home greeting was cut off on this phone; fixed by letting the greeting
wrap to two lines (the DEMO badge moved to the app bar).
