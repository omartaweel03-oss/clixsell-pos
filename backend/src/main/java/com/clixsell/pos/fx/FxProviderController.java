package com.clixsell.pos.fx;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RestController;

import java.time.LocalDate;
import java.time.ZoneId;
import java.util.List;
import java.util.Map;

/**
 * System Admin (under /api/admin: SYSTEM_ADMIN only): the official reference rates provider.
 * <pre>
 * GET  /api/admin/fx/provider          whether the hourly schedule is enabled (clixsell.fx.provider.enabled)
 * POST /api/admin/fx/provider/fetch    fetch the Bank of Israel representative rates now (recorded as published)
 * </pre>
 */
@RestController
public class FxProviderController {

    private final BoiReferenceRates boi;

    public FxProviderController(BoiReferenceRates boi) {
        this.boi = boi;
    }

    @GetMapping("/api/admin/fx/provider")
    public Map<String, Object> status() {
        return Map.of("provider", "BOI", "scheduleEnabled", boi.enabled());
    }

    @PostMapping("/api/admin/fx/provider/fetch")
    public List<BoiReferenceRates.Fetched> fetch() {
        return boi.fetchNow(LocalDate.now(ZoneId.of("Asia/Jerusalem")));
    }
}
