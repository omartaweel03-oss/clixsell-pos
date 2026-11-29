package com.clixsell.pos.fx;

import com.clixsell.pos.common.ConflictException;
import com.clixsell.pos.common.ValidationException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.math.BigDecimal;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Foreign cash at checkout (MC3). The customer pays the whole invoice with ONE foreign currency; change is ILS.
 * Every check runs BEFORE anything is written; the database repeats them (V10 triggers) as the last line of defence.
 * <ol>
 *   <li>the rate the cashier saw (appliedRateId) is still today's active rate — otherwise RATE_CHANGED</li>
 *   <li>a tracked shift with this currency initialized — otherwise SHIFT_REQUIRED / SHIFT_CURRENCY_NOT_INITIALIZED</li>
 *   <li>converted = floor(tendered × rate) in agorot covers the amount due (cash rounding included) — else underpaid</li>
 *   <li>the ILS change is a whole multiple of the store's smallest ILS unit — otherwise CHANGE_NOT_PAYABLE (no rounding)</li>
 *   <li>the drawer holds that ILS change — otherwise CHANGE_UNAVAILABLE</li>
 * </ol>
 */
@Component
public class FxCheckout {

    private final JdbcTemplate db;
    private final FxService fx;

    public FxCheckout(JdbcTemplate db, FxService fx) {
        this.db = db;
        this.fx = fx;
    }

    /** The locked conversion of one sale (also the API's "fx" object). Amounts are decimal strings. */
    public record Quote(String currency, long tenderedForeignMinor, String tendered, long appliedRateId, long ppm, String rate,
                        String basis, String rateBusinessDate, String sourceText, Long publishedRateId,
                        long convertedIlsMinor, long payableIlsMinor, long changeIlsMinor,
                        String converted, String payable, String change) {
    }

    public static boolean isForeign(String cashCurrency) {
        return cashCurrency != null && !"ILS".equals(cashCurrency);
    }

    /** Validates a foreign-cash payment against the server's own amount due; writes nothing. */
    public Quote quote(long storeId, Long shiftId, String currency, String tenderedText, Long appliedRateId, long payableMinor) {
        if (!FxService.FOREIGN.contains(currency)) {
            throw new ValidationException(Map.of("cashCurrency", "Cash is ILS, USD, EUR or JOD"));
        }
        if (tenderedText == null || tenderedText.isBlank()) {
            throw new ValidationException(Map.of("cashReceivedForeign", "Enter the " + currency + " amount received"));
        }
        long tendered = FxMath.toMinor(tenderedText.trim(), currency, "cashReceivedForeign");
        if (tendered > FxMath.MAX_FOREIGN_MINOR) {
            throw new ValidationException(Map.of("cashReceivedForeign", "The amount is too large"));
        }
        if (appliedRateId == null) {
            throw new ValidationException(Map.of("appliedRateId", "Send the rate shown to the customer"));
        }
        FxService.AppliedRate rate = fx.rateFor(storeId, currency);
        if (!rate.available()) {
            throw new ConflictException("RATE_UNAVAILABLE", "cashCurrency", "No " + currency + " rate can be used today ("
                    + rate.unavailableReason() + ")");
        }
        if (rate.appliedRateId() != appliedRateId.longValue()) {
            throw new ConflictException("RATE_CHANGED", "appliedRateId", "The " + currency + " rate changed to " + rate.rate()
                    + " (" + rate.sourceText() + "); show the new amount to the customer and confirm again");
        }
        if (shiftId == null) {
            throw new ConflictException("SHIFT_REQUIRED", null, "Foreign cash needs your open cash shift (each currency is counted)");
        }
        Integer initialized = db.queryForObject("SELECT COUNT(*) FROM shift_currency_cash WHERE shift_id = ? AND currency = ?",
                Integer.class, shiftId, currency);
        if (initialized == null || initialized == 0) {
            throw new ConflictException("SHIFT_CURRENCY_NOT_INITIALIZED", "cashCurrency", "Count the " + currency
                    + " in your drawer first (add the currency to your shift with its opening amount, 0 if none)");
        }
        long converted = FxMath.convertToIls(tendered, rate.ppm(), currency);
        if (converted < payableMinor) {
            throw new ValidationException(Map.of("cashReceivedForeign", tenderedText.trim() + " " + currency + " = "
                    + FxMath.fromMinor(converted, "ILS") + " ILS at " + rate.rate() + "; still to pay: "
                    + FxMath.fromMinor(payableMinor - converted, "ILS") + " ILS"));
        }
        long change = converted - payableMinor;
        int unit = fx.settings(storeId).ilsChangeUnitMinor();
        if (change % unit != 0) {
            Map<String, String> details = new LinkedHashMap<>();
            details.put("change", FxMath.fromMinor(change, "ILS"));
            details.put("changeUnit", FxMath.fromMinor(unit, "ILS"));
            throw new ConflictException("CHANGE_NOT_PAYABLE", "cashReceivedForeign", "The change " + FxMath.fromMinor(change, "ILS")
                    + " ILS cannot be paid with ILS coins (smallest unit " + FxMath.fromMinor(unit, "ILS")
                    + "). Nothing is rounded: take another amount or pay in ILS");
        }
        long drawer = ilsExpected(shiftId);
        if (change > drawer) {
            throw new ConflictException("CHANGE_UNAVAILABLE", "cashReceivedForeign", "The ILS change " + FxMath.fromMinor(change, "ILS")
                    + " is more than the ILS cash recorded in your drawer (" + FxMath.fromMinor(drawer, "ILS") + ")");
        }
        return new Quote(currency, tendered, FxMath.fromMinor(tendered, currency), rate.appliedRateId(), rate.ppm(), rate.rate(),
                rate.basis(), rate.businessDate(), rate.sourceText(), publishedRateId(rate.appliedRateId()), converted, payableMinor, change,
                FxMath.fromMinor(converted, "ILS"), FxMath.fromMinor(payableMinor, "ILS"), FxMath.fromMinor(change, "ILS"));
    }

