package com.clixsell.pos.ai.match;

import com.clixsell.pos.ai.Recognition;
import com.clixsell.pos.ai.match.ProductMatcher.CatalogItem;
import com.clixsell.pos.ai.match.ProductMatcher.Level;
import com.clixsell.pos.ai.match.ProductMatcher.Outcome;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeSet;
import java.util.stream.Collectors;

/**
 * Shared evaluator for the CONTROLLED matching evaluation (hand-written "what the AI read" fixtures against a fixed
 * catalogue; NOT live image recognition). Each row separates four things that the first evaluator mixed up:
 * <ol>
 *   <li>the final OUTCOME the phone acts on (MATCHED / AMBIGUOUS / NO_MATCH / INSUFFICIENT_INFO);</li>
 *   <li>the STRENGTH of the top suggestion (STRONG / POSSIBLE / WEAK / none) and whether it carries an explicit
 *       CONFLICT (different size, size number, variant, type);</li>
 *   <li>the DOWNSTREAM ACTION in the app (preselect for confirmation, cashier chooses, offer a product request,
 *       retake / manual);</li>
 *   <li>the VERDICT against the expectation.</li>
 * </ol>
 * A result that is not a confident match but still shows a STRONG suggestion for a product the store does not have
 * (the published "Pampers size 5" row) is {@link Verdict#INCOMPATIBLE_STRONG_SUGGESTION}: a failure, never a clean
 * no-match. A wrong confident choice and an ambiguous list that needs human review are kept apart.
 */
final class MatchEval {

    static final long NONE = 0, INSUFFICIENT = -1, ANY_OF = -2;

    record EvalCase(String group, String label, Recognition rec, long expected, Set<Long> acceptable) {
        static EvalCase one(String g, String l, Recognition r, long id) { return new EvalCase(g, l, r, id, Set.of(id)); }
        static EvalCase amb(String g, String l, Recognition r, Long... ids) { return new EvalCase(g, l, r, ANY_OF, Set.of(ids)); }
        static EvalCase none(String g, String l, Recognition r) { return new EvalCase(g, l, r, NONE, Set.of()); }
        static EvalCase insufficient(String g, String l, Recognition r) { return new EvalCase(g, l, r, INSUFFICIENT, Set.of()); }

        String kind() {
            return expected > 0 ? "KNOWN" : expected == ANY_OF ? "AMBIGUOUS" : expected == NONE ? "NOT_STOCKED" : "INSUFFICIENT";
        }

        String expectedText() {
            return expected == NONE ? "NONE" : expected == INSUFFICIENT ? "INSUFFICIENT"
                    : expected == ANY_OF ? "ANY-OF" + new TreeSet<>(acceptable) : String.valueOf(expected);
        }
    }

    enum Action { CONFIRM_PRESELECTED, CASHIER_CHOOSES, OFFER_PRODUCT_REQUEST, RETAKE_OR_MANUAL }

    enum Verdict {
        CORRECT_CONFIDENT, WRONG_CONFIDENT, CORRECT_IN_TOP5_REVIEW, MISSED_KNOWN,
        AMBIGUOUS_SAFE, OVERCONFIDENT_AMBIGUOUS, AMBIGUOUS_MISSED,
        NO_MATCH_CLEAN, NO_MATCH_REVIEW, INCOMPATIBLE_STRONG_SUGGESTION, FALSE_POSITIVE,
        INSUFFICIENT_OK, INSUFFICIENT_WRONG;

        boolean failure() {
            return this == WRONG_CONFIDENT || this == MISSED_KNOWN || this == OVERCONFIDENT_AMBIGUOUS || this == AMBIGUOUS_MISSED
                    || this == INCOMPATIBLE_STRONG_SUGGESTION || this == FALSE_POSITIVE || this == INSUFFICIENT_WRONG;
        }
    }

    record Row(String set, String group, String label, String kind, String expected, String outcome, long top1, int topScore,
               String topLevel, boolean topConflict, boolean anyStrong, boolean top1Correct, boolean inTop5, Action action,
               Verdict verdict) {
    }

    static Action action(Outcome o) {
        return switch (o) {
            case MATCHED -> Action.CONFIRM_PRESELECTED;
            case AMBIGUOUS -> Action.CASHIER_CHOOSES;
            case NO_MATCH -> Action.OFFER_PRODUCT_REQUEST;
            case INSUFFICIENT_INFO -> Action.RETAKE_OR_MANUAL;
        };
    }

