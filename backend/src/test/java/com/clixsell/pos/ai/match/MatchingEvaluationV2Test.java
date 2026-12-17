package com.clixsell.pos.ai.match;

import com.clixsell.pos.ai.Recognition;
import com.clixsell.pos.ai.match.MatchEval.EvalCase;
import com.clixsell.pos.ai.match.MatchEval.Row;
import com.clixsell.pos.ai.match.ProductMatcher.CatalogItem;
import org.junit.jupiter.api.Test;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * V2 controlled matching evaluation (fixtures, NOT live image recognition): 48 NEW tuning cases and the separate
 * {@link MatchingHoldoutCases holdout} set against the extended catalogue plus 22 new products (diapers by size in
 * Arabic and English, multipacks, regular/diet/zero, duplicate entries, product types, out-of-stock items).
 * The original 126 cases stay in {@link MatchingEvaluationExtendedTest} with their own unchanged catalogue.
 * Outputs (target/): ai-matching-v2-tuning.tsv, ai-matching-v2-holdout.tsv, ai-matching-results.json, summaries.
 */
class MatchingEvaluationV2Test {

    static final List<CatalogItem> CATALOG = new ArrayList<>(MatchingEvaluationExtendedTest.CATALOG);

    static void add(long id, String name, String category, int qty) {
        CATALOG.add(new CatalogItem(id, name, String.format("729%010d", id), category, "Supplier", 5.0, qty));
    }

    static {
        add(201, "Fine Baby Diapers Size 4 x 50", "Baby", 8);
        add(202, "حفاضات مولفيكس مقاس 3 56 حبة", "أطفال", 5);
        add(203, "حفاضات مولفيكس مقاس 4 50 حبة", "أطفال", 5);
        add(204, "Coca-Cola 6x330ml", "Drinks", 12);
        add(205, "Pepsi 6x330ml", "Drinks", 12);
        add(206, "Sprite Zero 330ml", "Drinks", 20);
        add(207, "7UP Diet 330ml", "Drinks", 20);
        add(208, "Lipton Ice Tea Peach 1.5L", "Drinks", 0);           // out of stock
        add(209, "Lipton Ice Tea Lemon 1.5L", "Drinks", 9);
        add(210, "Head & Shoulders Shampoo Menthol 400ml", "Personal care", 6);
        add(211, "Tide Washing Powder 3kg", "Cleaning", 4);
        add(212, "Tide Liquid 3L", "Cleaning", 4);
        add(213, "Fairy Dishwashing Liquid Original 1L", "Cleaning", 7);
        add(215, "Bamba Peanut Snack 25g", "Snacks", 30);
        add(216, "Kinder Bueno 43g", "Snacks", 10);
        add(217, "Kinder Bueno 43g", "Snacks", 3);                     // the same product entered twice
        add(218, "Nestle Pure Life Water 600ml", "Drinks", 40);
        add(219, "Nestle Pure Life Water 1.5L", "Drinks", 40);
        add(220, "زيت ذرة مازولا 1.5 لتر", "Groceries", 6);
        add(221, "Mazola Corn Oil 3L", "Groceries", 6);
        add(222, "Snickers 50g x 4", "Snacks", 5);
        add(223, "فانتا عنب 330 مل", "مشروبات", 0);                    // out of stock, Arabic name
    }

    static Recognition r(String name, String nameEn, String brand, Double size, String unit, String flavor) {
        return new Recognition(true, name, nameEn, brand, null, size, unit, flavor, null, null, List.of(), "HIGH");
    }

    static Recognition bc(String digits) {
        return new Recognition(true, null, null, null, null, null, null, null, digits, null, List.of(), "HIGH");
    }

    static Recognition bcName(String digits, String nameEn) {
        return new Recognition(true, null, nameEn, null, null, null, null, null, digits, null, List.of(), "HIGH");
    }

    static final List<EvalCase> TUNING = new ArrayList<>();

