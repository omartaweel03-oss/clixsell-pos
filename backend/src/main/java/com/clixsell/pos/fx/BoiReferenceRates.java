package com.clixsell.pos.fx;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

import java.math.BigDecimal;
import java.net.ProxySelector;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.LocalDate;
import java.time.format.DateTimeParseException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * The Bank of Israel representative rates (official published reference), MC0. Format VERIFIED against genuine
 * responses on 2026-11-29 (fixtures in src/test/resources/fx/boi): CSV with exactly the header below, one row per
 * publication day; BASE_CURRENCY = the foreign currency, COUNTER_CURRENCY = ILS (value = ILS per unit), UNIT_MULT 0
 * (quoted per 1 unit; 1 / 2 would mean 10 / 100 units). Anything else is refused — nothing is guessed or invented.
 * <p>Every value is recorded exactly as published (FxService.recordPublished: a changed value for a recorded day is an
 * official correction = a new revision). Ordinary ILS sales never depend on this component; a failed fetch changes
 * nothing. The schedule runs only with {@code clixsell.fx.provider.enabled=true} (default false: outbound network
 * access of a store server is a deployment decision).
 */
@Component
public class BoiReferenceRates {

    private static final Logger log = LoggerFactory.getLogger(BoiReferenceRates.class);
    public static final String HEADER = "SERIES_CODE,FREQ,BASE_CURRENCY,COUNTER_CURRENCY,UNIT_MEASURE,DATA_TYPE,DATA_SOURCE,"
            + "TIME_COLLECT,CONF_STATUS,PUB_WEBSITE,UNIT_MULT,COMMENTS,TIME_PERIOD,OBS_VALUE,RELEASE_STATUS";
    private static final Pattern VALUE = Pattern.compile("^\\d{1,3}(\\.\\d{1,6})?$");
    private static final int MAX_BYTES = 200_000;

    private final FxService fx;
    private final boolean enabled;
    private final String baseUrl;
    private final int lookbackDays;
    private final HttpClient http;

    public BoiReferenceRates(FxService fx, @Value("${clixsell.fx.provider.enabled:false}") boolean enabled,
                             @Value("${clixsell.fx.provider.boi-url:https://edge.boi.gov.il/FusionEdgeServer/sdmx/v2/data/dataflow/BOI.STATISTICS/EXR/1.0/}")
                             String baseUrl,
                             @Value("${clixsell.fx.provider.lookback-days:10}") int lookbackDays) {
        this.fx = fx;
        this.enabled = enabled;
        this.baseUrl = baseUrl;
        this.lookbackDays = Math.max(1, Math.min(lookbackDays, 31));
        // the JVM's configured proxy (if any) and normal TLS verification: nothing is bypassed
        this.http = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(10)).proxy(ProxySelector.getDefault())
                .followRedirects(HttpClient.Redirect.NEVER).build();
    }

    /** One published observation. */
    public record Observation(String currency, LocalDate date, String value, int quotedUnits) {
    }

    /** Strict parser of one series response; throws IllegalArgumentException on anything unexpected. */
    public static List<Observation> parse(String currency, String csv) {
        if (!FxService.FOREIGN.contains(currency)) throw new IllegalArgumentException("currency " + currency);
        String[] lines = csv.replace("\r\n", "\n").strip().split("\n");
        if (lines.length == 0 || !HEADER.equals(lines[0].strip())) throw new IllegalArgumentException("unexpected header");
        List<Observation> out = new ArrayList<>();
        Map<LocalDate, String> seen = new LinkedHashMap<>();
        for (int i = 1; i < lines.length; i++) {
            String line = lines[i].strip();
            if (line.isEmpty()) continue;
            String[] f = line.split(",", -1);
            if (f.length != 15) throw new IllegalArgumentException("line " + (i + 1) + ": " + f.length + " fields");
            if (!("RER_" + currency + "_ILS").equals(f[0])) throw new IllegalArgumentException("line " + (i + 1) + ": series " + f[0]);
            if (!"D".equals(f[1])) throw new IllegalArgumentException("line " + (i + 1) + ": frequency " + f[1]);
            if (!currency.equals(f[2]) || !"ILS".equals(f[3]) || !"ILS".equals(f[4])) {
                throw new IllegalArgumentException("line " + (i + 1) + ": not ILS per " + currency);
            }
            int units = switch (f[10]) {
                case "0" -> 1;
                case "1" -> 10;
                case "2" -> 100;
                default -> throw new IllegalArgumentException("line " + (i + 1) + ": unit multiplier " + f[10]);
            };
            LocalDate date;
            try {
                date = LocalDate.parse(f[12]);
            } catch (DateTimeParseException e) {
                throw new IllegalArgumentException("line " + (i + 1) + ": date " + f[12]);
            }
            if (!VALUE.matcher(f[13]).matches() || new BigDecimal(f[13]).signum() <= 0) {
                throw new IllegalArgumentException("line " + (i + 1) + ": value " + f[13]);
            }
            if (seen.put(date, f[13]) != null) throw new IllegalArgumentException("line " + (i + 1) + ": date repeated " + date);
            out.add(new Observation(currency, date, f[13], units));
        }
        return out;
    }

    /** Result of one fetch of one currency. */
    public record Fetched(String currency, int observations, String latestDate, String error) {
    }

    /** Fetches and records the last days of every currency (System Admin "fetch now", or the schedule). */
    public synchronized List<Fetched> fetchNow(LocalDate today) {
        List<Fetched> out = new ArrayList<>();
        for (String c : List.of("USD", "EUR", "JOD")) {
            try {
                URI uri = URI.create(baseUrl + "RER_" + c + "_ILS?startperiod=" + today.minusDays(lookbackDays) + "&endperiod=" + today
                        + "&format=csv");
                HttpResponse<byte[]> r = http.send(HttpRequest.newBuilder(uri).timeout(Duration.ofSeconds(20)).GET().build(),
                        HttpResponse.BodyHandlers.ofByteArray());
                if (r.statusCode() != 200) throw new IllegalStateException("HTTP " + r.statusCode());
                if (r.body().length > MAX_BYTES) throw new IllegalStateException("response too large");
                List<Observation> obs = parse(c, new String(r.body(), StandardCharsets.UTF_8));
                for (Observation o : obs) fx.recordPublished("BOI", c, o.date(), o.value(), o.quotedUnits(), r.body());
                out.add(new Fetched(c, obs.size(), obs.isEmpty() ? null : obs.get(obs.size() - 1).date().toString(), null));
            } catch (Exception e) {
                if (e instanceof InterruptedException) Thread.currentThread().interrupt();
                String why = e.getClass().getSimpleName() + (e.getMessage() == null ? "" : ": " + e.getMessage());
                log.warn("Bank of Israel rates for {} not fetched ({})", c, why);
                out.add(new Fetched(c, 0, null, why.length() > 200 ? why.substring(0, 200) : why));
            }
        }
        return out;
    }

    /** Hourly, only when enabled; a failure changes nothing (ILS sales never wait for it). */
    @Scheduled(initialDelayString = "${clixsell.fx.provider.initial-delay-ms:60000}", fixedDelayString = "${clixsell.fx.provider.interval-ms:3600000}")
    public void scheduled() {
        if (!enabled) return;
        fetchNow(LocalDate.now(java.time.ZoneId.of("Asia/Jerusalem")));
    }

    public boolean enabled() {
        return enabled;
    }
}