    static Row evaluate(String set, EvalCase c, List<CatalogItem> catalog) {
        var m = ProductMatcher.match(c.rec(), catalog);
        var cands = m.candidates();
        long top1 = cands.isEmpty() ? 0 : cands.get(0).product().productId();
        boolean inTop5 = cands.stream().anyMatch(x -> c.acceptable().contains(x.product().productId()));
        boolean anyStrong = cands.stream().anyMatch(x -> x.level() == Level.STRONG);
        boolean confident = m.outcome() == Outcome.MATCHED;
        Verdict v;
        if (c.expected() == INSUFFICIENT) {
            v = m.outcome() == Outcome.INSUFFICIENT_INFO ? Verdict.INSUFFICIENT_OK : Verdict.INSUFFICIENT_WRONG;
        } else if (c.expected() == NONE) {
            if (confident) v = Verdict.FALSE_POSITIVE;
            else if (anyStrong) v = Verdict.INCOMPATIBLE_STRONG_SUGGESTION;
            else if (cands.isEmpty()) v = Verdict.NO_MATCH_CLEAN;
            else v = Verdict.NO_MATCH_REVIEW;
        } else if (c.expected() == ANY_OF) {
            v = confident ? Verdict.OVERCONFIDENT_AMBIGUOUS : inTop5 ? Verdict.AMBIGUOUS_SAFE : Verdict.AMBIGUOUS_MISSED;
        } else if (confident) {
            v = top1 == c.expected() ? Verdict.CORRECT_CONFIDENT : Verdict.WRONG_CONFIDENT;
        } else {
            v = inTop5 ? Verdict.CORRECT_IN_TOP5_REVIEW : Verdict.MISSED_KNOWN;
        }
        return new Row(set, c.group(), c.label(), c.kind(), c.expectedText(), m.outcome().name(), top1,
                cands.isEmpty() ? 0 : cands.get(0).score(), cands.isEmpty() ? "-" : cands.get(0).level().name(),
                !cands.isEmpty() && !cands.get(0).conflicts().isEmpty(), anyStrong,
                c.expected() > 0 && top1 == c.expected(), inTop5, action(m.outcome()), v);
    }

    static List<Row> evaluateAll(String set, List<EvalCase> cases, List<CatalogItem> catalog) {
        List<Row> rows = new ArrayList<>();
        for (EvalCase c : cases) rows.add(evaluate(set, c, catalog));
        return rows;
    }

    /** Metrics with explicit numerators AND denominators, computed ONLY from the rows. */
    static Map<String, int[]> metrics(List<Row> rows) {
        Map<String, int[]> m = new LinkedHashMap<>();
        List<Row> known = rows.stream().filter(r -> r.kind().equals("KNOWN")).toList();
        List<Row> amb = rows.stream().filter(r -> r.kind().equals("AMBIGUOUS")).toList();
        List<Row> none = rows.stream().filter(r -> r.kind().equals("NOT_STOCKED")).toList();
        List<Row> ins = rows.stream().filter(r -> r.kind().equals("INSUFFICIENT")).toList();
        m.put("cases", new int[]{rows.size(), rows.size()});
        m.put("known: correct confident match", new int[]{count(known, Verdict.CORRECT_CONFIDENT), known.size()});
        m.put("known: wrong confident match", new int[]{count(known, Verdict.WRONG_CONFIDENT), known.size()});
        m.put("known: top-1 retrieval (right product first, any outcome)", new int[]{(int) known.stream().filter(Row::top1Correct).count(), known.size()});
        m.put("known: top-5 retrieval", new int[]{(int) known.stream().filter(Row::inTop5).count(), known.size()});
        m.put("known: right product only in the list (cashier chooses)", new int[]{count(known, Verdict.CORRECT_IN_TOP5_REVIEW), known.size()});
        m.put("known: missed", new int[]{count(known, Verdict.MISSED_KNOWN), known.size()});
        m.put("ambiguous: left to the cashier with a right option listed", new int[]{count(amb, Verdict.AMBIGUOUS_SAFE), amb.size()});
        m.put("ambiguous: overconfident pick", new int[]{count(amb, Verdict.OVERCONFIDENT_AMBIGUOUS), amb.size()});
        m.put("not stocked: clean no-match (no suggestion)", new int[]{count(none, Verdict.NO_MATCH_CLEAN), none.size()});
        m.put("not stocked: review list without a strong suggestion", new int[]{count(none, Verdict.NO_MATCH_REVIEW), none.size()});
        m.put("not stocked: incompatible STRONG suggestion", new int[]{count(none, Verdict.INCOMPATIBLE_STRONG_SUGGESTION), none.size()});
        m.put("not stocked: false positive decision", new int[]{count(none, Verdict.FALSE_POSITIVE), none.size()});
        m.put("all: false positive decisions (wrong confident + false positive + overconfident)",
                new int[]{count(rows, Verdict.WRONG_CONFIDENT) + count(rows, Verdict.FALSE_POSITIVE) + count(rows, Verdict.OVERCONFIDENT_AMBIGUOUS), rows.size()});
        m.put("all: abstention (no confident match)", new int[]{(int) rows.stream().filter(r -> !r.outcome().equals("MATCHED")).count(), rows.size()});
        m.put("insufficient information recognised", new int[]{count(ins, Verdict.INSUFFICIENT_OK), ins.size()});
        m.put("failures (any failing verdict)", new int[]{(int) rows.stream().filter(r -> r.verdict().failure()).count(), rows.size()});
        return m;
    }

