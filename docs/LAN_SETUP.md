# Using ClixSell from other devices on the store's network (LAN)

By default the store server accepts browser requests only from this computer (`localhost`, `127.0.0.1`).
To let another till or tablet on the same network use the web app:

1. Build the web app for that address of the store server, e.g.

   ```bash
   flutter build web --dart-define=API_BASE_URL=http://192.168.1.10:8080/api
   ```

   and serve it from the store server computer (for example on port 8090).
2. Allow exactly that web address as an origin (comma-separated; restart the server after changing it):

   ```
   clixsell.cors.allowed-origins=http://192.168.1.10:8090
   ```

   or the environment variable `CLIXSELL_CORS_ORIGINS`.
3. Allow port 8080 (and the web port) in the computer's firewall for the **private** network only.

Rules (checked at start; a wrong value stops the server with the reason): exact origins only — scheme, host and
optional port; no `*`, paths, queries, user names or `null`; at most 20. Use `https` origins when the store has
certificates. The server never needs to be reachable from the internet for this.