    static {
        // diapers: sizes 3 and 4 stocked, 5 missing; Arabic and English; Arabic digits
        TUNING.add(EvalCase.one("diaper", "pampers size 3 arabic", r("حفاضات بامبرز مقاس 3", null, "بامبرز", 52.0, "pcs", null), 109));
        TUNING.add(EvalCase.one("diaper", "pampers size 4 english", r(null, "Pampers diapers size 4", "Pampers", 46.0, "pcs", null), 40));
        TUNING.add(EvalCase.none("diaper", "pampers size 5 english (missing)", r(null, "Pampers diapers size 5", "Pampers", 40.0, "pcs", null)));
        TUNING.add(EvalCase.none("diaper", "بامبرز مقاس ٥ arabic digits (missing)", r("حفاضات بامبرز مقاس ٥", null, "بامبرز", 40.0, "pcs", null)));
        TUNING.add(EvalCase.one("diaper", "بامبرز مقاس ٤ arabic digit", r("حفاضات بامبرز مقاس ٤", null, "بامبرز", 46.0, "pcs", null), 40));
        TUNING.add(EvalCase.one("diaper", "molfix size 3 arabic", r("حفاضات مولفيكس مقاس 3", null, null, 56.0, "pcs", null), 202));
        TUNING.add(EvalCase.one("diaper", "molfix size 4 english brand", r(null, "Molfix diapers size 4", "Molfix", 50.0, "pcs", null), 203));
        TUNING.add(EvalCase.none("diaper", "molfix size 5 (missing)", r("حفاضات مولفيكس مقاس 5", null, null, 44.0, "pcs", null)));
        TUNING.add(EvalCase.one("diaper", "fine size 4", r(null, "Fine Baby diapers size 4", "Fine", 50.0, "pcs", null), 201));
        TUNING.add(EvalCase.amb("diaper", "pampers without size number (missing info)", r(null, "Pampers diapers", "Pampers", null, null, null), 40L, 109L));
        TUNING.add(EvalCase.amb("diaper", "diapers size 4 no brand", r(null, "Diapers size 4", null, null, null, null), 40L, 110L, 201L, 203L));
        TUNING.add(EvalCase.amb("diaper", "size 3 with the size-4 count (photo contradicts itself)", r(null, "Pampers diapers size 3", "Pampers", 46.0, "pcs", null), 109L, 40L));
        // Arabic digits and unit conversions
        TUNING.add(EvalCase.one("units", "نسكافيه كلاسيك ٢٠٠ غم", r("نسكافيه كلاسيك ٢٠٠ غم", null, null, null, null, null), 18));
        TUNING.add(EvalCase.one("units", "مياه نبيعة ١٫٥ لتر", r("مياه نبيعة ١٫٥ لتر", null, null, null, null, null), 14));
        TUNING.add(EvalCase.amb("units", "coca-cola 0.33 L (duplicate product)", r(null, "Coca-Cola", "Coca-Cola", 0.33, "l", null), 8L, 141L));
        TUNING.add(EvalCase.one("units", "nutella 0.35 kg", r(null, "Nutella", "Ferrero", 0.35, "kg", null), 27));
        TUNING.add(EvalCase.one("units", "sunflower oil 1800 ml", r(null, "Sunflower Oil", null, 1800.0, "ml", null), 26));
        TUNING.add(EvalCase.one("units", "almarai laban 2000 ml", r(null, "Almarai Laban", "Almarai", 2000.0, "ml", null), 130));
        // adjacent sizes
        TUNING.add(EvalCase.none("adjacent", "coca-cola 1 L (330 ml and 1.5 L stocked)", r(null, "Coca-Cola", "Coca-Cola", 1.0, "l", null)));
        TUNING.add(EvalCase.none("adjacent", "nutella 400 g (350/750 stocked)", r(null, "Nutella", "Ferrero", 400.0, "g", null)));
        TUNING.add(EvalCase.one("adjacent", "pure life 600 ml", r(null, "Pure Life water", "Nestle", 600.0, "ml", null), 218));
        TUNING.add(EvalCase.one("adjacent", "pure life 1.5 L", r(null, "Pure Life water", "Nestle", 1.5, "l", null), 219));
        // multipacks
        TUNING.add(EvalCase.one("multipack", "coca-cola 6 pack of 330 ml", r(null, "Coca-Cola 6 pack", "Coca-Cola", 330.0, "ml", null), 204));
        TUNING.add(EvalCase.one("multipack", "pepsi 6x330ml", r(null, "Pepsi 6x330ml", "Pepsi", null, null, null), 205));
        TUNING.add(EvalCase.one("multipack", "snickers 4 pack", r(null, "Snickers x 4", "Mars", 50.0, "g", null), 222));
        TUNING.add(EvalCase.one("multipack", "pepsi single can (not the 6 pack)", r(null, "Pepsi", "Pepsi", 330.0, "ml", null), 11));
        // regular / diet / zero
        TUNING.add(EvalCase.one("diet", "pepsi diet", r(null, "Pepsi Diet", "Pepsi", 330.0, "ml", "diet"), 12));
        TUNING.add(EvalCase.one("diet", "بيبسي عادي (regular)", r("بيبسي عادي", null, null, 330.0, "ml", null), 11));
        TUNING.add(EvalCase.one("diet", "7up diet", r(null, "7UP Diet", "7UP", 330.0, "ml", null), 207));
        TUNING.add(EvalCase.one("diet", "sprite zero", r(null, "Sprite Zero", "Sprite", 330.0, "ml", null), 206));
        TUNING.add(EvalCase.none("diet", "كوكا كولا دايت (zero stocked, not diet)", r("كوكا كولا دايت", null, null, 330.0, "ml", null)));
        // duplicate names
        TUNING.add(EvalCase.amb("duplicate", "kinder bueno entered twice", r(null, "Kinder Bueno", "Kinder", 43.0, "g", null), 216L, 217L));
        TUNING.add(EvalCase.one("duplicate", "bamba 25 g (80 g also stocked)", r(null, "Bamba", "Bamba", 25.0, "g", null), 215));
        // barcode and name
        TUNING.add(EvalCase.amb("barcode", "barcode of the cola 6 pack, name Pepsi (conflict)", bcName("7290000000204", "Pepsi"), 204L, 205L, 11L));
        TUNING.add(EvalCase.one("barcode", "barcode and name agree", bcName("7290000000218", "Pure Life water"), 218));
        // out of stock (identified; the phone shows stock 0 from the database)
        TUNING.add(EvalCase.one("stock", "فانتا عنب (out of stock)", r("فانتا عنب", null, null, 330.0, "ml", null), 223));
        TUNING.add(EvalCase.one("stock", "lipton ice tea peach (out of stock)", r(null, "Lipton Ice Tea Peach", "Lipton", 1.5, "l", null), 208));
        // typos
        TUNING.add(EvalCase.one("typo", "lipton ice tae lemon", r(null, "Lipton Ice Tae Lemon", "Lipton", 1.5, "l", null), 209));
        TUNING.add(EvalCase.one("typo", "mazola corn oyl 3L", r(null, "Mazola Corn Oyl", "Mazola", 3.0, "l", null), 221));
        TUNING.add(EvalCase.one("typo", "tidee liquid 3L", r(null, "Tidee Liquid", "Tide", 3.0, "l", null), 212));
        // product type
        TUNING.add(EvalCase.one("type", "tide powder 3 kg", r(null, "Tide washing powder", "Tide", 3.0, "kg", null), 211));
        TUNING.add(EvalCase.one("type", "fairy liquid original 1 L", r(null, "Fairy Original dishwashing liquid", "Fairy", 1.0, "l", null), 213));
        TUNING.add(EvalCase.none("type", "tide gel 3 L (liquid stocked, not gel)", r(null, "Tide Gel", "Tide", 3.0, "l", null)));
        // Arabic names
        TUNING.add(EvalCase.one("ar", "زيت ذرة مازولا 1.5 لتر", r("زيت ذرة مازولا", null, null, 1.5, "l", null), 220));
        TUNING.add(EvalCase.one("ar", "mazola 1.5 L english for an arabic name", r(null, "Mazola corn oil", "Mazola", 1.5, "l", null), 220));
        // unrelated
        TUNING.add(EvalCase.none("unrelated", "iphone charger", r(null, "iPhone USB-C charger", "Apple", null, null, null)));
        TUNING.add(EvalCase.none("unrelated", "شاحن هاتف", r("شاحن هاتف", null, null, null, null, null)));
        TUNING.add(EvalCase.none("unrelated", "marlboro red", r(null, "Marlboro Red", "Marlboro", 20.0, "pcs", null)));
    }

