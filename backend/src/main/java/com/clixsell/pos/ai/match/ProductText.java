package com.clixsell.pos.ai.match;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Text normalization for product matching (Arabic and English supermarket names). Pure functions, no I/O.
 *
 * <ul>
 *   <li>lower case, punctuation to spaces, collapsed whitespace;</li>
 *   <li>Arabic-Indic and Persian digits to 0-9, Arabic decimal comma to '.';</li>
 *   <li>Arabic: diacritics and tatweel removed, أ إ آ ٱ → ا, ة → ه, ى → ي, ؤ → و, ئ → ي;</li>
 *   <li>net contents parsed to a canonical size (ml, g or pieces): 0.5 L = 500 ml, 1 kg = 1000 g, 6x330ml;</li>
 *   <li>words mapped to a shared concept key across languages (حليب = milk), so mixed-language names match.</li>
 * </ul>
 */
public final class ProductText {

    /** A parsed net content in a canonical unit. */
    public record Size(double value, String unit, int packCount) {
        public boolean sameDimension(Size o) { return o != null && unit.equals(o.unit); }

        public boolean sameAmount(Size o) {
            return sameDimension(o) && Math.abs(value - o.value) <= 0.02 * Math.max(value, o.value);
        }

        public String label() {
            String v = value == Math.rint(value) ? String.valueOf((long) value) : String.valueOf(value);
            return (packCount > 1 ? packCount + "x" : "") + v + " " + unit;
        }
    }

    /**
     * A normalized product description: concept tokens, an optional size and an optional SIZE NUMBER (designator)
     * such as diaper "size 5", "مقاس 4" or spaghetti "No.5". The designator is a product identity attribute: two
     * products with different size numbers are different products, whatever their names share.
     */
    public record Parsed(List<String> tokens, Size size, String designator) {
        public Parsed(List<String> tokens, Size size) {
            this(tokens, size, null);
        }
    }

    private static final Map<String, Double> UNIT_FACTORS = Map.ofEntries(
            Map.entry("ml", 1.0), Map.entry("mls", 1.0), Map.entry("millilitre", 1.0), Map.entry("milliliter", 1.0),
            Map.entry("cl", 10.0), Map.entry("l", 1000.0), Map.entry("lt", 1000.0), Map.entry("ltr", 1000.0),
            Map.entry("liter", 1000.0), Map.entry("litre", 1000.0), Map.entry("liters", 1000.0), Map.entry("litres", 1000.0),
            Map.entry("مل", 1.0), Map.entry("ملل", 1.0), Map.entry("ملي", 1.0), Map.entry("مليلتر", 1.0),
            Map.entry("لتر", 1000.0), Map.entry("ليتر", 1000.0), Map.entry("ل", 1000.0),
            Map.entry("g", 1.0), Map.entry("gr", 1.0), Map.entry("gm", 1.0), Map.entry("gram", 1.0), Map.entry("grams", 1.0),
            Map.entry("kg", 1000.0), Map.entry("kilo", 1000.0), Map.entry("kgs", 1000.0),
            Map.entry("غ", 1.0), Map.entry("غم", 1.0), Map.entry("غرام", 1.0), Map.entry("جم", 1.0), Map.entry("جرام", 1.0),
            Map.entry("كغ", 1000.0), Map.entry("كغم", 1000.0), Map.entry("كجم", 1000.0), Map.entry("كيلو", 1000.0),
            Map.entry("pcs", 1.0), Map.entry("pc", 1.0), Map.entry("pieces", 1.0), Map.entry("piece", 1.0),
            Map.entry("حبه", 1.0), Map.entry("حبات", 1.0), Map.entry("قطعه", 1.0), Map.entry("قطع", 1.0),
            Map.entry("portions", 1.0), Map.entry("portion", 1.0));

    private static final Set<String> VOLUME = Set.of("ml", "mls", "millilitre", "milliliter", "cl", "l", "lt", "ltr",
            "liter", "litre", "liters", "litres", "مل", "ملل", "ملي", "مليلتر", "لتر", "ليتر", "ل");
    private static final Set<String> COUNT = Set.of("pcs", "pc", "pieces", "piece", "حبه", "حبات", "قطعه", "قطع",
            "portions", "portion");