    static int count(List<Row> rows, Verdict v) {
        return (int) rows.stream().filter(r -> r.verdict() == v).count();
    }

    static String tsvHeader() {
        return "set\tgroup\tlabel\tkind\texpected\toutcome\ttop1\tscore\tlevel\ttop_conflict\tany_strong\ttop1_correct\tin_top5\taction\tverdict\n";
    }

    static String tsv(Row r) {
        return String.join("\t", r.set(), r.group(), r.label(), r.kind(), r.expected(), r.outcome(), String.valueOf(r.top1()),
                String.valueOf(r.topScore()), r.topLevel(), String.valueOf(r.topConflict()), String.valueOf(r.anyStrong()),
                String.valueOf(r.top1Correct()), String.valueOf(r.inTop5()), r.action().name(), r.verdict().name()) + "\n";
    }

    static String summary(String title, List<Row> rows) {
        StringBuilder b = new StringBuilder(title).append('\n');
        metrics(rows).forEach((k, v) -> b.append(String.format("  %-82s %4d / %d%n", k, v[0], v[1])));
        b.append("  verdicts:");
        for (Verdict v : Verdict.values()) b.append(' ').append(v).append('=').append(count(rows, v));
        b.append('\n');
        List<Row> fails = rows.stream().filter(r -> r.verdict().failure()).toList();
        b.append("  failing rows: ").append(fails.size()).append('\n');
        for (Row r : fails) b.append("    ").append(tsv(r));
        return b.toString();
    }

    private static String js(String s) {
        StringBuilder b = new StringBuilder("\"");
        for (char ch : s.toCharArray()) {
            if (ch == '"' || ch == '\\') b.append('\\').append(ch);
            else if (ch < 0x20) b.append(String.format("\\u%04x", (int) ch));
            else b.append(ch);
        }
        return b.append('"').toString();
    }

    /** Machine-readable results: every row and the metrics of every set, recomputable from the rows. */
    static String json(Map<String, List<Row>> sets) {
        StringBuilder b = new StringBuilder("{\n  \"note\": ").append(js("controlled fixture matching; NOT live image recognition accuracy"))
                .append(",\n  \"sets\": {");
        boolean firstSet = true;
        for (var e : sets.entrySet()) {
            b.append(firstSet ? "\n" : ",\n").append("    ").append(js(e.getKey())).append(": {\n      \"metrics\": {");
            firstSet = false;
            boolean first = true;
            for (var mm : metrics(e.getValue()).entrySet()) {
                b.append(first ? "\n" : ",\n").append("        ").append(js(mm.getKey())).append(": {\"n\": ").append(mm.getValue()[0])
                        .append(", \"of\": ").append(mm.getValue()[1]).append('}');
                first = false;
            }
            b.append("\n      },\n      \"rows\": [");
            first = true;
            for (Row r : e.getValue()) {
                b.append(first ? "\n" : ",\n").append("        {\"group\": ").append(js(r.group())).append(", \"label\": ").append(js(r.label()))
                        .append(", \"kind\": ").append(js(r.kind())).append(", \"expected\": ").append(js(r.expected()))
                        .append(", \"outcome\": ").append(js(r.outcome())).append(", \"top1\": ").append(r.top1())
                        .append(", \"score\": ").append(r.topScore()).append(", \"level\": ").append(js(r.topLevel()))
                        .append(", \"topConflict\": ").append(r.topConflict()).append(", \"anyStrong\": ").append(r.anyStrong())
                        .append(", \"top1Correct\": ").append(r.top1Correct()).append(", \"inTop5\": ").append(r.inTop5())
                        .append(", \"action\": ").append(js(r.action().name())).append(", \"verdict\": ").append(js(r.verdict().name())).append('}');
                first = false;
            }
            b.append("\n      ]\n    }");
        }
        return b.append("\n  }\n}\n").toString();
    }

    /** Parses a TSV written by {@link #tsv} back into rows (for the consistency check). */
    static List<Row> parseTsv(String text) {
        return text.lines().skip(1).filter(l -> !l.isBlank()).map(l -> {
            String[] f = l.split("\t", -1);
            return new Row(f[0], f[1], f[2], f[3], f[4], f[5], Long.parseLong(f[6]), Integer.parseInt(f[7]), f[8],
                    Boolean.parseBoolean(f[9]), Boolean.parseBoolean(f[10]), Boolean.parseBoolean(f[11]), Boolean.parseBoolean(f[12]),
                    Action.valueOf(f[13]), Verdict.valueOf(f[14]));
        }).collect(Collectors.toList());
    }

    private MatchEval() {
    }
}
