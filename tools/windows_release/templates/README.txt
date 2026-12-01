ClixSell POS - configuration TEMPLATES (release staging, P-A2.1)

These files contain no passwords, keys or store data. The future installer (P-A2.4) copies the right
one to C:\ProgramData\ClixSell\config\clixsell-client.json and fills in the values. Never put a
password in these files: the app refuses CLIXSELL_ADMIN_PASSWORD / CLIXSELL_DB_CREATE / CLIXSELL_DB_PATH.

clixsell-client.store-server.json
  The store's main computer. "autoStart": false because in the commercial layout the server runs as
  a Windows service (P-A2.2); the app only connects to it and never starts or stops it.

clixsell-client.cashier.json
  A cashier computer. Replace MAIN-COMPUTER-ADDRESS with the main computer's network address
  (for example 192.168.1.20). Until it is replaced, the app shows "Cannot reach the store's main
  computer" with that placeholder address.

Store data (database, backups, receipt-link key, sync key, logs) never lives in the release folder:
it belongs in C:\ProgramData\ClixSell\ (see docs/WINDOWS_RELEASE_PA21.md).
