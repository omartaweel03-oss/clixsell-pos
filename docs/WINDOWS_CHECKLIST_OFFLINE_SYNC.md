# Windows manual checklist — offline, sync, LAN, receipt, restore (M6.2)

**Status: PENDING — not performed.** No Windows computer was available to this run; every item below was tested
automatically on Linux only. A person must run this list on the target Windows PC before any release decision.
Use a disposable copy of the data, never the operational database.

Record for each item: date, Windows version, result (OK / problem), screenshot or note.

## A. Install and start
1. Java 17 installed; `java -version` shows 17+.
2. Start the store server from its folder; it creates / migrates `clixsell.db` with a verified backup
   (`clixsell-backup-before-v8-….db`) and logs "V8 sync outbox added".
3. `clixsell.db.server-lock` appears next to the database while the server runs.
4. Open the web app in Edge/Chrome; sign in as System Admin, Store Admin and Cashier.

## B. Offline selling (internet unplugged, store server running)
5. Complete cash, card and cheque sales; returns; open/close a shift. All succeed.
6. Settings → "Central synchronization" shows "Not set up" (never "Synchronized").
7. Unplug the store server's network cable entirely: the till on the same PC keeps working.

## C. Store server stopped
8. Stop the server: the app shows that the store server is unreachable; checkout is NOT possible (by design).
9. Start it again: the cart restored, the unsent checkout retried without a duplicate invoice (M1).

## D. Key file permissions (Windows ACL)
10. `java -jar clixsell-backend.jar sync-keygen C:\ClixSell\sync\store.key` creates the file and prints the
    fingerprint; running it again refuses to overwrite.
11. Restrict the file to the service account only (Properties → Security → Advanced → disable inheritance, remove
    other users). Note: the POSIX permission check does not apply on Windows; this step is the protection.
12. The key file is NOT inside the backup folder or the project folder.

## E. Central sync (only with a test central server, never a production one)
13. With a test central service and disposable PostgreSQL reachable on the LAN, configure
    `PUT /api/sync/config`; status becomes "Waiting to send" then "Synchronized".
14. Unplug the network during sending; status shows "Cannot reach the central server"; sales continue; plug in →
    "Synchronized", central counts match.

## F. Other devices on the LAN
15. Set `CLIXSELL_CORS_ORIGINS=http://<pc-ip>:8090`, build the web app with
    `--dart-define=API_BASE_URL=http://<pc-ip>:8080/api`, serve it, open it on a second device: works.
16. From an origin NOT listed: the browser refuses (CORS error).
17. Windows Firewall: ports allowed for the Private profile only.

## G. Receipt page and printing
18. After a sale, "Print receipt" opens the receipt page in the browser and the print dialog appears; prints on
    the installed printer (thermal or A4).
19. The QR / link opens on a phone on the same network; a modified link shows "Receipt not found".

## H. Backup download and restore (disposable copy only)
20. Settings → Backup → Download saves the file.
21. With the server RUNNING, `restore … --yes` refuses ("the store server is running").
22. With the server stopped: dry run, then `--yes`; `clixsell-before-restore-….db` exists; the app starts with the
    backup's data; synchronization shows off (new epoch).

## I. Arabic / RTL
23. Switch to Arabic: login ("اسم المستخدم أو البريد الإلكتروني"), Settings sync panel, receipt page — right to left.
