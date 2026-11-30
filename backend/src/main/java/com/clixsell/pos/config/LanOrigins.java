package com.clixsell.pos.config;

import java.net.URI;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;

/**
 * clixsell.cors.allowed-origins (approval A8): extra browser origins allowed to call the API — the other
 * devices of the store's own network, e.g. {@code http://192.168.1.20:8090}. Restrictive on purpose: exact
 * origins only (scheme, host, optional port); no wildcards, paths, queries, user names or "null"; at most 20.
 * Anything else stops the server at start with the reason, instead of silently allowing more than intended.
 * localhost and 127.0.0.1 (any port) stay allowed as before.
 */
public final class LanOrigins {

    public static final int MAX = 20;

    private LanOrigins() {
    }

    public static List<String> parse(String value) {
        List<String> out = new ArrayList<>();
        if (value == null || value.isBlank()) return out;
        LinkedHashSet<String> seen = new LinkedHashSet<>();
        for (String raw : value.split(",")) {
            String o = raw.trim();
            if (o.isEmpty()) continue;
            if (o.endsWith("/")) o = o.substring(0, o.length() - 1);
            String why = problem(o);
            if (why != null) {
                throw new IllegalStateException("clixsell.cors.allowed-origins: '" + raw.trim() + "' is not allowed: " + why
                        + ". Use exact origins such as http://192.168.1.20:8090, separated by commas.");
            }
            seen.add(o.toLowerCase(Locale.ROOT));
        }
        if (seen.size() > MAX) throw new IllegalStateException("clixsell.cors.allowed-origins: at most " + MAX + " origins");
        out.addAll(seen);
        return out;
    }

    private static String problem(String o) {
        if (o.contains("*")) return "wildcards are not accepted";
        if (o.equalsIgnoreCase("null")) return "the 'null' origin is not accepted";
        URI u;
        try {
            u = new URI(o);
        } catch (Exception e) {
            return "not a valid origin";
        }
        String scheme = u.getScheme() == null ? "" : u.getScheme().toLowerCase(Locale.ROOT);
        if (!scheme.equals("http") && !scheme.equals("https")) return "only http or https";
        if (u.getHost() == null || u.getHost().isBlank()) return "a host is required";
        if (u.getRawUserInfo() != null) return "user names are not accepted";
        if (u.getRawPath() != null && !u.getRawPath().isEmpty()) return "an origin has no path";
        if (u.getRawQuery() != null || u.getRawFragment() != null) return "an origin has no query or fragment";
        if (u.getPort() == 0 || u.getPort() > 65535) return "invalid port";
        return null;
    }
}
