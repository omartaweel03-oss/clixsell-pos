package com.clixsell.pos.ai.match;

import com.clixsell.pos.ai.Recognition;
import com.clixsell.pos.ai.match.ProductMatcher.CatalogItem;
import org.junit.jupiter.api.Test;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Deterministic evaluation of INVENTORY MATCHING only: hand-written "what the AI read" descriptions against a
 * realistic mixed Arabic/English supermarket catalogue with size, flavor and brand variants. It measures how well
 * the matcher picks the right store product from a correct description; it says NOTHING about how well Gemini
 * reads real photos (that needs a live evaluation with the owner's key). Results: target/ai-matching-evaluation.txt
 */
class MatchingEvaluationTest {

    static final List<CatalogItem> CATALOG = new ArrayList<>();

    static void add(long id, String name, String category) {
        CATALOG.add(new CatalogItem(id, name, String.format("729%010d", id), category, "Supplier", 5.0, 10));
    }

    static {
        add(1, "Tnuva Milk 3% 1L", "Dairy");
        add(2, "Tnuva Milk 1% 1L", "Dairy");
        add(3, "حليب الجنيدي كامل الدسم 1 لتر", "ألبان");
        add(4, "حليب الجنيدي قليل الدسم 1 لتر", "ألبان");
        add(5, "لبنة الجنيدي 500 غم", "ألبان");
        add(6, "Activia Yogurt Strawberry 125g", "Dairy");
        add(7, "Activia Yogurt Vanilla 125g", "Dairy");
        add(8, "Coca-Cola 330ml", "Drinks");
        add(9, "Coca-Cola 1.5L", "Drinks");
        add(10, "Coca-Cola Zero 330ml", "Drinks");
        add(11, "Pepsi 330ml", "Drinks");
        add(12, "Pepsi Diet 330ml", "Drinks");
        add(13, "مياه معدنية نبيعة 500 مل", "مشروبات");
        add(14, "مياه معدنية نبيعة 1.5 لتر", "مشروبات");
        add(15, "Almarai Orange Juice 1L", "Drinks");
        add(16, "Almarai Apple Juice 1L", "Drinks");
        add(17, "Almarai Mango Juice 1L", "Drinks");
        add(18, "Nescafe Classic 200g", "Coffee");
        add(19, "Nescafe Gold 200g", "Coffee");
        add(20, "شاي الربيع 100 كيس", "مشروبات ساخنة");
        add(21, "Lipton Yellow Label Tea 100 bags", "Hot drinks");
        add(22, "سكر أبيض 1 كغ", "Groceries");
        add(23, "أرز بسمتي 5 كغ", "Groceries");
        add(24, "Basmati Rice 1kg", "Groceries");
        add(25, "زيت زيتون فلسطيني 1 لتر", "Groceries");
        add(26, "Sunflower Oil 1.8L", "Groceries");
        add(27, "Nutella 350g", "Snacks");
        add(28, "Nutella 750g", "Snacks");
        add(29, "Lays Chips Salted 50g", "Snacks");
        add(30, "Lays Chips Cheese 50g", "Snacks");
        add(31, "Bamba Peanut Snack 80g", "Snacks");
        add(32, "Dove Shower Gel 500ml", "Personal care");
        add(33, "Dove Shampoo 400ml", "Personal care");
        add(34, "Head & Shoulders Shampoo Classic 400ml", "Personal care");
        add(35, "Nivea Men Shower Gel 250ml", "Personal care");
        add(36, "Colgate Toothpaste Whitening 100ml", "Personal care");
        add(37, "Colgate Toothpaste Sensitive 100ml", "Personal care");
        add(38, "Fairy Dishwashing Liquid Lemon 500ml", "Cleaning");
        add(39, "Clorox Bleach 1L", "Cleaning");
        add(40, "Pampers Diapers Size 4 x 46", "Baby");
        add(41, "محارم فاين 10 علب", "Household");
        add(42, "Heinz Ketchup 500g", "Groceries");
        add(43, "Heinz Mayonnaise 400ml", "Groceries");
        add(44, "معكرونة سباغيتي 500 غم", "Groceries");
        add(45, "Shower Gel 500ml", "Personal care");
        add(46, "Tuna in Sunflower Oil 160g", "Canned");
        add(47, "تونة بزيت دوار الشمس 160 غم", "معلبات");
        add(48, "Maggi Chicken Noodles 70g", "Groceries");
    }

    record Case(String label, Recognition rec, long expected) { // expected 0 = should not match strongly
    }

    static Recognition r(String name, String nameEn, String brand, Double size, String unit, String flavor) {
        return new Recognition(true, name, nameEn, brand, null, size, unit, flavor, null, null, List.of(), "HIGH");
    }

    static final List<Case> CASES = List.of(
            new Case("EN exact", r(null, "Tnuva Milk 3%", "Tnuva", 1.0, "l", null), 1),
            new Case("EN fat variant 1%", r(null, "Tnuva milk 1%", "Tnuva", 1.0, "l", null), 2),
            new Case("AR full fat", r("حليب كامل الدسم", null, "الجنيدي", 1.0, "l", null), 3),
            new Case("AR low fat", r("حليب قليل الدسم", "Low fat milk", "Al Junaidi", 1.0, "l", null), 4),
            new Case("AR labneh grams", r("لبنة", "Labneh", "الجنيدي", 500.0, "g", null), 5),
            new Case("yogurt strawberry", r(null, "Activia yogurt", "Activia", 125.0, "g", "strawberry"), 6),
            new Case("yogurt vanilla AR flavor", r("زبادي اكتيفيا", null, "Activia", 125.0, "g", "فانيلا"), 7),
            new Case("cola can", r(null, "Coca-Cola", "Coca-Cola", 330.0, "ml", null), 8),
            new Case("cola 1.5 L as 1500 ml", r(null, "Coca Cola", "Coca-Cola", 1500.0, "ml", null), 9),
            new Case("cola zero", r(null, "Coca-Cola Zero Sugar", "Coca-Cola", 330.0, "ml", null), 10),
            new Case("pepsi AR name", r("بيبسي", null, "Pepsi", 330.0, "ml", null), 11),
            new Case("pepsi diet", r(null, "Pepsi Diet", "Pepsi", 330.0, "ml", null), 12),
            new Case("water 0.5 L", r("مياه معدنية", "Mineral water", "نبيعة", 0.5, "l", null), 13),
            new Case("water 1.5 L", r("مياه معدنيه", null, "نبيعة", 1.5, "l", null), 14),
            new Case("juice orange AR", r("عصير برتقال", null, "Almarai", 1.0, "l", "برتقال"), 15),
            new Case("juice apple EN", r(null, "Apple juice", "Almarai", 1000.0, "ml", "apple"), 16),
            new Case("juice mango mixed", r("عصير مانجو", "Mango Juice", "المراعي", 1.0, "l", null), 17),
            new Case("nescafe classic", r(null, "Nescafe Classic instant coffee", "Nescafe", 200.0, "g", null), 18),
            new Case("nescafe gold typo", r(null, "Nescaffe Gold", "Nescafe", 200.0, "g", null), 19),
            new Case("tea AR", r("شاي الربيع", null, null, 100.0, "pcs", null), 20),
            new Case("lipton tea", r(null, "Lipton Yellow Label", "Lipton", 100.0, "pcs", null), 21),
            new Case("sugar 1000 g", r("سكر أبيض", "White sugar", null, 1000.0, "g", null), 22),
            new Case("basmati 5 kg AR", r("أرز بسمتي", "Basmati rice", null, 5.0, "kg", null), 23),
            new Case("basmati 1 kg EN", r(null, "Basmati Rice", null, 1.0, "kg", null), 24),
            new Case("olive oil", r("زيت زيتون", "Olive oil", null, 1.0, "l", null), 25),
            new Case("nutella 350", r(null, "Nutella", "Ferrero", 350.0, "g", null), 27),
            new Case("nutella 750", r(null, "Nutella hazelnut spread", "Ferrero", 750.0, "g", null), 28),
            new Case("chips cheese", r(null, "Lays chips", "Lay's", 50.0, "g", "cheese"), 30),
            new Case("dove shower gel", r(null, "Dove Shower Gel deeply nourishing", "Dove", 500.0, "ml", null), 32),
            new Case("dove shampoo", r(null, "Dove shampoo", "Dove", 400.0, "ml", null), 33),
            new Case("nivea men", r(null, "Nivea Men shower gel", "Nivea", 250.0, "ml", null), 35),
            new Case("colgate sensitive", r(null, "Colgate toothpaste", "Colgate", 100.0, "ml", "sensitive"), 37),
            new Case("fairy lemon", r(null, "Fairy washing up liquid lemon", "Fairy", 500.0, "ml", "lemon"), 38),
            new Case("clorox AR", r("كلوركس مبيض", null, "Clorox", 1.0, "l", null), 39),
            new Case("ketchup", r(null, "Tomato Ketchup", "Heinz", 500.0, "g", null), 42),
            new Case("spaghetti AR", r("معكرونة سباغيتي", "Spaghetti", null, 500.0, "g", null), 44),
            new Case("tuna AR", r("تونة", "Tuna in sunflower oil", null, 160.0, "g", null), 46),
            new Case("maggi", r(null, "Maggi noodles chicken", "Maggi", 70.0, "g", "chicken"), 48),
            new Case("NEG not in store: Red Bull", r(null, "Red Bull Energy Drink", "Red Bull", 250.0, "ml", null), 0),
            new Case("NEG not in store: Pringles", r(null, "Pringles Original", "Pringles", 165.0, "g", null), 0),
            new Case("NEG not in store: Ariel", r(null, "Ariel washing powder", "Ariel", 3.0, "kg", null), 0),
            new Case("NEG size not stocked: Coca-Cola 2.25L", r(null, "Coca-Cola", "Coca-Cola", 2.25, "l", null), 0));

    @Test
    void matchingQualityOnTheEvaluationSet() throws Exception {
        int positives = 0, top1 = 0, top5 = 0, negatives = 0, negOk = 0;
        StringBuilder report = new StringBuilder("label\texpected\ttop1\tscore\tlevel\toutcome\tin_top5\n");
        for (Case c : CASES) {
            var m = ProductMatcher.match(c.rec(), CATALOG);
            long first = m.candidates().isEmpty() ? 0 : m.candidates().get(0).product().productId();
            boolean inTop5 = m.candidates().stream().anyMatch(x -> x.product().productId() == c.expected());
            String level = m.candidates().isEmpty() ? "-" : m.candidates().get(0).level().name();
            int score = m.candidates().isEmpty() ? 0 : m.candidates().get(0).score();
            if (c.expected() == 0) {
                negatives++;
                boolean ok = m.candidates().stream().noneMatch(x -> x.level() == ProductMatcher.Level.STRONG);
                if (ok) negOk++;
            } else {
                positives++;
                if (first == c.expected()) top1++;
                if (inTop5) top5++;
            }
            report.append(c.label()).append('\t').append(c.expected()).append('\t').append(first).append('\t')
                    .append(score).append('\t').append(level).append('\t').append(m.outcome()).append('\t')
                    .append(c.expected() == 0 ? "-" : inTop5).append('\n');
        }
        double t1 = (double) top1 / positives, t5 = (double) top5 / positives;
        report.append(String.format("%nPOSITIVE CASES %d  TOP-1 %d (%.1f%%)  TOP-5 %d (%.1f%%)%nNEGATIVE CASES %d  "
                        + "without a STRONG candidate %d%nCATALOGUE %d products%n", positives, top1, 100 * t1, top5, 100 * t5,
                negatives, negOk, CATALOG.size()));
        Path out = Path.of("target", "ai-matching-evaluation.txt");
        Files.createDirectories(out.getParent());
        Files.writeString(out, report.toString(), StandardCharsets.UTF_8);
        System.out.println(report);
        assertThat(t1).as("top-1 accuracy").isGreaterThanOrEqualTo(0.85);
        assertThat(t5).as("top-5 accuracy").isGreaterThanOrEqualTo(0.95);
        assertThat(negOk).as("no strong match for products the store does not have").isEqualTo(negatives);
    }
}
