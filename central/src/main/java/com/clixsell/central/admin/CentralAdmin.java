package com.clixsell.central.admin;

import com.clixsell.central.db.SchemaMigrator;
import com.clixsell.central.security.Signatures;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.DriverManagerDataSource;

import java.io.PrintStream;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Central administration (one command per run, database from CLIXSELL_PG_URL / _USER / _PASSWORD):
 * <pre>
 *   register-installation --installation &lt;32 hex&gt; --name &lt;text&gt; [--epoch &lt;n&gt;]
 *   add-store             --installation &lt;id&gt; --store-id &lt;n&gt; --name &lt;text&gt;
 *   add-key               --installation &lt;id&gt; --key-id &lt;id&gt; --public-key &lt;base64&gt; [--rotating]
 *   revoke-key            --installation &lt;id&gt; --key-id &lt;id&gt;
 *   revoke-installation   --installation &lt;id&gt;
 *   status                --installation &lt;id&gt;
 * </pre>
 * Only public keys are ever handled here; their SHA-256 fingerprint is printed to compare with the one the store
 * server printed (by phone or in person) before the key is trusted.
 */
public final class CentralAdmin {

    private CentralAdmin() {
    }

    public static int run(String[] args, PrintStream out, PrintStream err) {
        String url = System.getenv("CLIXSELL_PG_URL");
        if (url == null) {
            err.println("CLIXSELL_PG_URL, CLIXSELL_PG_USER and CLIXSELL_PG_PASSWORD must be set");
            return 2;
        }
        DriverManagerDataSource ds = new DriverManagerDataSource(url, System.getenv("CLIXSELL_PG_USER"), System.getenv("CLIXSELL_PG_PASSWORD"));
        return run(ds, args, out, err);
    }

    public static int run(javax.sql.DataSource ds, String[] args, PrintStream out, PrintStream err) {
        if (args.length == 0) {
            err.println("usage: admin <register-installation|add-store|add-key|revoke-key|revoke-installation|status> [options]");
            return 2;
        }
        Map<String, String> o = new HashMap<>();
        for (int i = 1; i < args.length; i++) {
            if (!args[i].startsWith("--")) {
                err.println("unexpected argument: " + args[i]);
                return 2;
            }
            boolean flag = i + 1 >= args.length || args[i + 1].startsWith("--");
            o.put(args[i].substring(2), flag ? "true" : args[++i]);
        }
        try {
            SchemaMigrator.migrate(ds);
            JdbcTemplate db = new JdbcTemplate(ds);
            String inst = need(o, "installation");
            switch (args[0]) {
                case "register-installation" -> {
                    db.update("INSERT INTO installations (installation_id, name, epoch) VALUES (?, ?, ?)", inst, need(o, "name"),
                            Integer.parseInt(o.getOrDefault("epoch", "1")));
                    out.println("registered installation " + inst);
                }
                case "add-store" -> {
                    db.update("INSERT INTO installation_stores (installation_id, store_id, store_name) VALUES (?, ?, ?)", inst,
                            Long.parseLong(need(o, "store-id")), need(o, "name"));
                    out.println("store " + o.get("store-id") + " may now send through installation " + inst);
                }
                case "add-key" -> {
                    String pub = need(o, "public-key");
                    Signatures.publicKey(pub); // must be a valid Ed25519 public key
                    String fp = Signatures.fingerprint(pub);
                    db.update("INSERT INTO installation_keys (installation_id, key_id, public_key, fingerprint, status) VALUES (?, ?, ?, ?, ?)",
                            inst, need(o, "key-id"), pub, fp, o.containsKey("rotating") ? "ROTATING" : "ACTIVE");
                    out.println("key " + o.get("key-id") + " added (" + (o.containsKey("rotating") ? "ROTATING" : "ACTIVE")
                            + "), fingerprint " + fp + " — compare it with the store server's before use");
                }
                case "revoke-key" -> {
                    int n = db.update("UPDATE installation_keys SET status = 'REVOKED', revoked_at = now() WHERE installation_id = ? "
                            + "AND key_id = ? AND status <> 'REVOKED'", inst, need(o, "key-id"));
                    if (n == 0) throw new IllegalArgumentException("no such usable key");
                    out.println("key " + o.get("key-id") + " revoked");
                }
                case "revoke-installation" -> {
                    db.update("UPDATE installation_keys SET status = 'REVOKED', revoked_at = now() WHERE installation_id = ? "
                            + "AND status <> 'REVOKED'", inst);
                    int n = db.update("UPDATE installations SET status = 'REVOKED', revoked_at = now() WHERE installation_id = ?", inst);
                    if (n == 0) throw new IllegalArgumentException("no such installation");
                    out.println("installation " + inst + " and all its keys revoked");
                }
                case "status" -> {
                    Map<String, Object> i = db.queryForMap("SELECT name, status, epoch, last_applied_outbox_id, blocked_outbox_id, "
                            + "blocked_code, blocked_detail, blocked_at, last_request_at FROM installations WHERE installation_id = ?", inst);
                    out.println("installation " + inst + " (" + i.get("name") + ") status=" + i.get("status") + " epoch=" + i.get("epoch"));
                    out.println("last applied outbox id: " + i.get("last_applied_outbox_id") + "; last request: " + i.get("last_request_at"));
                    out.println(i.get("blocked_code") == null ? "not blocked" : "BLOCKED at outbox " + i.get("blocked_outbox_id") + ": "
                            + i.get("blocked_code") + " — " + i.get("blocked_detail") + " (since " + i.get("blocked_at") + ")");
                    for (Map<String, Object> s : db.queryForList("SELECT s.store_id, s.store_name, "
                            + "(SELECT COUNT(*) FROM ingested_events e WHERE e.installation_id = s.installation_id AND e.store_id = s.store_id) AS events "
                            + "FROM installation_stores s WHERE s.installation_id = ? ORDER BY s.store_id", inst)) {
                        out.println("  store " + s.get("store_id") + " " + s.get("store_name") + ": " + s.get("events") + " events");
                    }
                    List<Map<String, Object>> keys = db.queryForList("SELECT key_id, status, fingerprint FROM installation_keys "
                            + "WHERE installation_id = ? ORDER BY created_at", inst);
                    for (Map<String, Object> k : keys) out.println("  key " + k.get("key_id") + " " + k.get("status") + " " + k.get("fingerprint"));
                    out.println("quarantined for review: " + db.queryForObject("SELECT COUNT(*) FROM quarantined_events WHERE installation_id = ?",
                            Long.class, inst));
                }
                default -> {
                    err.println("unknown command " + args[0]);
                    return 2;
                }
            }
            return 0;
        } catch (Exception e) {
            err.println("refused: " + e.getMessage());
            return 1;
        }
    }

    private static String need(Map<String, String> o, String k) {
        String v = o.get(k);
        if (v == null || v.equals("true")) throw new IllegalArgumentException("--" + k + " is required");
        return v;
    }
}
