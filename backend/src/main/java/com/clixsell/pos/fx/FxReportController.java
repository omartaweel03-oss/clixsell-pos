package com.clixsell.pos.fx;

import com.clixsell.pos.auth.CurrentUser;
import com.clixsell.pos.common.ValidationException;
import org.springframework.format.annotation.DateTimeFormat;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/**
 * MC6: foreign cash report for the Store Admin (under /api/reports: Store Admin only). Revenue stays in ILS (the amount
 * due); the report adds what was received in each currency, its ILS value at the locked rates, the ILS change paid, the
 * ILS refunds of those sales and the counted differences of closed shifts per currency.
 * <pre>GET /api/reports/fx?from=YYYY-MM-DD&amp;to=YYYY-MM-DD   (completion / closing day, both inclusive)</pre>
 */
@RestController
public class FxReportController {

    private final JdbcTemplate db;

    public FxReportController(JdbcTemplate db) {
        this.db = db;
    }

    public record CurrencyLine(String currency, int sales, String tendered, String convertedIls, String revenueIls, String changeIls,
                               int manualRateSales, int automaticRateSales, String refundedIls, int closedShifts,
                               String countedDifference) {
    }

    public record FxReport(String from, String to, List<CurrencyLine> currencies, String totalRevenueIls, String totalChangeIls) {
    }

    @GetMapping("/api/reports/fx")
    public FxReport report(@AuthenticationPrincipal CurrentUser user,
                           @RequestParam @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate from,
                           @RequestParam @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate to) {
        if (to.isBefore(from)) throw new ValidationException(Map.of("to", "The end date is before the start date"));
        if (to.toEpochDay() - from.toEpochDay() > 366) throw new ValidationException(Map.of("to", "At most one year"));
        long store = user.requireStoreId();
        String a = from.toString();
        String b = to.plusDays(1).toString();
        List<CurrencyLine> lines = new ArrayList<>();
        long revenue = 0, change = 0;
        for (String c : List.of("USD", "EUR", "JOD")) {
            Map<String, Object> s = db.queryForMap("""
                    SELECT COUNT(*) n, coalesce(sum(f.tendered_foreign_minor), 0) t, coalesce(sum(f.converted_ils_minor), 0) cv,
                           coalesce(sum(f.payable_ils_minor), 0) p, coalesce(sum(f.change_ils_minor), 0) ch,
                           coalesce(sum(f.rate_basis = 'MANUAL'), 0) m, coalesce(sum(f.rate_basis = 'POLICY_AUTO'), 0) au
                    FROM payment_fx f JOIN sales x ON x.sale_id = f.sale_id
                    WHERE f.store_id = ? AND f.currency = ? AND x.completed_at >= ? AND x.completed_at < ?""", store, c, a, b);
            long refunded = db.queryForObject("""
                    SELECT coalesce(sum(coalesce(r.refund_minor, CAST(round(r.refund_amount * 100) AS INTEGER))), 0)
                    FROM returns r JOIN payment_fx f ON f.sale_id = r.sale_id
                    WHERE f.store_id = ? AND f.currency = ? AND r.return_date >= ? AND r.return_date < ?""", Long.class, store, c, a, b);
            Map<String, Object> d = db.queryForMap("""
                    SELECT COUNT(*) n, coalesce(sum(c.difference_minor), 0) diff FROM shift_currency_cash c
                    JOIN cash_shifts s ON s.shift_id = c.shift_id
                    WHERE c.store_id = ? AND c.currency = ? AND s.status = 'CLOSED' AND s.closed_at >= ? AND s.closed_at < ?""", store, c, a, b);
            int n = ((Number) s.get("n")).intValue();
            int shifts = ((Number) d.get("n")).intValue();
            if (n == 0 && shifts == 0 && refunded == 0) continue;
            long p = FxService.num(s, "p");
            long ch = FxService.num(s, "ch");
            revenue += p;
            change += ch;
            lines.add(new CurrencyLine(c, n, FxMath.fromMinor(FxService.num(s, "t"), c), FxMath.fromMinor(FxService.num(s, "cv"), "ILS"),
                    FxMath.fromMinor(p, "ILS"), FxMath.fromMinor(ch, "ILS"), (int) FxService.num(s, "m"), (int) FxService.num(s, "au"),
                    FxMath.fromMinor(refunded, "ILS"), shifts, FxMath.fromMinor(FxService.num(d, "diff"), c)));
        }
        return new FxReport(a, to.toString(), lines, FxMath.fromMinor(revenue, "ILS"), FxMath.fromMinor(change, "ILS"));
    }
}
