package com.clixsell.pos.ai.match;

import com.clixsell.pos.ai.Recognition;
import com.clixsell.pos.product.BarcodeForms;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * Ranks the products of ONE store against what the AI read from a photo. Explainable, deterministic, no
 * learning: every candidate carries the reasons and conflicts behind its score.
 *
 * <p>Score (0-100, a ranking score, NOT a probability):
 * <ol>
 *   <li>a readable barcode equal to a product's barcode (or its UPC/EAN form) is decisive: 100;</li>
 *   <li>text: weighted word coverage both ways (photo words found in the product name, and product words found
 *       in the photo); weights are inverse document frequency over this store's catalogue, so words shared by
 *       many products ("juice", "500") count less than identity words (a brand); brand words count 1.5x;
 *       typos/spelling variants match through a bounded edit distance;</li>
 *   <li>size: same net content (0.5 L = 500 ml) adds evidence; a DIFFERENT size cuts the score below the
 *       "strong" level whatever the text similarity; a different pack count likewise;</li>
 *   <li>variant: different flavor/diet/fat words (strawberry vs vanilla, 3% vs 1%) cut the score;</li>
 *   <li>size NUMBER ("size 5", "مقاس 4", "No.5"): a different number is an explicit conflict; a number the
 *       product has but the photo does not show keeps the product below "strong" (missing, not matching);</li>
 *   <li>category agreement adds a little.</li>
 * </ol>
 * Candidates need real identity evidence (a non-generic word or the barcode) and a minimum score; the list is
 * never padded to five.
 */
public final class ProductMatcher {

    public static final int MAX_CANDIDATES = 5;
    static final int MIN_SCORE = 35;
    static final int STRONG = 75;
    static final int POSSIBLE = 55;

    /** One product of the signed-in store as stored in the database (authoritative price and stock). */
    public record CatalogItem(long productId, String name, String barcode, String category, String supplier,
                              double sellingPrice, int quantity) {
    }

    public enum Level { STRONG, POSSIBLE, WEAK }

    public record Candidate(CatalogItem product, int score, Level level, List<String> reasons, List<String> conflicts) {
    }

    public enum Outcome { MATCHED, AMBIGUOUS, NO_MATCH, INSUFFICIENT_INFO }

    public record Result(Outcome outcome, List<Candidate> candidates) {
    }

    private static final Map<String, Set<String>> CATEGORY_WORDS = Map.of(
            "dairy", Set.of("dairy", "milk", "cheese", "yogurt", "labneh", "البان", "الألبان", "حليب", "اجبان"),
            "drinks", Set.of("drinks", "drink", "beverages", "beverage", "juice", "water", "soda", "cola", "مشروبات", "عصائر"),
            "snacks", Set.of("snacks", "snack", "chips", "biscuits", "chocolate", "sweets", "candy", "تسالي", "حلويات"),
            "cleaning", Set.of("cleaning", "detergent", "household", "منظفات", "تنظيف"),
            "personalcare", Set.of("personal", "care", "personalcare", "cosmetics", "hygiene", "shampoo", "soap", "عنايه"),
            "bakery", Set.of("bakery", "bread", "مخبوزات", "خبز"),
            "canned", Set.of("canned", "cans", "معلبات"));

    private ProductMatcher() {
    }

