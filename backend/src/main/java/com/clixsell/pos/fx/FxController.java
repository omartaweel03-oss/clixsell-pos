package com.clixsell.pos.fx;

import com.clixsell.pos.auth.CurrentUser;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.util.List;
import java.util.Map;

/**
 * Foreign cash exchange rates. The store always comes from the logged-in user.
 *
 * <pre>
 * GET  /api/fx/rates                   store users   today's applied rate per accepted currency (or why none)
 * GET  /api/fx/settings                Store Admin   time zone, ILS change unit, business date
 * PUT  /api/fx/settings                Store Admin   {businessTimezone, ilsChangeUnitMinor}
 * GET  /api/fx/policies                Store Admin   USD / EUR / JOD policies
 * PUT  /api/fx/policies/{currency}     Store Admin   {acceptCash, mode, marginBps, maxRateAgeDays, allowCachedOffline,
 *                                                     maxManualDeviationBps, expectedVersion}
 * POST /api/fx/rates/manual            Store Admin   {currency, rate, reason, confirmDeviation}
 * POST /api/fx/rates/{id}/withdraw     Store Admin   {reason}
 * GET  /api/fx/history?limit=          Store Admin   applied rates, published references, audit
 * </pre>
 * Published reference rates are recorded only by the provider component (disabled until the provider is verified).
 */
@RestController
public class FxController {

    private final FxService fx;

    public FxController(FxService fx) {
        this.fx = fx;
    }

    public record SettingsRequest(String businessTimezone, Integer ilsChangeUnitMinor) {
    }

    public record WithdrawRequest(String reason) {
    }

    public record Rates(String businessDate, int ilsChangeUnitMinor, List<FxService.AppliedRate> rates) {
    }

    @GetMapping("/api/fx/rates")
    public Rates rates(@AuthenticationPrincipal CurrentUser user) {
        long store = user.requireStoreId();
        FxService.Settings settings = fx.settings(store);
        return new Rates(settings.businessDate(), settings.ilsChangeUnitMinor(), fx.todaysRates(store));
    }

    @GetMapping("/api/fx/settings")
    public FxService.Settings settings(@AuthenticationPrincipal CurrentUser user) {
        return fx.settings(user.requireStoreId());
    }

    @PutMapping("/api/fx/settings")
    public FxService.Settings updateSettings(@AuthenticationPrincipal CurrentUser user, @RequestBody SettingsRequest r) {
        return fx.updateSettings(user.requireStoreId(), user.userId(), r == null ? null : r.businessTimezone(),
                r == null ? null : r.ilsChangeUnitMinor());
    }

    @GetMapping("/api/fx/policies")
    public List<FxService.Policy> policies(@AuthenticationPrincipal CurrentUser user) {
        return fx.policies(user.requireStoreId());
    }

    @PutMapping("/api/fx/policies/{currency}")
    public FxService.Policy updatePolicy(@AuthenticationPrincipal CurrentUser user, @PathVariable String currency,
                                         @RequestBody FxService.PolicyRequest r) {
        return fx.updatePolicy(user.requireStoreId(), user.userId(), currency,
                r == null ? new FxService.PolicyRequest(null, null, null, null, null, null, null) : r);
    }

    @PostMapping("/api/fx/rates/manual")
    public FxService.AppliedRate manual(@AuthenticationPrincipal CurrentUser user, @RequestBody FxService.ManualRequest r) {
        return fx.manualRate(user.requireStoreId(), user.userId(), r == null ? new FxService.ManualRequest(null, null, null, null) : r);
    }

    @PostMapping("/api/fx/rates/{id}/withdraw")
    public Map<String, Object> withdraw(@AuthenticationPrincipal CurrentUser user, @PathVariable long id, @RequestBody WithdrawRequest r) {
        fx.withdraw(user.requireStoreId(), user.userId(), id, r == null ? null : r.reason());
        return Map.of("withdrawn", id);
    }

    @GetMapping("/api/fx/history")
    public Map<String, Object> history(@AuthenticationPrincipal CurrentUser user, @RequestParam(defaultValue = "100") int limit) {
        return fx.history(user.requireStoreId(), Math.max(1, Math.min(limit, 500)));
    }
}