    /** "size 5", "مقاس ٥", "No.5", "n 5", "number 3": a size NUMBER, not a quantity (1-2 digits). */
    private static final Pattern DESIGNATOR = Pattern.compile(
            "(?:^|\\s)(?:size|sz|مقاس|مقياس|نمره|رقم|no|n|number|num)\\s+(\\d{1,2})(?=\\s|$)");
    /** "x 52" / "× 10" without a unit, "pack of 40", "6 pack": a piece count (or the pack count of a unit size). */
    private static final Pattern BARE_COUNT = Pattern.compile(
            "(?:^|\\s)(?:[x×*]\\s*(\\d{1,4})|pack\\s+of\\s+(\\d{1,4})|(\\d{1,3})\\s+(?:pack|packs|pk))(?=\\s|$)");

    private static final Pattern SIZE = Pattern.compile(
            "(?:(\\d{1,3})\\s*[x×*]\\s*)?(\\d+(?:\\.\\d+)?)\\s*([a-z\\u0600-\\u06FF]{1,11})(?=\\s|$)");
    private static final Pattern PERCENT = Pattern.compile("(\\d+(?:\\.\\d+)?)\\s*%");

    /** Words that say little about WHICH product it is. They still count, with a low weight. */
    static final Set<String> GENERIC = Set.of("new", "pack", "size", "family", "extra", "original", "classic", "premium",
            "natural", "fresh", "product", "bottle", "can", "box", "bag", "the", "and", "with", "of", "for", "flavour",
            "flavor", "taste", "جديد", "عبوه", "حجم", "عائلي", "اصلي", "طبيعي", "طازج", "منتج", "علبه", "زجاجه", "كيس",
            "مع", "من", "بطعم", "نكهه", "و");

    /** Cross-language concepts (normalized Arabic → English key). */
    static final Map<String, String> CONCEPTS = Map.ofEntries(
            Map.entry("حليب", "milk"), Map.entry("مياه", "water"), Map.entry("ماء", "water"), Map.entry("عصير", "juice"),
            Map.entry("زيت", "oil"), Map.entry("ارز", "rice"), Map.entry("سكر", "sugar"), Map.entry("شاي", "tea"),
            Map.entry("قهوه", "coffee"), Map.entry("جبنه", "cheese"), Map.entry("جبن", "cheese"), Map.entry("لبن", "yogurt"),
            Map.entry("زبادي", "yogurt"), Map.entry("لبنه", "labneh"), Map.entry("خبز", "bread"), Map.entry("شامبو", "shampoo"),
            Map.entry("صابون", "soap"), Map.entry("شوكولاته", "chocolate"), Map.entry("شوكولا", "chocolate"),
            Map.entry("شيبس", "chips"), Map.entry("كولا", "cola"), Map.entry("برتقال", "orange"), Map.entry("تفاح", "apple"),
            Map.entry("فراوله", "strawberry"), Map.entry("فانيلا", "vanilla"), Map.entry("ليمون", "lemon"),
            Map.entry("مانجو", "mango"), Map.entry("موز", "banana"), Map.entry("نعنع", "mint"), Map.entry("دجاج", "chicken"),
            Map.entry("تونه", "tuna"), Map.entry("منظف", "detergent"), Map.entry("جل", "gel"), Map.entry("استحمام", "shower"),
            Map.entry("معجون", "paste"), Map.entry("اسنان", "teeth"), Map.entry("حفاضات", "diapers"), Map.entry("محارم", "tissues"),
            Map.entry("ملح", "salt"), Map.entry("طحين", "flour"), Map.entry("معكرونه", "pasta"), Map.entry("بسكويت", "biscuits"),
            Map.entry("كامل", "full"), Map.entry("الدسم", "fat"), Map.entry("دسم", "fat"), Map.entry("قليل", "low"),
            Map.entry("خالي", "free"), Map.entry("دايت", "diet"), Map.entry("زيرو", "zero"), Map.entry("غازيه", "soda"),
            Map.entry("بيبسي", "pepsi"), Map.entry("كوكاكولا", "cocacola"), Map.entry("نسكافيه", "nescafe"),
            Map.entry("تنوفا", "tnuva"), Map.entry("الجنيدي", "aljunaidi"), Map.entry("جنيدي", "aljunaidi"),
            Map.entry("نيفيا", "nivea"), Map.entry("دوف", "dove"), Map.entry("فيري", "fairy"), Map.entry("كلوركس", "clorox"),
            Map.entry("بامبرز", "pampers"), Map.entry("هاينز", "heinz"), Map.entry("كيتشب", "ketchup"),
            Map.entry("مايونيز", "mayonnaise"), Map.entry("نوتيلا", "nutella"), Map.entry("مارلبورو", "marlboro"),
            Map.entry("بطاطا", "potato"), Map.entry("فول", "beans"), Map.entry("مدمس", "fava"), Map.entry("حمص", "chickpeas"), Map.entry("طماطم", "tomato"),
            Map.entry("بندوره", "tomato"), Map.entry("زعتر", "zaatar"), Map.entry("زيتون", "olive"), Map.entry("عسل", "honey"),
            Map.entry("تمر", "dates"), Map.entry("ماجي", "maggi"), Map.entry("نودلز", "noodles"), Map.entry("شعيريه", "vermicelli"),
            Map.entry("milks", "milk"), Map.entry("juices", "juice"), Map.entry("chocolates", "chocolate"),
            Map.entry("yoghurt", "yogurt"), Map.entry("yogurts", "yogurt"), Map.entry("biscuit", "biscuits"),
            Map.entry("cookies", "biscuits"), Map.entry("tissue", "tissues"), Map.entry("diaper", "diapers"),
            Map.entry("toothpaste", "teeth paste"), Map.entry("showergel", "shower gel"), Map.entry("crisps", "chips"),
            Map.entry("coke", "cocacola"), Map.entry("coca", "cocacola"),
            Map.entry("مسحوق", "powder"), Map.entry("بودره", "powder"), Map.entry("سائل", "liquid"),
            Map.entry("بخاخ", "spray"), Map.entry("عادي", "regular"), Map.entry("capsules", "capsule"),
            Map.entry("pods", "pod"), Map.entry("tablets", "tablet"));