    public static Result match(Recognition r, List<CatalogItem> catalog) {
        if (r == null || !r.product() || !r.hasIdentity()) return new Result(Outcome.INSUFFICIENT_INFO, List.of());

        // 1. barcode read from the package: decisive when it exists in THIS store
        List<Candidate> out = new ArrayList<>();
        Set<Long> byBarcode = new HashSet<>();
        if (r.barcodeDigits() != null) {
            Set<String> forms = new HashSet<>(BarcodeForms.candidates(r.barcodeDigits(), null));
            forms.add(r.barcodeDigits());
            for (CatalogItem p : catalog) {
                if (p.barcode() != null && forms.contains(p.barcode().trim())) {
                    out.add(new Candidate(p, 100, Level.STRONG, List.of("same barcode"), List.of()));
                    byBarcode.add(p.productId());
                }
            }
        }

        // 2. text, size, variant, category
        String sizeText = r.sizeValue() == null ? null : fmt(r.sizeValue()) + " " + r.sizeUnit();
        List<String> other = r.otherText() == null ? List.of() : r.otherText();
        // The name, flavour, size and brand describe the product. Other package text (slogans, ingredients, or
        // even instructions printed on purpose) is untrusted: it may only SUPPORT a product (product words found
        // in it), never dilute the score and never decide size or variant.
        ProductText.Parsed q = ProductText.parse(join(r.name(), r.nameEn(), r.flavor(), sizeText));
        List<String> brand = r.brand() == null ? List.of() : ProductText.parse(r.brand()).tokens();
        List<String> qTokens = new ArrayList<>(q.tokens());
        qTokens.addAll(brand);
        List<String> supportTokens = new ArrayList<>(qTokens);
        supportTokens.addAll(ProductText.parse(String.join(" ", other)).tokens());
        if (qTokens.isEmpty()) {
            // only a barcode was readable: it is either this store's product (above) or not in this store
            if (out.isEmpty()) return new Result(r.barcodeDigits() != null ? Outcome.NO_MATCH : Outcome.INSUFFICIENT_INFO, List.of());
            return new Result(outcome(out), List.copyOf(out));
        }

        Map<Long, ProductText.Parsed> parsed = new HashMap<>();
        Map<String, Integer> df = new HashMap<>();
        for (CatalogItem p : catalog) {
            ProductText.Parsed pp = ProductText.parse(p.name());
            parsed.put(p.productId(), pp);
            for (String t : new HashSet<>(pp.tokens())) df.merge(t, 1, Integer::sum);
        }
        int n = Math.max(1, catalog.size());
        // a brand written in two words on the package ("Kit Kat") and in one word in the store ("KitKat"): use the
        // joined word when only the joined form is known in this store's catalogue
        joinSplitWords(qTokens, df);

        // A barcode is read by the AI from the photo and can be misread. When the name on the package shares no
        // identity word with the product that owns that barcode, the two disagree: never decide alone, show the
        // product as a possibility and let the cashier choose.
        boolean barcodeDisagrees = false;
        for (int i = 0; i < out.size(); i++) {
            Candidate c = out.get(i);
            if (!sharesIdentity(qTokens, parsed.get(c.product().productId()).tokens())) {
                barcodeDisagrees = true;
                out.set(i, new Candidate(c.product(), BARCODE_NAME_CONFLICT, Level.POSSIBLE, c.reasons(),
                        List.of("barcode and name disagree: the photo's name does not match this product")));
            }
        }
        String qCategory = categoryKey(r.category());
        Set<String> brandSet = new HashSet<>(brand);

        for (CatalogItem p : catalog) {
            if (byBarcode.contains(p.productId())) continue;
            ProductText.Parsed pp = parsed.get(p.productId());
            if (pp.tokens().isEmpty()) continue;
            List<String> reasons = new ArrayList<>();
            List<String> conflicts = new ArrayList<>();

            double qw = 0, qhit = 0;
            boolean identity = false;
            Set<String> seen = new HashSet<>();
            for (String t : qTokens) {
                if (!seen.add(t)) continue;
                double w = weight(t, df, n) * (brandSet.contains(t) ? 1.5 : 1.0);
                double best = best(t, pp.tokens());
                qw += w;
                qhit += w * best;
                if (best > 0 && !ProductText.GENERIC.contains(t) && !t.startsWith("pct")) identity = true;
                if (best > 0 && brandSet.contains(t)) addOnce(reasons, "same brand");
            }
            if (!identity) continue;
            double pw = 0, phit = 0;
            for (String u : new HashSet<>(pp.tokens())) {
                double w = weight(u, df, n);
                pw += w;
                phit += w * best(u, supportTokens);
            }
            double score = 0.65 * (qw == 0 ? 0 : qhit / qw) + 0.35 * (pw == 0 ? 0 : phit / pw);
            reasons.add("name words in common");

            ProductText.Size a = q.size(), b = pp.size();
            if (a != null && b != null) {
                if (a.sameAmount(b) && a.packCount() == b.packCount()) {
                    score += 0.15;
                    reasons.add("same size " + b.label());
                } else if (a.sameDimension(b) && !a.sameAmount(b)) {
                    score *= 0.45;
                    conflicts.add("different size: photo " + a.label() + ", product " + b.label());
                } else if (a.packCount() != b.packCount()) {
                    score *= 0.6;
                    conflicts.add("different pack: photo " + a.label() + ", product " + b.label());
                } else {
                    score *= 0.8;
                    conflicts.add("size in a different unit");
                }
            }
            // size NUMBER (diaper size 3/4/5, spaghetti No.5): a known mismatch is a different product; a size number
            // the photo did not show is MISSING information, never a match on it (the cashier must check it)
            boolean designatorUnverified = false;
            String qd = q.designator(), pd = pp.designator();
            if (qd != null && pd != null) {
                if (qd.equals(pd)) {
                    score += 0.05;
                    reasons.add("same size number " + pd);
                } else {
                    score *= 0.45;
                    conflicts.add("different size number: photo " + qd + ", product " + pd);
                }
            } else if (pd != null) {
                designatorUnverified = true;
                reasons.add("size number " + pd + " not visible in the photo: check it");
            }
            Set<String> qv = variants(qTokens), pv = variants(pp.tokens());
            if (!qv.isEmpty() && !pv.isEmpty()) {
                Set<String> common = new HashSet<>(qv);
                common.retainAll(pv);
                if (common.isEmpty()) {
                    score *= 0.5;
                    conflicts.add("different variant: photo " + String.join("/", qv) + ", product " + String.join("/", pv));
                } else if (common.size() == qv.size() && common.size() == pv.size()) {
                    score += 0.05;
                    reasons.add("same variant " + String.join("/", common));
                } else {
                    score *= 0.8;
                    conflicts.add("variant partly different");
                }
            }
            // sugar variant: a product name WITHOUT diet/zero/light is the regular drink. A photo that says "diet" therefore
            // contradicts it (holdout run 1: "Sprite Diet" was matched to the regular Sprite with confidence)
            Set<String> qs = sugar(qTokens), ps = sugar(pp.tokens());
            if (!qs.isEmpty() && ps.isEmpty() && !pp.tokens().contains("regular")) {
                score *= 0.5;
                conflicts.add("photo says " + String.join("/", new java.util.TreeSet<>(qs)) + ", product is the regular one");
            }
            Set<String> qt = types(qTokens), pt = types(pp.tokens());
            if (!qt.isEmpty() && !pt.isEmpty() && java.util.Collections.disjoint(qt, pt)) {
                score *= 0.5;
                conflicts.add("different product type: photo " + String.join("/", new java.util.TreeSet<>(qt))
                        + ", product " + String.join("/", new java.util.TreeSet<>(pt)));
            }
            if (qCategory != null && qCategory.equals(categoryKey(p.category()))) {
                score += 0.05;
                reasons.add("same category");
            }
            int s = (int) Math.round(Math.max(0, Math.min(1, score)) * 100);
            if (s >= 100) s = 99; // 100 is reserved for a barcode match
            if (s < MIN_SCORE) continue;
            Level level = s >= STRONG && conflicts.isEmpty() && !designatorUnverified ? Level.STRONG
                    : s >= POSSIBLE ? Level.POSSIBLE : Level.WEAK;
            out.add(new Candidate(p, s, level, List.copyOf(reasons), List.copyOf(conflicts)));
        }
        out.sort(Comparator.comparingInt(Candidate::score).reversed()
                .thenComparing(c -> c.product().name().toLowerCase(Locale.ROOT)));
        List<Candidate> top = out.size() > MAX_CANDIDATES ? List.copyOf(out.subList(0, MAX_CANDIDATES)) : List.copyOf(out);
        // the photo contradicts itself (barcode of one product, name of another): the cashier always chooses
        Outcome o = outcome(top);
        if (barcodeDisagrees && o == Outcome.MATCHED) o = Outcome.AMBIGUOUS;
        return new Result(o, top);
    }

