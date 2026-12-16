package com.clixsell.pos.ai;

import java.util.List;

/**
 * What the AI read from the photo, after validation ({@link RecognitionParser}). Every text field is
 * untrusted product text (it may contain anything printed on a package): it is shown as plain text and only
 * used to search this store's own products. There is deliberately no price, cost, stock or product id here.
 *
 * @param certainty the model's own HIGH/MEDIUM/LOW label: a hint, not a calibrated probability
 */
public record Recognition(boolean product, String name, String nameEn, String brand, String category,
                          Double sizeValue, String sizeUnit, String flavor, String barcodeDigits,
                          String packaging, List<String> otherText, String certainty) {

    public boolean hasIdentity() {
        return notBlank(name) || notBlank(nameEn) || notBlank(brand) || notBlank(barcodeDigits);
    }

    private static boolean notBlank(String s) { return s != null && !s.isBlank(); }
}
