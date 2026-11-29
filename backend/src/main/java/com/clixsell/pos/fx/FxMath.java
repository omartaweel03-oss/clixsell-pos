package com.clixsell.pos.fx;

import com.clixsell.pos.common.ValidationException;

import java.math.BigDecimal;
import java.math.BigInteger;
import java.math.RoundingMode;
import java.util.Map;

/**
 * Exact money arithmetic for foreign cash (no binary floating point anywhere):
 * amounts are whole minor units of their currency (ILS/USD/EUR 2 decimals, JOD 3); rates are whole
 * "ILS per 1 foreign unit × 1,000,000" (ppm). The same formulas are enforced by V10's CHECKs.
 */
public final class FxMath {

    public static final long PPM = 1_000_000L;
    public static final long MAX_FOREIGN_MINOR = 1_000_000_000L;
    public static final long MAX_RATE_PPM = 10_000_000L;

    private FxMath() {
    }

    public static int minorUnits(String currency) {
        return switch (currency) {
            case "ILS", "USD", "EUR" -> 2;
            case "JOD" -> 3;
            default -> throw new ValidationException(Map.of("currency", "Unsupported currency " + currency));
        };
    }

    public static boolean isForeign(String currency) {
        return "USD".equals(currency) || "EUR".equals(currency) || "JOD".equals(currency);
    }

    /** A decimal text (e.g. "100.00" or "70.125") as minor units; refused if it has more decimals than the currency. */
    public static long toMinor(String amount, String currency, String field) {
        BigDecimal v;
        try {
            v = new BigDecimal(amount == null ? "" : amount.trim());
        } catch (NumberFormatException e) {
            throw new ValidationException(Map.of(field, "Enter an amount such as 100.00"));
        }
        int scale = minorUnits(currency);
        if (v.signum() <= 0) throw new ValidationException(Map.of(field, "The amount must be more than zero"));
        if (v.stripTrailingZeros().scale() > scale) {
            throw new ValidationException(Map.of(field, currency + " has at most " + scale + " decimals"));
        }
        BigInteger minor = v.movePointRight(scale).toBigIntegerExact();
        if (minor.compareTo(BigInteger.valueOf(MAX_FOREIGN_MINOR)) > 0) throw new ValidationException(Map.of(field, "The amount is too large"));
        return minor.longValueExact();
    }

    public static String fromMinor(long minor, String currency) {
        return BigDecimal.valueOf(minor, minorUnits(currency)).toPlainString();
    }

    /** A rate text "3.20" (ILS per 1 unit, at most 6 decimals) as ppm. */
    public static long rateToPpm(String rate, String field) {
        BigDecimal v;
        try {
            v = new BigDecimal(rate == null ? "" : rate.trim());
        } catch (NumberFormatException e) {
            throw new ValidationException(Map.of(field, "Enter a rate such as 3.6420"));
        }
        if (v.signum() <= 0 || v.stripTrailingZeros().scale() > 6) throw new ValidationException(Map.of(field, "A rate is positive, at most 6 decimals"));
        BigInteger ppm = v.movePointRight(6).toBigIntegerExact();
        if (ppm.compareTo(BigInteger.valueOf(MAX_RATE_PPM)) > 0) throw new ValidationException(Map.of(field, "The rate is out of range"));
        return ppm.longValueExact();
    }

    /** Published value for quotedUnits foreign units → ppm per ONE unit (exact; refused if not exact to 6 decimals). */
    public static long publishedToPpm(String sourceValue, int quotedUnits) {
        BigDecimal perUnit = new BigDecimal(sourceValue.trim()).divide(BigDecimal.valueOf(quotedUnits));
        return perUnit.movePointRight(6).setScale(0, RoundingMode.UNNECESSARY).longValueExact();
    }

    public static String ppmToRate(long ppm) {
        BigDecimal r = BigDecimal.valueOf(ppm, 6).stripTrailingZeros();
        return r.scale() < 2 ? r.setScale(2).toPlainString() : r.toPlainString();
    }

    /** floor(foreign × rate) in agorot: tendered × ppm × 100 / (10^6 × 10^units). Bounds keep it inside 64 bits. */
    public static long convertToIls(long foreignMinor, long ppm, String currency) {
        long divisor = PPM * (minorUnits(currency) == 3 ? 1000 : 100);
        return Math.multiplyExact(Math.multiplyExact(foreignMinor, ppm), 100L) / divisor;
    }

    /** Published rate minus a margin in basis points, rounded down (the store never pays more than the reference). */
    public static long applyMargin(long publishedPpm, int marginBps) {
        return publishedPpm * (10_000 - marginBps) / 10_000;
    }
}