    /** Score of a barcode match whose product name disagrees with the photo (POSSIBLE, never STRONG). */
    static final int BARCODE_NAME_CONFLICT = 60;

    private static boolean sharesIdentity(List<String> qTokens, List<String> productTokens) {
        for (String t : qTokens) {
            if (ProductText.GENERIC.contains(t) || t.startsWith("pct")) continue;
            if (best(t, productTokens) > 0) return true;
        }
        return false;
    }

    static Outcome outcome(List<Candidate> top) {
        if (top.isEmpty()) return Outcome.NO_MATCH;
        Candidate first = top.get(0);
        // clear = no second product close behind AND no second product that itself scores as high as a strong match
        // (e.g. "Galaxy chocolate" with both the plain and the caramel bar in stock): then the cashier chooses
        boolean clear = top.size() == 1
                || (top.get(1).score() <= first.score() - 15 && top.get(1).score() < STRONG);
        if (first.level() == Level.STRONG && clear) return Outcome.MATCHED;
        return Outcome.AMBIGUOUS;
    }

    static void joinSplitWords(List<String> tokens, Map<String, Integer> df) {
        for (int i = 0; i + 1 < tokens.size(); i++) {
            String a = tokens.get(i), b = tokens.get(i + 1);
            if (a.length() < 2 || b.length() < 2 || df.containsKey(a) || df.containsKey(b)) continue;
            if (!a.chars().allMatch(Character::isLetter) || !b.chars().allMatch(Character::isLetter)) continue;
            String joined = a + b;
            if (df.containsKey(joined)) {
                tokens.set(i, joined);
                tokens.remove(i + 1);
            }
        }
    }