    static Map<String, List<Row>> allSets() {
        Map<String, List<Row>> sets = new LinkedHashMap<>();
        sets.put("original126", MatchEval.evaluateAll("original126", MatchingEvaluationExtendedTest.asEvalCases(), MatchingEvaluationExtendedTest.CATALOG));
        sets.put("v2-tuning", MatchEval.evaluateAll("v2-tuning", TUNING, CATALOG));
        sets.put("v2-holdout", MatchEval.evaluateAll("v2-holdout", MatchingHoldoutCases.CASES, CATALOG));
        return sets;
    }

    static void write(String file, List<Row> rows) throws Exception {
        StringBuilder t = new StringBuilder(MatchEval.tsvHeader());
        rows.forEach(r -> t.append(MatchEval.tsv(r)));
        Path p = Path.of("target", file);
        Files.createDirectories(p.getParent());
        Files.writeString(p, t, StandardCharsets.UTF_8);
    }

    @Test
    void tuningSetHasAtLeastFortyNewCasesAndNoHarmfulResult() throws Exception {
        assertThat(TUNING).hasSizeGreaterThanOrEqualTo(40);
        assertThat(TUNING.stream().map(EvalCase::label).distinct().count()).isEqualTo(TUNING.size());
        List<Row> rows = MatchEval.evaluateAll("v2-tuning", TUNING, CATALOG);
        write("ai-matching-v2-tuning.tsv", rows);
        String s = MatchEval.summary("V2 TUNING SET (48 new cases)", rows);
        Files.writeString(Path.of("target", "ai-matching-v2-tuning-summary.txt"), s, StandardCharsets.UTF_8);
        System.out.println(s);
        assertThat(rows).as("failing rows").noneMatch(r -> r.verdict().failure());
    }