    /** Variant words: two products that differ in one of these are different products (flavor, diet, fat). */
    static final Set<String> VARIANTS = Set.of("strawberry", "vanilla", "chocolate", "orange", "apple", "lemon", "mango",
            "banana", "mint", "peach", "cherry", "grape", "pineapple", "caramel", "honey", "diet", "zero", "light",
            "lite", "full", "low", "free", "spicy", "salted", "unsalted", "sweet", "menthol", "men", "women", "kids", "baby",
            "sensitive", "whitening", "original", "classic", "tomato", "cheese", "chicken", "bbq", "sour", "regular");

    /**
     * Product TYPE words: a powder is not a gel. They only CONTRADICT (both sides name a type and the types differ);
     * sharing one adds nothing, so a generic "shower gel" does not climb next to the branded one.
     */
    static final Set<String> TYPES = Set.of("powder", "gel", "liquid", "capsule", "pod", "tablet", "spray");

    private ProductText() {
    }

    public static String normalize(String s) {
        if (s == null) return "";
        StringBuilder b = new StringBuilder(s.length());
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c >= '٠' && c <= '٩') c = (char) ('0' + (c - '٠'));
            else if (c >= '۰' && c <= '۹') c = (char) ('0' + (c - '۰'));
            else if (c == '٫' || c == '٬') c = '.';
            else if (c >= 'ً' && c <= 'ٟ' || c == 'ٰ' || c == 'ـ') continue; // harakat, tatweel
            else if (c == 'أ' || c == 'إ' || c == 'آ' || c == 'ٱ') c = 'ا';
            else if (c == 'ة') c = 'ه';
            else if (c == 'ى') c = 'ي';
            else if (c == 'ؤ') c = 'و';
            else if (c == 'ئ') c = 'ي';
            b.append(c);
        }
        String t = b.toString().toLowerCase(Locale.ROOT);
        t = t.replaceAll("(\\d),(\\d)", "$1.$2");          // 0,5 L
        t = t.replaceAll("(\\d)([a-z\\u0600-\\u06FF%])", "$1 $2"); // 500ml -> 500 ml
        t = t.replaceAll("([a-z\\u0600-\\u06FF])(\\d)", "$1 $2");
        t = t.replaceAll("[^0-9a-z\\u0600-\\u06FF.%×*\\s]", " ");
        t = t.replaceAll("(?<!\\d)\\.|\\.(?!\\d)", " ");
        return t.replaceAll("\\s+", " ").trim();
    }

    public static Parsed parse(String... parts) {
        StringBuilder all = new StringBuilder();
        for (String p : parts) if (p != null && !p.isBlank()) all.append(' ').append(p);
        String t = normalize(all.toString());
        String designator = null;
        Matcher dm = DESIGNATOR.matcher(t);
        while (dm.find()) {
            if (unitFollows(t, dm.end())) continue;          // "size 50 ml" is a quantity, not a size number
            designator = String.valueOf(Integer.parseInt(dm.group(1)));
            t = (t.substring(0, dm.start()) + " " + t.substring(dm.end())).trim();
            break;
        }
        Integer bareCount = null;
        Matcher cm = BARE_COUNT.matcher(t);
        while (cm.find()) {
            if (unitFollows(t, cm.end())) continue;          // "6 x 330 ml" is a pack of a unit size (SIZE handles it)
            String before = t.substring(0, cm.start()).trim();
            if (cm.group(1) != null && !before.isEmpty() && Character.isDigit(before.charAt(before.length() - 1))) continue;
            String g = cm.group(1) != null ? cm.group(1) : cm.group(2) != null ? cm.group(2) : cm.group(3);
            int v = Integer.parseInt(g);
            if (v <= 0) continue;
            bareCount = v;
            t = (t.substring(0, cm.start()) + " " + t.substring(cm.end())).trim();
            break;
        }
        Size size = null;
        Matcher m = SIZE.matcher(t);
        StringBuilder rest = new StringBuilder();
        int last = 0;
        while (m.find()) {
            String unit = m.group(3);
            Double f = UNIT_FACTORS.get(unit);
            if (f == null) continue;
            double v = Double.parseDouble(m.group(2)) * f;
            int pack = m.group(1) == null ? 1 : Integer.parseInt(m.group(1));
            String canon = VOLUME.contains(unit) ? "ml" : COUNT.contains(unit) ? "pcs" : "g";
            if (size == null && v > 0) size = new Size(v, canon, Math.max(1, pack));
            rest.append(t, last, m.start()).append(' ');
            last = m.end();
        }
        rest.append(t.substring(last));
        if (bareCount != null) {
            if (size == null) size = new Size(bareCount, "pcs", 1);
            else if (size.packCount() == 1 && !"pcs".equals(size.unit())) size = new Size(size.value(), size.unit(), bareCount);
        }
        List<String> tokens = new ArrayList<>();
        Matcher pm = PERCENT.matcher(rest);
        while (pm.find()) tokens.add("pct" + pm.group(1).replaceAll("\\.0+$", ""));
        for (String w : PERCENT.matcher(rest).replaceAll(" ").split("\\s+")) {
            if (w.isEmpty() || w.matches("[\\d.×*x]+")) continue;
            String c = concept(w);
            for (String part : c.split(" ")) if (!part.isEmpty()) tokens.add(part);
        }
        return new Parsed(List.copyOf(tokens), size, designator);
    }

    private static boolean unitFollows(String t, int end) {
        String rest = t.substring(end).trim();
        if (rest.isEmpty()) return false;
        int sp = rest.indexOf(' ');
        String next = sp < 0 ? rest : rest.substring(0, sp);
        return UNIT_FACTORS.containsKey(next);
    }

    static String concept(String w) {
        String c = CONCEPTS.get(w);
        if (c != null) return c;
        if (w.length() > 4 && w.startsWith("ال")) {          // definite article
            String bare = w.substring(2);
            return CONCEPTS.getOrDefault(bare, bare);
        }
        if (w.length() > 4 && w.startsWith("بال")) {
            String bare = w.substring(3);
            return CONCEPTS.getOrDefault(bare, bare);
        }
        if (w.length() > 4 && w.endsWith("s") && !w.endsWith("ss") && w.matches("[a-z]+")) return w.substring(0, w.length() - 1);
        return w;
    }

    /** 1.0 for equal words, else a Levenshtein similarity for words of 4+ letters, 0 below 0.8. */
    public static double similarity(String a, String b) {
        if (a.equals(b)) return 1.0;
        if (a.length() < 4 || b.length() < 4) return 0.0;
        if (a.startsWith("pct") || b.startsWith("pct")) return 0.0;
        int d = levenshtein(a, b);
        double sim = 1.0 - (double) d / Math.max(a.length(), b.length());
        return sim >= 0.8 ? sim * 0.9 : 0.0;
    }

    static int levenshtein(String a, String b) {
        int[] prev = new int[b.length() + 1], cur = new int[b.length() + 1];
        for (int j = 0; j <= b.length(); j++) prev[j] = j;
        for (int i = 1; i <= a.length(); i++) {
            cur[0] = i;
            for (int j = 1; j <= b.length(); j++) {
                int cost = a.charAt(i - 1) == b.charAt(j - 1) ? 0 : 1;
                cur[j] = Math.min(Math.min(cur[j - 1] + 1, prev[j] + 1), prev[j - 1] + cost);
            }
            int[] t = prev; prev = cur; cur = t;
        }
        return prev[b.length()];
    }
}
