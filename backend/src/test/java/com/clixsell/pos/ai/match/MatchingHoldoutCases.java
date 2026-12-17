package com.clixsell.pos.ai.match;

import com.clixsell.pos.ai.Recognition;
import com.clixsell.pos.ai.match.MatchEval.EvalCase;

import java.util.ArrayList;
import java.util.List;

import static com.clixsell.pos.ai.match.MatchingEvaluationV2Test.bc;
import static com.clixsell.pos.ai.match.MatchingEvaluationV2Test.bcName;
import static com.clixsell.pos.ai.match.MatchingEvaluationV2Test.r;

/**
 * HOLDOUT set: written and committed BEFORE the matcher tuning for the V2 cases was run, and evaluated after the
 * tuning was frozen. Disclosure: the same person wrote the matcher and these cases, so they are not blind; any
 * later change to the matcher that is re-measured on this set must be reported as reuse of the holdout.
 * Expectations here must not be edited to fit results.
 */
final class MatchingHoldoutCases {

    static final List<EvalCase> CASES = new ArrayList<>();

    static {
        CASES.add(EvalCase.one("diaper", "H1 huggies size 4 arabic", r("حفاضات هجيز مقاس 4", null, "Huggies", 44.0, "pcs", null), 110));
        CASES.add(EvalCase.none("diaper", "H2 huggies size 5 not stocked", r(null, "Huggies diapers size 5", "Huggies", 40.0, "pcs", null)));
        CASES.add(EvalCase.one("diaper", "H3 molfix size ٣ arabic digit", r("حفاضات مولفيكس مقاس ٣", null, null, 56.0, "pcs", null), 202));
        CASES.add(EvalCase.none("diaper", "H4 fine size 3 not stocked", r(null, "Fine Baby diapers size 3", "Fine", 56.0, "pcs", null)));
        CASES.add(EvalCase.one("diaper", "H5 pampers baby-dry size 4 x46", r(null, "Pampers Baby-Dry diapers size 4", "Pampers", 46.0, "pcs", null), 40));
        CASES.add(EvalCase.amb("multipack", "H6 coca-cola ٣٣٠ مل single (duplicate product)", r("كوكا كولا ٣٣٠ مل", null, null, null, null, null), 8L, 141L));
        CASES.add(EvalCase.one("multipack", "H7 coca-cola 6 × 330 مل arabic", r("كوكا كولا 6 × 330 مل", null, null, null, null, null), 204));
        CASES.add(EvalCase.one("multipack", "H8 pepsi pack of 6 cans", r(null, "Pepsi pack of 6", "Pepsi", 330.0, "ml", null), 205));
        CASES.add(EvalCase.none("multipack", "H9 pepsi diet 6 pack not stocked", r(null, "Pepsi Diet 6 pack", "Pepsi", 330.0, "ml", "diet")));
        CASES.add(EvalCase.one("units", "H10 nescafe gold 0.2 kg", r(null, "Nescafe Gold", "Nescafe", 0.2, "kg", null), 19));
        CASES.add(EvalCase.one("units", "H11 pure life 0.6 L", r(null, "Nestle Pure Life water", "Nestle", 0.6, "l", null), 218));
        CASES.add(EvalCase.one("units", "H12 lipton ice tea peach 1500 ml", r(null, "Lipton Ice Tea", "Lipton", 1500.0, "ml", "peach"), 208));
        CASES.add(EvalCase.none("variant", "H13 lipton ice tea mango not stocked", r(null, "Lipton Ice Tea Mango", "Lipton", 1.5, "l", "mango")));
        CASES.add(EvalCase.one("diet", "H14 7up regular", r(null, "7UP regular", "7UP", 330.0, "ml", null), 117));
        CASES.add(EvalCase.none("diet", "H15 sprite diet not stocked (zero is)", r(null, "Sprite Diet", "Sprite", 330.0, "ml", "diet")));
        CASES.add(EvalCase.amb("duplicate", "H16 kinder bueno entered twice", r(null, "Kinder Bueno", "Kinder", 43.0, "g", null), 216L, 217L));
        CASES.add(EvalCase.one("type", "H17 tide powder arabic", r("مسحوق تايد", null, "Tide", 3.0, "kg", null), 211));
        CASES.add(EvalCase.none("type", "H18 tide liquid 1L not stocked", r(null, "Tide Liquid detergent", "Tide", 1.0, "l", null)));
        CASES.add(EvalCase.one("variant", "H19 fairy lemon 500 ml", r(null, "Fairy dishwashing liquid", "Fairy", 500.0, "ml", "lemon"), 38));
        CASES.add(EvalCase.none("variant", "H20 fairy lemon 1L not stocked", r(null, "Fairy dishwashing liquid", "Fairy", 1.0, "l", "lemon")));
        CASES.add(EvalCase.one("variant", "H21 head & shoulders menthol", r(null, "Head & Shoulders Shampoo Menthol", "Head & Shoulders", 400.0, "ml", null), 210));
        CASES.add(EvalCase.one("variant", "H22 head & shoulders classic", r(null, "Head & Shoulders Shampoo Classic", "Head & Shoulders", 400.0, "ml", null), 34));
        CASES.add(EvalCase.one("multipack", "H23 snickers single bar", r(null, "Snickers", "Mars", 50.0, "g", null), 103));
        CASES.add(EvalCase.one("units", "H24 mazola corn oil 1.5 L english", r(null, "Mazola Corn Oil", "Mazola", 1.5, "l", null), 220));
        CASES.add(EvalCase.one("units", "H25 bamba 80 g", r(null, "Bamba peanut snack", "Bamba", 80.0, "g", null), 31));
        CASES.add(EvalCase.none("unrelated", "H26 energizer AA batteries", r(null, "Energizer AA batteries", "Energizer", 4.0, "pcs", null)));
        CASES.add(EvalCase.none("unrelated", "H27 ولاعة", r("ولاعة", "Lighter", null, null, null, null)));
        CASES.add(EvalCase.one("barcode", "H28 barcode only, snickers 4 pack", bc("7290000000222"), 222));
        CASES.add(EvalCase.one("barcode", "H29 barcode + same-name duplicate", bcName("7290000000216", "Kinder Bueno"), 216));
        CASES.add(EvalCase.insufficient("insufficient", "H30 only a volume",
                new Recognition(true, null, null, null, null, 330.0, "ml", null, null, null, List.of(), "LOW")));
    }

    private MatchingHoldoutCases() {
    }
}
