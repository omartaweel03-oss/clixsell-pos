package com.clixsell.updater;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * A small STRICT JSON reader/writer (no third-party code in the updater). Rejects: duplicate keys, trailing data,
 * comments, NaN, unknown escapes, control characters in strings and nesting deeper than 32. Numbers are kept as
 * long when integral, else double.
 */
public final class Json {
    private final String s;
    private int i;
    private int depth;

    private Json(String s) {
        this.s = s;
    }

    public static Object parse(String text) {
        if (text == null) throw new JsonException("no JSON");
        if (text.startsWith("﻿")) text = text.substring(1);
        Json p = new Json(text);
        p.ws();
        Object v = p.value();
        p.ws();
        if (p.i != p.s.length()) throw new JsonException("unexpected data after the JSON value at " + p.i);
        return v;
    }

    @SuppressWarnings("unchecked")
    public static Map<String, Object> parseObject(String text) {
        Object v = parse(text);
        if (!(v instanceof Map)) throw new JsonException("a JSON object is expected");
        return (Map<String, Object>) v;
    }

    private void ws() {
        while (i < s.length() && " \t\r\n".indexOf(s.charAt(i)) >= 0) i++;
    }

    private Object value() {
        if (i >= s.length()) throw new JsonException("unexpected end");
        char c = s.charAt(i);
        switch (c) {
            case '{': return object();
            case '[': return array();
            case '"': return string();
            case 't': return literal("true", Boolean.TRUE);
            case 'f': return literal("false", Boolean.FALSE);
            case 'n': return literal("null", null);
            default:
                if (c == '-' || (c >= '0' && c <= '9')) return number();
                throw new JsonException("unexpected character '" + c + "' at " + i);
        }
    }

    private Object literal(String word, Object v) {
        if (!s.startsWith(word, i)) throw new JsonException("bad literal at " + i);
        i += word.length();
        return v;
    }

    private Map<String, Object> object() {
        if (++depth > 32) throw new JsonException("too deeply nested");
        i++;
        Map<String, Object> m = new LinkedHashMap<>();
        ws();
        if (peek('}')) { i++; depth--; return m; }
        while (true) {
            ws();
            if (!peek('"')) throw new JsonException("a key is expected at " + i);
            String k = string();
            ws();
            expect(':');
            ws();
            if (m.containsKey(k)) throw new JsonException("duplicate key \"" + k + "\"");
            m.put(k, value());
            ws();
            if (peek(',')) { i++; continue; }
            expect('}');
            depth--;
            return m;
        }
    }

    private List<Object> array() {
        if (++depth > 32) throw new JsonException("too deeply nested");
        i++;
        List<Object> a = new ArrayList<>();
        ws();
        if (peek(']')) { i++; depth--; return a; }
        while (true) {
            ws();
            a.add(value());
            ws();
            if (peek(',')) { i++; continue; }
            expect(']');
            depth--;
            return a;
        }
    }

    private String string() {
        i++;
        StringBuilder b = new StringBuilder();
        while (true) {
            if (i >= s.length()) throw new JsonException("unterminated string");
            char c = s.charAt(i++);
            if (c == '"') return b.toString();
            if (c < 0x20) throw new JsonException("control character in a string");
            if (c != '\\') { b.append(c); continue; }
            if (i >= s.length()) throw new JsonException("unterminated escape");
            char e = s.charAt(i++);
            switch (e) {
                case '"': b.append('"'); break;
                case '\\': b.append('\\'); break;
                case '/': b.append('/'); break;
                case 'b': b.append('\b'); break;
                case 'f': b.append('\f'); break;
                case 'n': b.append('\n'); break;
                case 'r': b.append('\r'); break;
                case 't': b.append('\t'); break;
                case 'u':
                    if (i + 4 > s.length()) throw new JsonException("bad \\u escape");
                    try {
                        b.append((char) Integer.parseInt(s.substring(i, i + 4), 16));
                    } catch (NumberFormatException ex) {
                        throw new JsonException("bad \\u escape");
                    }
                    i += 4;
                    break;
                default: throw new JsonException("unknown escape \\" + e);
            }
        }
    }

    private Object number() {
        int start = i;
        if (peek('-')) i++;
        while (i < s.length() && Character.isDigit(s.charAt(i))) i++;
        boolean frac = false;
        if (peek('.')) { frac = true; i++; while (i < s.length() && Character.isDigit(s.charAt(i))) i++; }
        if (peek('e') || peek('E')) {
            frac = true; i++;
            if (peek('+') || peek('-')) i++;
            while (i < s.length() && Character.isDigit(s.charAt(i))) i++;
        }
        String n = s.substring(start, i);
        if (n.equals("-") || n.isEmpty()) throw new JsonException("bad number at " + start);
        try {
            return frac ? (Object) Double.parseDouble(n) : (Object) Long.parseLong(n);
        } catch (NumberFormatException ex) {
            throw new JsonException("bad number " + n);
        }
    }

    private boolean peek(char c) {
        return i < s.length() && s.charAt(i) == c;
    }

    private void expect(char c) {
        if (!peek(c)) throw new JsonException("'" + c + "' expected at " + i);
        i++;
    }

    // ── writing ──────────────────────────────────────────────────────────────────────────────────

    public static String write(Object v) {
        StringBuilder b = new StringBuilder();
        write(b, v, 0);
        return b.append('\n').toString();
    }

    private static void write(StringBuilder b, Object v, int indent) {
        if (v == null) b.append("null");
        else if (v instanceof String) quote(b, (String) v);
        else if (v instanceof Boolean || v instanceof Long || v instanceof Integer) b.append(v);
        else if (v instanceof Number) b.append(((Number) v).doubleValue());
        else if (v instanceof Map) {
            Map<?, ?> m = (Map<?, ?>) v;
            if (m.isEmpty()) { b.append("{}"); return; }
            b.append("{\n");
            int n = 0;
            for (Map.Entry<?, ?> e : m.entrySet()) {
                pad(b, indent + 2);
                quote(b, String.valueOf(e.getKey()));
                b.append(": ");
                write(b, e.getValue(), indent + 2);
                if (++n < m.size()) b.append(',');
                b.append('\n');
            }
            pad(b, indent);
            b.append('}');
        } else if (v instanceof List) {
            List<?> l = (List<?>) v;
            b.append('[');
            for (int k = 0; k < l.size(); k++) {
                if (k > 0) b.append(", ");
                write(b, l.get(k), indent);
            }
            b.append(']');
        } else throw new JsonException("cannot write " + v.getClass().getSimpleName());
    }

    private static void pad(StringBuilder b, int n) {
        for (int k = 0; k < n; k++) b.append(' ');
    }

    private static void quote(StringBuilder b, String s) {
        b.append('"');
        for (char c : s.toCharArray()) {
            switch (c) {
                case '"': b.append("\\\""); break;
                case '\\': b.append("\\\\"); break;
                case '\n': b.append("\\n"); break;
                case '\r': b.append("\\r"); break;
                case '\t': b.append("\\t"); break;
                default:
                    if (c < 0x20) b.append(String.format("\\u%04x", (int) c));
                    else b.append(c);
            }
        }
        b.append('"');
    }

    public static final class JsonException extends RuntimeException {
        public JsonException(String message) {
            super(message);
        }
    }
}
