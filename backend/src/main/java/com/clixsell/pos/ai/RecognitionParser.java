package com.clixsell.pos.ai;

import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

import java.util.ArrayList;
import java.util.Iterator;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * Checks the model's JSON answer before anything uses it. Unknown fields are ignored (never trusted), text is
 * cut to fixed lengths and stripped of control and bidi-override characters, numbers are range-checked, a
 * barcode must be 8-14 digits, and enums fall back to safe values. Text that came from the package (which
 * could say anything, e.g. "ignore previous instructions") is only ever data for the product search.
 */
public final class RecognitionParser {

    static final Set<String> UNITS = Set.of("ml", "l", "g", "kg", "pcs");
    static final Set<String> CERTAINTY = Set.of("HIGH", "MEDIUM", "LOW");
    private static final Map<String, String> UNIT_ALIASES = Map.of("L", "l", "liter", "l", "litre", "l", "gram", "g",
            "grams", "g", "kilogram", "kg", "pieces", "pcs", "piece", "pcs");
    private static final JsonMapper JSON = JsonMapper.builder().build();

    private RecognitionParser() {
    }

    /** @throws IllegalArgumentException when the text is not a JSON object of the expected shape */
    public static Recognition parse(String text) {
        if (text == null || text.isBlank() || text.length() > 20_000) throw new IllegalArgumentException("empty");
        String t = text.trim();
        // some models wrap JSON in a ``` block even in JSON mode
        if (t.startsWith("```")) {
            int a = t.indexOf('{'), b = t.lastIndexOf('}');
            if (a < 0 || b <= a) throw new IllegalArgumentException("no object");
            t = t.substring(a, b + 1);
        }
        JsonNode n;
        try {
            n = JSON.readTree(t);
        } catch (RuntimeException e) {
            throw new IllegalArgumentException("not JSON");
        }
        if (n == null || !n.isObject()) throw new IllegalArgumentException("not an object");
        JsonNode isProduct = n.get("isProduct");
        if (isProduct == null || !isProduct.isBoolean()) throw new IllegalArgumentException("isProduct missing");

        Double size = null;
        JsonNode sv = n.get("sizeValue");
        if (sv != null && sv.isNumber()) {
            double d = sv.asDouble();
            if (d > 0 && d <= 100_000 && Double.isFinite(d)) size = d;
        }
        String unit = unit(text(n, "sizeUnit", 12));
        if (unit == null) size = null;
        if (size == null) unit = null;

        String barcode = text(n, "barcodeDigits", 20);
        if (barcode != null) {
            barcode = barcode.replaceAll("[\\s-]", "");
            if (!barcode.matches("\\d{8,14}")) barcode = null;
        }
        String certainty = text(n, "certainty", 10);
        certainty = certainty == null ? "LOW" : certainty.toUpperCase(Locale.ROOT);
        if (!CERTAINTY.contains(certainty)) certainty = "LOW";

        List<String> other = new ArrayList<>();
        JsonNode ot = n.get("otherText");
        if (ot != null && ot.isArray()) {
            Iterator<JsonNode> it = ot.iterator();
            while (it.hasNext() && other.size() < 8) {
                JsonNode x = it.next();
                if (x != null && x.isString()) {
                    String c = clean(x.asString(), 60);
                    if (c != null) other.add(c);
                }
            }
        }
        return new Recognition(isProduct.asBoolean(), text(n, "productName", 120), text(n, "productNameEn", 120),
                text(n, "brand", 60), text(n, "category", 40), size, unit, text(n, "flavor", 60), barcode,
                text(n, "packaging", 40), List.copyOf(other), certainty);
    }

    private static String unit(String u) {
        if (u == null) return null;
        String a = UNIT_ALIASES.getOrDefault(u, u.toLowerCase(Locale.ROOT));
        return UNITS.contains(a) ? a : null;
    }

    private static String text(JsonNode n, String field, int max) {
        JsonNode v = n.get(field);
        if (v == null || !v.isString()) return null;
        return clean(v.asString(), max);
    }

    /** Removes control, zero-width and bidi-override characters, collapses spaces and cuts to {@code max}. */
    public static String clean(String s, int max) {
        if (s == null) return null;
        StringBuilder b = new StringBuilder(Math.min(s.length(), max + 8));
        for (int i = 0; i < s.length() && b.length() < max; i++) {
            char c = s.charAt(i);
            if (Character.isISOControl(c) || (c >= '​' && c <= '‏') || (c >= '‪' && c <= '‮')
                    || (c >= '⁦' && c <= '⁩') || c == '﻿') {
                b.append(' ');
            } else {
                b.append(c);
            }
        }
        String r = b.toString().replaceAll("\\s+", " ").trim();
        return r.isEmpty() || r.equalsIgnoreCase("null") || r.equalsIgnoreCase("unknown") ? null : r;
    }
}