    private Long publishedRateId(long appliedRateId) {
        return db.queryForObject("SELECT published_rate_id FROM store_applied_rates WHERE applied_rate_id = ?", Long.class, appliedRateId);
    }

    public long ilsExpected(long shiftId) {
        Long v = db.queryForObject("SELECT expected_minor FROM v_shift_cash_expected WHERE shift_id = ? AND currency = 'ILS'",
                Long.class, shiftId);
        return v == null ? 0 : v;
    }

    /** Writes the locked copy (the sale and its payment are already flushed in this transaction). */
    public void record(long saleId, long storeId, long shiftId, Quote q) {
        db.update("INSERT INTO payment_fx (sale_id, store_id, shift_id, currency, tendered_foreign_minor, applied_rate_id, ils_per_unit_ppm, "
                        + "rate_basis, rate_business_date, rate_source_text, published_rate_id, converted_ils_minor, payable_ils_minor, "
                        + "change_ils_minor, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", saleId, storeId, shiftId,
                q.currency(), q.tenderedForeignMinor(), q.appliedRateId(), q.ppm(), q.basis(), q.rateBusinessDate(),
                q.sourceText().length() > 200 ? q.sourceText().substring(0, 200) : q.sourceText(), q.publishedRateId(),
                q.convertedIlsMinor(), q.payableIlsMinor(), q.changeIlsMinor(), FxService.now());
    }

    /** The locked conversion of a completed foreign-cash sale, or null for an ILS sale. */
    public Quote locked(long saleId) {
        List<Map<String, Object>> r = db.queryForList("SELECT * FROM payment_fx WHERE sale_id = ?", saleId);
        if (r.isEmpty()) return null;
        Map<String, Object> f = r.get(0);
        String c = (String) f.get("currency");
        long tendered = FxService.num(f, "tendered_foreign_minor");
        long ppm = FxService.num(f, "ils_per_unit_ppm");
        long converted = FxService.num(f, "converted_ils_minor");
        long payable = FxService.num(f, "payable_ils_minor");
        long change = FxService.num(f, "change_ils_minor");
        Object pub = f.get("published_rate_id");
        return new Quote(c, tendered, FxMath.fromMinor(tendered, c), FxService.num(f, "applied_rate_id"), ppm, FxMath.ppmToRate(ppm),
                (String) f.get("rate_basis"), (String) f.get("rate_business_date"), (String) f.get("rate_source_text"),
                pub == null ? null : ((Number) pub).longValue(), converted, payable, change, FxMath.fromMinor(converted, "ILS"),
                FxMath.fromMinor(payable, "ILS"), FxMath.fromMinor(change, "ILS"));
    }

    /** Same foreign amount as the locked one (for an idempotent replay). */
    public static boolean sameTender(Quote locked, String currency, String tenderedText) {
        if (locked == null || !locked.currency().equals(currency) || tenderedText == null) return false;
        try {
            return new BigDecimal(tenderedText.trim()).compareTo(new BigDecimal(locked.tendered())) == 0;
        } catch (NumberFormatException e) {
            return false;
        }
    }
}