    private static double weight(String t, Map<String, Integer> df, int n) {
        double idf = Math.log(1.0 + (double) n / (1 + df.getOrDefault(t, 0)));
        if (ProductText.GENERIC.contains(t)) idf *= 0.3;
        if (t.length() <= 1) idf *= 0.3;
        return Math.max(0.05, idf);
    }

    private static double best(String t, List<String> tokens) {
        double best = 0;
        for (String u : tokens) {
            best = Math.max(best, ProductText.similarity(t, u));
            if (best == 1.0) break;
        }
        return best;
    }

    private static Set<String> variants(List<String> tokens) {
        Set<String> v = new HashSet<>();
        for (String t : tokens) if (ProductText.VARIANTS.contains(t) || t.startsWith("pct")) v.add(t);
        return v;
    }

    static final Set<String> SUGAR = Set.of("diet", "zero", "light", "lite");

    private static Set<String> sugar(List<String> tokens) {
        Set<String> v = new HashSet<>();
        for (String t : tokens) if (SUGAR.contains(t)) v.add(t);
        return v;
    }

    private static Set<String> types(List<String> tokens) {
        Set<String> v = new HashSet<>();
        for (String t : tokens) if (ProductText.TYPES.contains(t)) v.add(t);
        return v;
    }

    static String categoryKey(String c) {
        if (c == null) return null;
        String norm = ProductText.normalize(c).replace(" ", "");
        String spaced = ProductText.normalize(c);
        for (Map.Entry<String, Set<String>> e : CATEGORY_WORDS.entrySet()) {
            if (e.getKey().equals(norm)) return e.getKey();
            for (String w : spaced.split(" ")) {
                if (e.getValue().contains(w) || e.getValue().contains(ProductText.normalize(w))) return e.getKey();
            }
        }
        return null;
    }

    private static void addOnce(List<String> l, String s) {
        if (!l.contains(s)) l.add(s);
    }

    private static String join(String... s) {
        StringBuilder b = new StringBuilder();
        for (String x : s) if (x != null && !x.isBlank()) b.append(' ').append(x);
        return b.toString();
    }

    private static String fmt(double v) {
        return v == Math.rint(v) ? String.valueOf((long) v) : String.valueOf(v);
    }
}
