package com.clixsell.pos.fx;

import com.clixsell.pos.ApiTestBase;
import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;

import java.io.IOException;
import java.io.InputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.time.LocalDate;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * MC0: the Bank of Israel representative rates, on GENUINE responses saved unmodified on 2026-11-29 (see
 * src/test/resources/fx/boi/README.md; their SHA-256 is checked here so a fixture cannot be edited silently).
 */
class BoiReferenceRatesTest extends ApiTestBase {

    @Autowired
    FxService fx;

    static byte[] fixture(String c) throws IOException {
        try (InputStream in = BoiReferenceRatesTest.class.getResourceAsStream("/fx/boi/RER_" + c + "_ILS_2026-11.csv")) {
            return in.readAllBytes();
        }
    }

    static String sha(byte[] b) throws Exception {
        return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(b));
    }

    @Test
    void genuineResponsesParseExactly() throws Exception {
        assertThat(sha(fixture("USD"))).isEqualTo("c596f29ae2666e138c50ff4bc2f9acec7539c4276c15546619a6ee8966dee686");
        assertThat(sha(fixture("EUR"))).isEqualTo("575252deb3546f205fcae184b18144be2794712a4b43c4fb339b4066b1254e41");
        assertThat(sha(fixture("JOD"))).isEqualTo("4aa789fc5c53cb2d8f17ca1284d3ceb908920f51e7ff9e44d296d470011adeeb");
        for (String c : List.of("USD", "EUR", "JOD")) {
            List<BoiReferenceRates.Observation> obs = BoiReferenceRates.parse(c, new String(fixture(c), StandardCharsets.UTF_8));
            assertThat(obs).hasSize(20); // working days 2026-11-02 .. 2026-11-27
            assertThat(obs).allMatch(o -> o.quotedUnits() == 1 && o.currency().equals(c));
            assertThat(obs.get(0).date()).isEqualTo(LocalDate.of(2026, 11, 2));
            assertThat(obs.get(obs.size() - 1).date()).isEqualTo(LocalDate.of(2026, 11, 27));
        }
        assertThat(BoiReferenceRates.parse("USD", new String(fixture("USD"), StandardCharsets.UTF_8)).get(19).value()).isEqualTo("3.293");
        assertThat(BoiReferenceRates.parse("JOD", new String(fixture("JOD"), StandardCharsets.UTF_8)).get(19).value()).isEqualTo("4.6439");
    }

    @Test
    void anythingUnexpectedIsRefusedNotGuessed() throws Exception {
        String usd = new String(fixture("USD"), StandardCharsets.UTF_8);
        String[][] bad = {
                {usd.replace("SERIES_CODE,FREQ", "SERIES,FREQ"), "header"},
                {usd, "EUR"},                                                       // another series than asked
                {usd.replace(",USD,ILS,ILS,", ",ILS,USD,ILS,"), "direction"},       // reversed quote
                {usd.replace("BOI_MRKT,V,F,Y,0,", "BOI_MRKT,V,F,Y,3,"), "unit multiplier"},
                {usd.replace(",2026-11-27,3.293,", ",2026-11-27,3.2.93,"), "value"},
                {usd.replace(",2026-11-27,3.293,", ",2026-13-27,3.293,"), "date"},
                {usd.replace(",2026-11-27,3.293,", ",2026-11-26,3.293,"), "repeated"},
                {usd.replace(",D,USD,", ",M,USD,"), "frequency"},
        };
        for (String[] b : bad) {
            String currency = b[1].equals("EUR") ? "EUR" : "USD";
            assertThatThrownBy(() -> BoiReferenceRates.parse(currency, b[0])).as(b[1]).isInstanceOf(IllegalArgumentException.class);
        }
    }

    @Test
    void fetchRecordsEveryPublishedValueOnceAndACorrectionAsARevision() throws Exception {
        Map<String, byte[]> served = new java.util.HashMap<>(Map.of("USD", fixture("USD"), "EUR", fixture("EUR"), "JOD", fixture("JOD")));
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/", ex -> {
            String p = ex.getRequestURI().getPath();
            String c = p.substring(p.indexOf("RER_") + 4, p.indexOf("RER_") + 7);
            byte[] body = served.get(c);
            ex.getResponseHeaders().add("Content-Type", "text/csv;charset=UTF-8");
            ex.sendResponseHeaders(200, body.length);
            ex.getResponseBody().write(body);
            ex.close();
        });
        server.start();
        try {
            BoiReferenceRates boi = new BoiReferenceRates(fx, false, "http://127.0.0.1:" + server.getAddress().getPort() + "/", 30);
            List<BoiReferenceRates.Fetched> r = boi.fetchNow(LocalDate.of(2026, 11, 29));
            assertThat(r).extracting(BoiReferenceRates.Fetched::error).containsOnlyNulls();
            assertThat(r).extracting(BoiReferenceRates.Fetched::latestDate).containsOnly("2026-11-27");
            assertThat(db.queryForObject("SELECT COUNT(*) FROM fx_published_rates WHERE provider = 'BOI'", Integer.class)).isEqualTo(60);
            assertThat(db.queryForObject("SELECT ils_per_unit_ppm FROM fx_published_rates WHERE provider = 'BOI' AND currency = 'USD' "
                    + "AND rate_date = '2026-11-27'", Long.class)).isEqualTo(3_293_000L);
            assertThat(db.queryForObject("SELECT response_sha256 FROM fx_published_rates WHERE provider = 'BOI' AND currency = 'USD' "
                    + "AND rate_date = '2026-11-27'", String.class)).isEqualTo(sha(fixture("USD")));
            // the same responses again: nothing new
            boi.fetchNow(LocalDate.of(2026, 11, 29));
            assertThat(db.queryForObject("SELECT COUNT(*) FROM fx_published_rates WHERE provider = 'BOI'", Integer.class)).isEqualTo(60);
            // an official correction of one day (a synthetic change of the served copy): revision 2 of that day only
            served.put("USD", new String(fixture("USD"), StandardCharsets.UTF_8).replace(",2026-11-27,3.293,", ",2026-11-27,3.295,")
                    .getBytes(StandardCharsets.UTF_8));
            boi.fetchNow(LocalDate.of(2026, 11, 29));
            assertThat(db.queryForList("SELECT revision, source_value FROM fx_published_rates WHERE provider = 'BOI' AND currency = 'USD' "
                    + "AND rate_date = '2026-11-27' ORDER BY revision")).extracting(m -> m.get("revision") + "/" + m.get("source_value"))
                    .containsExactly("1/3.293", "2/3.295");
            // a failing provider changes nothing and is reported
            server.stop(0);
            List<BoiReferenceRates.Fetched> down = boi.fetchNow(LocalDate.of(2026, 11, 29));
            assertThat(down).allMatch(f -> f.error() != null && f.observations() == 0);
            assertThat(db.queryForObject("SELECT COUNT(*) FROM fx_published_rates WHERE provider = 'BOI'", Integer.class)).isEqualTo(61);
        } finally {
            server.stop(0);
        }
    }

    @Test
    void onlyTheSystemAdminTriggersAFetch() throws Exception {
        StoreSetup s = setupStore("BOI Store", "boi");
        mvc.perform(post("/api/admin/fx/provider/fetch").header("Authorization", bearer(s.adminToken()))).andExpect(status().isForbidden());
        mvc.perform(post("/api/admin/fx/provider/fetch").header("Authorization", bearer(s.cashierToken()))).andExpect(status().isForbidden());
    }
}
