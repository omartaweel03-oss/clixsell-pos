package com.clixsell.pos.ai.match;

import com.clixsell.pos.ai.Recognition;
import com.clixsell.pos.ai.match.ProductMatcher.CatalogItem;
import com.clixsell.pos.ai.match.ProductMatcher.Outcome;
import org.junit.jupiter.api.Test;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * EXTENDED controlled evaluation of INVENTORY MATCHING (no AI, no network): 120+ hand-written "what the AI read"
 * descriptions against a 90-product mixed Arabic/English catalogue that deliberately contains look-alikes, size and
 * flavour variants, a duplicate product, out-of-stock items and Arabic-only names.
 *
 * <p>It measures ONLY the deterministic matcher given a description. It is NOT Gemini's image recognition accuracy
 * (that needs real photos and the owner's key; see the live test plan). The descriptions are fixtures written by us.
 *
 * <p>Each case expects one of: a product id (the right product must be found), a set of acceptable ids (a truly
 * ambiguous description: the matcher must NOT pick one with confidence), NONE (not sold here: no confident match),
 * or INSUFFICIENT (nothing identifying). Report: target/ai-matching-evaluation-extended.txt
 */
class MatchingEvaluationExtendedTest {

    static final List<CatalogItem> CATALOG = new ArrayList<>(MatchingEvaluationTest.CATALOG);

    static void add(long id, String name, String category, int qty) {
        CATALOG.add(new CatalogItem(id, name, String.format("729%010d", id), category, "Supplier", 5.0, qty));
    }

    static {
        add(101, "Galaxy Chocolate Smooth Milk 40g", "Snacks", 20);
        add(102, "Galaxy Chocolate Caramel 40g", "Snacks", 20);
        add(103, "Snickers 50g", "Snacks", 0);                        // out of stock
        add(104, "Twix 50g", "Snacks", 15);
        add(105, "KitKat 4 Finger 41.5g", "Snacks", 30);
        add(106, "Oreo Original 133g", "Snacks", 12);
        add(107, "Oreo Golden 133g", "Snacks", 12);
        add(108, "بسكويت ماري 200 غم", "حلويات", 25);
        add(109, "Pampers Diapers Size 3 x 52", "Baby", 6);
        add(110, "Huggies Diapers Size 4 x 44", "Baby", 6);
        add(111, "Nescafe Classic 100g", "Coffee", 8);
        add(112, "قهوة حجازي مع هيل 200 غم", "قهوة", 14);
        add(113, "قهوة حجازي سادة 200 غم", "قهوة", 14);
        add(114, "Sprite 330ml", "Drinks", 40);
        add(115, "Fanta Orange 330ml", "Drinks", 40);
        add(116, "Fanta Grape 330ml", "Drinks", 0);                 // out of stock
        add(117, "7UP 330ml", "Drinks", 40);
        add(118, "Red Bull 250ml", "Drinks", 24);
        add(119, "مشروب طاقة XL 250 مل", "مشروبات", 24);
        add(120, "Ariel Washing Powder 2.5kg", "Cleaning", 5);
        add(121, "Persil Gel 2L", "Cleaning", 5);
        add(122, "معطر جو بخاخ لافندر 300 مل", "منظفات", 9);
        add(123, "Gillette Blue II Razors x5", "Personal care", 10);
        add(124, "Always Ultra Normal x10", "Personal care", 10);
        add(125, "Kleenex Tissues 100", "Household", 10);
        add(126, "Puck Cream Cheese 240g", "Dairy", 10);
        add(127, "جبنة بيضاء نابلسية 500 غم", "ألبان", 7);
        add(128, "Kiri Cheese 6 portions", "Dairy", 10);
        add(129, "Almarai Laban 1L", "Dairy", 10);
        add(130, "Almarai Laban 2L", "Dairy", 10);
        add(131, "خبز عربي 6 أرغفة", "مخبوزات", 30);
        add(132, "Toast Bread White 600g", "Bakery", 15);
        add(133, "طحينية الأرز 400 غم", "Groceries", 10);
        add(134, "حمص حب معلب 400 غم", "معلبات", 20);
        add(135, "فول مدمس معلب 400 غم", "معلبات", 20);
        add(136, "California Garden Fava Beans 400g", "Canned", 20);
        add(137, "Barilla Penne 500g", "Groceries", 10);
        add(138, "Barilla Spaghetti No.5 500g", "Groceries", 10);
        add(139, "Pringles Sour Cream & Onion 165g", "Snacks", 10);
        add(140, "Doritos Nacho Cheese 85g", "Snacks", 10);
        add(141, "Coca-Cola 330ml", "Drinks", 5);                    // DUPLICATE of product 8 (entered twice)
    }

    static final long NONE = 0, INSUFFICIENT = -1;

    record Case(String group, String label, Recognition rec, long expected, Set<Long> acceptable) {
        static Case one(String g, String l, Recognition r, long id) { return new Case(g, l, r, id, Set.of(id)); }
        static Case amb(String g, String l, Recognition r, Long... ids) { return new Case(g, l, r, -2, Set.of(ids)); }
    }

    static Recognition r(String name, String nameEn, String brand, Double size, String unit, String flavor) {
        return new Recognition(true, name, nameEn, brand, null, size, unit, flavor, null, null, List.of(), "HIGH");
    }

    static Recognition bc(String digits, String nameEn) {
        return new Recognition(true, null, nameEn, null, null, null, null, null, digits, null, List.of(), "HIGH");
    }

    static Recognition other(String nameEn, String brand, List<String> otherText) {
        return new Recognition(true, null, nameEn, brand, null, null, null, null, null, null, otherText, "MEDIUM");
    }

    static final List<Case> CASES = new ArrayList<>();

    static {
        // the 42 cases of the first evaluation set, kept unchanged
        for (MatchingEvaluationTest.Case c : MatchingEvaluationTest.CASES) {
            if (c.label().contains("Red Bull")) { // the extended catalogue DOES stock Red Bull 250ml (product 118)
                CASES.add(Case.one("base", c.label().replace("NEG not in store", "now stocked"), c.rec(), 118));
                continue;
            }
            CASES.add(c.expected() == 0 ? new Case("base", c.label(), c.rec(), NONE, Set.of())
                    : Case.one("base", c.label(), c.rec(), c.expected()));
        }
        // English exact / near-exact
        CASES.add(Case.one("en", "galaxy smooth", r(null, "Galaxy Smooth Milk chocolate", "Galaxy", 40.0, "g", null), 101));
        CASES.add(Case.one("en", "galaxy caramel flavor", r(null, "Galaxy chocolate", "Galaxy", 40.0, "g", "caramel"), 102));
        CASES.add(Case.one("en", "twix", r(null, "Twix", "Mars", 50.0, "g", null), 104));
        CASES.add(Case.one("en", "kitkat", r(null, "KitKat 4 finger", "Nestle", 41.5, "g", null), 105));
        CASES.add(Case.one("en", "oreo original", r(null, "Oreo Original cookies", "Oreo", 133.0, "g", null), 106));
        CASES.add(Case.one("en", "oreo golden", r(null, "Oreo Golden", "Oreo", 133.0, "g", null), 107));
        CASES.add(Case.one("en", "sprite", r(null, "Sprite lemon-lime", "Sprite", 330.0, "ml", null), 114));
        CASES.add(Case.one("en", "fanta orange", r(null, "Fanta", "Fanta", 330.0, "ml", "orange"), 115));
        CASES.add(Case.one("en", "7up", r(null, "7UP", "7UP", 330.0, "ml", null), 117));
        CASES.add(Case.one("en", "red bull", r(null, "Red Bull Energy Drink", "Red Bull", 250.0, "ml", null), 118));
        CASES.add(Case.one("en", "ariel 2.5kg", r(null, "Ariel washing powder", "Ariel", 2.5, "kg", null), 120));
        CASES.add(Case.one("en", "persil gel", r(null, "Persil Gel detergent", "Persil", 2.0, "l", null), 121));
        CASES.add(Case.one("en", "gillette", r(null, "Gillette Blue II", "Gillette", 5.0, "pcs", null), 123));
        CASES.add(Case.one("en", "always", r(null, "Always Ultra Normal pads", "Always", 10.0, "pcs", null), 124));
        CASES.add(Case.one("en", "kleenex", r(null, "Kleenex tissues", "Kleenex", 100.0, "pcs", null), 125));
        CASES.add(Case.one("en", "puck", r(null, "Puck cream cheese spread", "Puck", 240.0, "g", null), 126));
        CASES.add(Case.one("en", "kiri", r(null, "Kiri cheese portions", "Kiri", 6.0, "pcs", null), 128));
        CASES.add(Case.one("en", "barilla penne", r(null, "Barilla Penne Rigate", "Barilla", 500.0, "g", null), 137));
        CASES.add(Case.one("en", "barilla spaghetti", r(null, "Barilla Spaghetti n.5", "Barilla", 500.0, "g", null), 138));
        CASES.add(Case.one("en", "pringles sour cream", r(null, "Pringles Sour Cream and Onion", "Pringles", 165.0, "g", null), 139));
        CASES.add(Case.one("en", "doritos", r(null, "Doritos Nacho Cheese", "Doritos", 85.0, "g", null), 140));
        CASES.add(Case.one("en", "toast bread", r(null, "White toast bread", null, 600.0, "g", null), 132));
        CASES.add(Case.one("en", "california garden", r(null, "Fava beans", "California Garden", 400.0, "g", null), 136));
        // Arabic
        CASES.add(Case.one("ar", "ماري", r("بسكويت ماري", null, null, 200.0, "g", null), 108));
        CASES.add(Case.one("ar", "حجازي هيل", r("قهوة حجازي مع هيل", null, "حجازي", 200.0, "g", null), 112));
        CASES.add(Case.one("ar", "حجازي سادة", r("قهوة حجازي سادة", null, "حجازي", 200.0, "g", null), 113));
        CASES.add(Case.one("ar", "معطر لافندر", r("معطر جو لافندر", null, null, 300.0, "ml", "لافندر"), 122));
        CASES.add(Case.one("ar", "جبنة نابلسية", r("جبنة نابلسية بيضاء", null, null, 500.0, "g", null), 127));
        CASES.add(Case.one("ar", "خبز عربي", r("خبز عربي", null, null, 6.0, "pcs", null), 131));
        CASES.add(Case.one("ar", "طحينية", r("طحينية", "Tahini", "الأرز", 400.0, "g", null), 133));
        CASES.add(Case.one("ar", "حمص حب", r("حمص حب", "Chickpeas", null, 400.0, "g", null), 134));
        CASES.add(Case.one("ar", "فول مدمس", r("فول مدمس", null, null, 400.0, "g", null), 135));
        CASES.add(Case.one("ar", "مشروب طاقة", r("مشروب طاقة", "Energy drink", "XL", 250.0, "ml", null), 119));
        // mixed Arabic / English and transliteration
        CASES.add(Case.one("mixed", "لبن المراعي 2 لتر", r("لبن", "Laban", "المراعي", 2.0, "l", null), 130));
        CASES.add(Case.one("mixed", "laban 1L arabic brand", r("لبن المراعي", "Almarai Laban", "Almarai", 1.0, "l", null), 129));
        CASES.add(Case.one("mixed", "سبرايت", r("سبرايت", "Sprite", null, 330.0, "ml", null), 114));
        CASES.add(Case.one("mixed", "نوتيلا", r("نوتيلا", "Nutella", "Ferrero", 350.0, "g", null), 27));
        CASES.add(Case.one("mixed", "كوكا كولا زيرو", r("كوكا كولا زيرو", "Coca-Cola Zero", "Coca-Cola", 330.0, "ml", null), 10));
        CASES.add(Case.one("mixed", "مايونيز هاينز", r("مايونيز", "Mayonnaise", "Heinz", 400.0, "ml", null), 43));
        // size variants (same name, the size decides)
        CASES.add(Case.one("size", "nescafe classic 100g", r(null, "Nescafe Classic", "Nescafe", 100.0, "g", null), 111));
        CASES.add(Case.one("size", "nescafe classic 0.2 kg", r(null, "Nescafe Classic", "Nescafe", 0.2, "kg", null), 18));
        CASES.add(Case.one("size", "nutella 0.75 kg", r(null, "Nutella", "Ferrero", 0.75, "kg", null), 28));
        CASES.add(Case.one("size", "water 500 ml AR", r("مياه نبيعة", null, null, 500.0, "ml", null), 13));
        CASES.add(Case.one("size", "almarai laban 1000 ml", r(null, "Almarai Laban", "Almarai", 1000.0, "ml", null), 129));
        // flavour / variant
        CASES.add(Case.one("variant", "chips salted", r(null, "Lays chips", "Lay's", 50.0, "g", "salted"), 29));
        CASES.add(Case.one("variant", "colgate whitening", r(null, "Colgate whitening toothpaste", "Colgate", 100.0, "ml", null), 36));
        CASES.add(Case.one("variant", "activia vanilla EN", r(null, "Activia yogurt vanilla", "Activia", 125.0, "g", null), 7));
        CASES.add(Case.one("variant", "pampers size 3", r(null, "Pampers diapers size 3", "Pampers", 52.0, "pcs", null), 109));
        CASES.add(Case.one("variant", "huggies size 4", r(null, "Huggies diapers size 4", "Huggies", 44.0, "pcs", null), 110));
        CASES.add(Case.one("variant", "pepsi regular (not diet)", r(null, "Pepsi", "Pepsi", 330.0, "ml", null), 11));
        // typos / OCR noise
        CASES.add(Case.one("typo", "Doritoz typo", r(null, "Doritoz Nacho Cheese", "Doritos", 85.0, "g", null), 140));
        CASES.add(Case.one("typo", "Prinlges typo", r(null, "Prinlges Sour Cream Onion", "Pringles", 165.0, "g", null), 139));
        CASES.add(Case.one("typo", "Kit Kat split", r(null, "Kit Kat", "Nestle", 41.5, "g", null), 105));
        CASES.add(Case.one("typo", "Gilette typo", r(null, "Gilette Blue 2", "Gillette", 5.0, "pcs", null), 123));
        // barcode read from the package
        CASES.add(Case.one("barcode", "barcode only, in store", bc("7290000000120", null), 120));
        CASES.add(Case.one("barcode", "barcode + conflicting name: barcode product listed, cashier chooses", bc("7290000000106", "Some biscuits"), 106));
        CASES.add(new Case("barcode", "barcode only, not in this store", bc("5000112637922", null), NONE, Set.of()));
        // out-of-stock items are still identified (the phone shows the stock from the database)
        CASES.add(Case.one("stock", "snickers (out of stock)", r(null, "Snickers", "Mars", 50.0, "g", null), 103));
        CASES.add(Case.one("stock", "fanta grape (out of stock)", r(null, "Fanta Grape", "Fanta", 330.0, "ml", null), 116));
        // package text that only supports
        CASES.add(Case.one("other", "slogan text does not change the product", other("Kleenex", "Kleenex", List.of("soft and strong", "100 tissues")), 125));
        // truly ambiguous descriptions: the matcher must leave the choice to the cashier
        CASES.add(Case.amb("ambiguous", "coca-cola 330 entered twice (duplicate product)", r(null, "Coca-Cola", "Coca-Cola", 330.0, "ml", null), 8L, 141L));
        CASES.add(Case.amb("ambiguous", "galaxy without variant", r(null, "Galaxy chocolate", "Galaxy", 40.0, "g", null), 101L, 102L));
        CASES.add(Case.amb("ambiguous", "oreo without variant", r(null, "Oreo", "Oreo", 133.0, "g", null), 106L, 107L));
        CASES.add(Case.amb("ambiguous", "nescafe classic without size", r(null, "Nescafe Classic", "Nescafe", null, null, null), 18L, 111L));
        CASES.add(Case.amb("ambiguous", "laban without size", r(null, "Almarai Laban", "Almarai", null, null, null), 129L, 130L));
        CASES.add(Case.amb("ambiguous", "حجازي without variant", r("قهوة حجازي", null, null, 200.0, "g", null), 112L, 113L));
        CASES.add(Case.amb("ambiguous", "fava beans generic", r("فول", "Fava beans", null, 400.0, "g", null), 135L, 136L));
        CASES.add(Case.amb("ambiguous", "dove without product type", r(null, "Dove", "Dove", null, null, null), 32L, 33L));
        CASES.add(Case.amb("ambiguous", "milk 1L no brand no fat", r("حليب", "Milk", null, 1.0, "l", null), 1L, 2L, 3L, 4L));
        CASES.add(Case.amb("ambiguous", "fanta no flavour", r(null, "Fanta", "Fanta", 330.0, "ml", null), 115L, 116L));
        // not sold in this store: no confident match
        CASES.add(new Case("none", "Monster energy", r(null, "Monster Energy", "Monster", 500.0, "ml", null), NONE, Set.of()));
        CASES.add(new Case("none", "Toblerone", r(null, "Toblerone", "Toblerone", 100.0, "g", null), NONE, Set.of()));
        CASES.add(new Case("none", "Head & Shoulders 2in1 200ml", r(null, "Head & Shoulders 2in1", "Head & Shoulders", 200.0, "ml", null), NONE, Set.of()));
        CASES.add(new Case("none", "Oreo 266g (size not stocked)", r(null, "Oreo Original", "Oreo", 266.0, "g", null), NONE, Set.of()));
        CASES.add(new Case("none", "Sprite 1.5L (size not stocked)", r(null, "Sprite", "Sprite", 1.5, "l", null), NONE, Set.of()));
        CASES.add(new Case("none", "Pampers size 5 (variant not stocked)", r(null, "Pampers diapers size 5", "Pampers", 40.0, "pcs", null), NONE, Set.of()));
        CASES.add(new Case("none", "عسل سدر", r("عسل سدر", "Sidr honey", null, 500.0, "g", null), NONE, Set.of()));
        CASES.add(new Case("none", "Duracell batteries", r(null, "Duracell AA batteries", "Duracell", 4.0, "pcs", null), NONE, Set.of()));
        CASES.add(new Case("none", "Lavazza coffee", r(null, "Lavazza Qualita Rossa", "Lavazza", 250.0, "g", null), NONE, Set.of()));
        CASES.add(new Case("none", "Nido milk powder", r(null, "Nido milk powder", "Nestle", 900.0, "g", null), NONE, Set.of()));
        CASES.add(new Case("none", "Heinz baked beans", r(null, "Heinz Baked Beans", "Heinz", 415.0, "g", null), NONE, Set.of()));
        CASES.add(new Case("none", "Persil powder 5kg", r(null, "Persil washing powder", "Persil", 5.0, "kg", null), NONE, Set.of()));
        // nothing identifying
        CASES.add(new Case("insufficient", "only a size", r(null, null, null, 500.0, "ml", null), INSUFFICIENT, Set.of()));
        CASES.add(new Case("insufficient", "not a product", new Recognition(false, null, null, null, null, null, null, null, null, null, List.of(), "LOW"), INSUFFICIENT, Set.of()));
    }

    enum Verdict { CORRECT, CORRECT_IN_TOP5, AMBIGUOUS_SAFE, NO_MATCH_SAFE, MISSED, INCORRECT_CONFIDENT, OVERCONFIDENT_AMBIGUOUS, FALSE_POSITIVE, INSUFFICIENT_OK }

    @Test
    void extendedMatchingEvaluation() throws Exception {
        Map<Verdict, Integer> count = new LinkedHashMap<>();
        for (Verdict v : Verdict.values()) count.put(v, 0);
        Map<String, int[]> byGroup = new LinkedHashMap<>();   // group -> {cases, good}
        StringBuilder rows = new StringBuilder("group\tlabel\texpected\toutcome\ttop1\tscore\tlevel\tverdict\n");
        for (Case c : CASES) {
            var m = ProductMatcher.match(c.rec(), CATALOG);
            long top1 = m.candidates().isEmpty() ? 0 : m.candidates().get(0).product().productId();
            boolean inTop5 = m.candidates().stream().anyMatch(x -> c.acceptable().contains(x.product().productId()));
            boolean confident = m.outcome() == Outcome.MATCHED;
            Verdict v;
            if (c.expected() == INSUFFICIENT) {
                v = m.outcome() == Outcome.INSUFFICIENT_INFO ? Verdict.INSUFFICIENT_OK : Verdict.FALSE_POSITIVE;
            } else if (c.expected() == NONE) {
                v = confident ? Verdict.FALSE_POSITIVE : Verdict.NO_MATCH_SAFE;
            } else if (c.expected() == -2) {
                v = confident ? Verdict.OVERCONFIDENT_AMBIGUOUS : inTop5 ? Verdict.AMBIGUOUS_SAFE : Verdict.MISSED;
            } else if (confident) {
                v = top1 == c.expected() ? Verdict.CORRECT : Verdict.INCORRECT_CONFIDENT;
            } else {
                v = inTop5 ? Verdict.CORRECT_IN_TOP5 : Verdict.MISSED;
            }
            count.merge(v, 1, Integer::sum);
            boolean good = v == Verdict.CORRECT || v == Verdict.AMBIGUOUS_SAFE || v == Verdict.NO_MATCH_SAFE
                    || v == Verdict.INSUFFICIENT_OK || v == Verdict.CORRECT_IN_TOP5;
            int[] g = byGroup.computeIfAbsent(c.group(), k -> new int[2]);
            g[0]++;
            if (good) g[1]++;
            String exp = c.expected() == NONE ? "NONE" : c.expected() == INSUFFICIENT ? "INSUFFICIENT"
                    : c.expected() == -2 ? "ANY-OF" + new java.util.TreeSet<>(c.acceptable()) : String.valueOf(c.expected());
            rows.append(c.group()).append('\t').append(c.label()).append('\t').append(exp).append('\t').append(m.outcome())
                    .append('\t').append(top1).append('\t')
                    .append(m.candidates().isEmpty() ? 0 : m.candidates().get(0).score()).append('\t')
                    .append(m.candidates().isEmpty() ? "-" : m.candidates().get(0).level()).append('\t').append(v).append('\n');
        }
        int total = CASES.size();
        int specific = (int) CASES.stream().filter(c -> c.expected() > 0).count();
        int harmful = count.get(Verdict.INCORRECT_CONFIDENT) + count.get(Verdict.FALSE_POSITIVE) + count.get(Verdict.OVERCONFIDENT_AMBIGUOUS);
        StringBuilder sum = new StringBuilder();
        sum.append(String.format("CONTROLLED MATCHING EVALUATION (descriptions written by hand; NOT Gemini image accuracy)%n"));
        sum.append(String.format("catalogue %d products, cases %d (specific product %d)%n", CATALOG.size(), total, specific));
        count.forEach((k, v) -> sum.append(String.format("  %-24s %d%n", k, v)));
        sum.append(String.format("specific product found with confidence (CORRECT)       %d/%d (%.1f%%)%n", count.get(Verdict.CORRECT), specific, 100.0 * count.get(Verdict.CORRECT) / specific));
        sum.append(String.format("specific product found at all (CORRECT + in top 5)     %d/%d (%.1f%%)%n",
                count.get(Verdict.CORRECT) + count.get(Verdict.CORRECT_IN_TOP5), specific,
                100.0 * (count.get(Verdict.CORRECT) + count.get(Verdict.CORRECT_IN_TOP5)) / specific));
        sum.append(String.format("harmful (confident but wrong / false positive / overconfident on ambiguous) %d%n", harmful));
        sum.append("by group (good = safe or correct):\n");
        byGroup.forEach((k, g) -> sum.append(String.format("  %-12s %d/%d%n", k, g[1], g[0])));
        Path out = Path.of("target", "ai-matching-evaluation-extended.txt");
        Files.createDirectories(out.getParent());
        Files.writeString(out, sum + "\n" + rows, StandardCharsets.UTF_8);
        System.out.println(sum);
        System.out.println(rows);

        // the SAME 126 cases, unchanged, through the corrected evaluator (outcome, strength, conflict, action, verdict)
        List<MatchEval.Row> v2 = MatchEval.evaluateAll("original126", asEvalCases(), CATALOG);
        StringBuilder t = new StringBuilder(MatchEval.tsvHeader());
        v2.forEach(r -> t.append(MatchEval.tsv(r)));
        Files.writeString(Path.of("target", "ai-matching-original126.tsv"), t, StandardCharsets.UTF_8);
        String s2 = MatchEval.summary("ORIGINAL 126 CASES, CORRECTED EVALUATOR", v2);
        Files.writeString(Path.of("target", "ai-matching-original126-summary.txt"), s2, StandardCharsets.UTF_8);
        System.out.println(s2);
        assertThat(MatchEval.count(v2, MatchEval.Verdict.INCOMPATIBLE_STRONG_SUGGESTION))
                .as("a STRONG suggestion for a product the store does not stock is never a clean no-match").isZero();
        assertThat(v2).as("failing rows").noneMatch(r -> r.verdict().failure());

        assertThat(total).isGreaterThanOrEqualTo(100);
        // never confidently wrong is the safety property (the cashier confirms every product anyway)
        assertThat(count.get(Verdict.INCORRECT_CONFIDENT)).as("confident but wrong product").isZero();
        assertThat(count.get(Verdict.FALSE_POSITIVE)).as("confident match for a product the store does not have").isZero();
        assertThat(count.get(Verdict.OVERCONFIDENT_AMBIGUOUS)).as("confident pick on a truly ambiguous description").isZero();
        assertThat((double) (count.get(Verdict.CORRECT) + count.get(Verdict.CORRECT_IN_TOP5)) / specific)
                .as("right product among the candidates").isGreaterThanOrEqualTo(0.95);
    }

    static List<MatchEval.EvalCase> asEvalCases() {
        List<MatchEval.EvalCase> l = new ArrayList<>();
        for (Case c : CASES) {
            long e = c.expected() == -2 ? MatchEval.ANY_OF : c.expected();
            l.add(new MatchEval.EvalCase(c.group(), c.label(), c.rec(), e, c.acceptable()));
        }
        return l;
    }
}