    @Test
    void holdoutSetIsMeasuredSeparatelyAndHasNoHarmfulResult() throws Exception {
        assertThat(MatchingHoldoutCases.CASES).hasSizeGreaterThanOrEqualTo(30);
        assertThat(MatchingHoldoutCases.CASES.stream().map(EvalCase::label).filter(l -> TUNING.stream().anyMatch(t -> t.label().equals(l)))).isEmpty();
        List<Row> rows = MatchEval.evaluateAll("v2-holdout", MatchingHoldoutCases.CASES, CATALOG);
        write("ai-matching-v2-holdout.tsv", rows);
        String s = MatchEval.summary("V2 HOLDOUT SET (evaluated after tuning)", rows);
        Files.writeString(Path.of("target", "ai-matching-v2-holdout-summary.txt"), s, StandardCharsets.UTF_8);
        System.out.println(s);
        // safety properties only: misses are reported, not hidden; a harmful decision fails the build
        int harmful = MatchEval.count(rows, MatchEval.Verdict.WRONG_CONFIDENT) + MatchEval.count(rows, MatchEval.Verdict.FALSE_POSITIVE)
                + MatchEval.count(rows, MatchEval.Verdict.OVERCONFIDENT_AMBIGUOUS) + MatchEval.count(rows, MatchEval.Verdict.INCOMPATIBLE_STRONG_SUGGESTION);
        assertThat(harmful).as("harmful holdout results").isZero();
    }

    @Test
    void publishedTotalsAreRecomputedFromTheRawRows() throws Exception {
        Map<String, List<Row>> sets = allSets();
        Path json = Path.of("target", "ai-matching-results.json");
        Files.writeString(json, MatchEval.json(sets), StandardCharsets.UTF_8);
        StringBuilder all = new StringBuilder(MatchEval.tsvHeader());
        StringBuilder sum = new StringBuilder();
        for (var e : sets.entrySet()) {
            e.getValue().forEach(r -> all.append(MatchEval.tsv(r)));
            sum.append(MatchEval.summary(e.getKey().toUpperCase(), e.getValue())).append('\n');
        }
        Files.writeString(Path.of("target", "ai-matching-results.tsv"), all, StandardCharsets.UTF_8);
        Files.writeString(Path.of("target", "ai-matching-results-summary.txt"), sum, StandardCharsets.UTF_8);
        // read the raw rows back from the file and recompute every published number
        List<Row> reread = MatchEval.parseTsv(Files.readString(Path.of("target", "ai-matching-results.tsv"), StandardCharsets.UTF_8));
        for (var e : sets.entrySet()) {
            List<Row> fromFile = reread.stream().filter(r -> r.set().equals(e.getKey())).toList();
            assertThat(fromFile).hasSameSizeAs(e.getValue());
            var a = MatchEval.metrics(fromFile);
            var b = MatchEval.metrics(e.getValue());
            assertThat(a.keySet()).isEqualTo(b.keySet());
            for (String k : a.keySet()) assertThat(a.get(k)).as(e.getKey() + " / " + k).containsExactly(b.get(k));
            // every case is counted in exactly one verdict, and denominators add up
            assertThat(java.util.Arrays.stream(MatchEval.Verdict.values()).mapToInt(v -> MatchEval.count(fromFile, v)).sum()).isEqualTo(fromFile.size());
            int known = a.get("known: correct confident match")[1];
            assertThat(a.get("known: correct confident match")[0] + a.get("known: wrong confident match")[0]
                    + a.get("known: right product only in the list (cashier chooses)")[0] + a.get("known: missed")[0]).isEqualTo(known);
        }
        assertThat(sets.get("original126")).hasSize(126);
        String j = Files.readString(json, StandardCharsets.UTF_8);
        assertThat(j).contains("\"original126\"", "\"v2-tuning\"", "\"v2-holdout\"");
    }
}
