package com.clixsell.pos.fx;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import java.time.LocalDate;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * MC2: store FX settings and policies, automatic daily rates (attribution, margin, age limit, official corrections),
 * manual rates (Store Admin, reason, deviation confirmation), withdrawal, history, roles and store isolation.
 * Reference rates here are synthetic (provider TEST) — never presented as market or official values.
 */
class FxRateApiTest extends ApiTestBase {

    @Autowired
    FxService fx;

    private StoreSetup shop;
    private StoreSetup other;
    private LocalDate today;

    @BeforeEach
    void setUp() throws Exception {
        shop = setupStore("FX Store", "fx");
        other = setupStore("Other FX Store", "fxother");
        today = fx.businessDate(shop.storeId());
    }

    private ResultActions as(String token, MockHttpServletRequestBuilder r, String body) throws Exception {
        if (body != null) r = r.contentType(MediaType.APPLICATION_JSON).content(body);
        return mvc.perform(r.header("Authorization", bearer(token)));
    }

    private ResultActions policy(String token, String currency, String json) throws Exception {
        return as(token, put("/api/fx/policies/" + currency), json);
    }

    private long published(String currency, LocalDate day, String value) {
        return fx.recordPublished("TEST", currency, day, value, 1, ("synthetic " + currency + day + value).getBytes());
    }

    @Test
    void cashierReadsRatesOnlyAndEveryChangeIsTheStoreAdmins() throws Exception {
        as(shop.cashierToken(), get("/api/fx/rates"), null).andExpect(status().isOk())
                .andExpect(jsonPath("$.businessDate").value(today.toString())).andExpect(jsonPath("$.rates.length()").value(0));
        policy(shop.cashierToken(), "USD", "{\"acceptCash\":true}").andExpect(status().isForbidden());
        as(shop.cashierToken(), get("/api/fx/policies"), null).andExpect(status().isForbidden());
        as(shop.cashierToken(), get("/api/fx/history"), null).andExpect(status().isForbidden());
        as(shop.cashierToken(), put("/api/fx/settings"), "{\"ilsChangeUnitMinor\":1}").andExpect(status().isForbidden());
        as(shop.cashierToken(), post("/api/fx/rates/manual"), "{\"currency\":\"USD\",\"rate\":\"3.2\",\"reason\":\"x\"}")
                .andExpect(status().isForbidden());
        // defaults before anything is set: not accepted, 0% margin, 4 days, ILS change unit 10 agorot, Asia/Hebron
        as(shop.adminToken(), get("/api/fx/policies"), null).andExpect(status().isOk())
                .andExpect(jsonPath("$[0].currency").value("USD")).andExpect(jsonPath("$[0].acceptCash").value(false))
                .andExpect(jsonPath("$[0].marginBps").value(0)).andExpect(jsonPath("$[0].maxRateAgeDays").value(4));
        as(shop.adminToken(), get("/api/fx/settings"), null).andExpect(jsonPath("$.businessTimezone").value("Asia/Hebron"))
                .andExpect(jsonPath("$.ilsChangeUnitMinor").value(10));
        as(shop.adminToken(), put("/api/fx/settings"), "{\"businessTimezone\":\"Mars/Base\"}").andExpect(status().isBadRequest());
        as(shop.adminToken(), put("/api/fx/settings"), "{\"ilsChangeUnitMinor\":7}").andExpect(status().isBadRequest());
        as(shop.adminToken(), put("/api/fx/settings"), "{\"businessTimezone\":\"Asia/Jerusalem\",\"ilsChangeUnitMinor\":50}")
                .andExpect(status().isOk()).andExpect(jsonPath("$.ilsChangeUnitMinor").value(50));
        policy(shop.adminToken(), "GBP", "{\"acceptCash\":true}").andExpect(status().isBadRequest());
        policy(shop.adminToken(), "USD", "{\"acceptCash\":true,\"marginBps\":2001}").andExpect(status().isBadRequest());
        policy(shop.adminToken(), "USD", "{\"acceptCash\":true,\"maxRateAgeDays\":8}").andExpect(status().isBadRequest());
        policy(shop.adminToken(), "USD", "{\"acceptCash\":true,\"mode\":\"LIVE\"}").andExpect(status().isBadRequest());
    }

    @Test
    void automaticRateIsGeneratedByTheSystemFromThePolicyAndNotAttributedToAPerson() throws Exception {
        policy(shop.adminToken(), "USD", "{\"acceptCash\":true,\"marginBps\":150}").andExpect(status().isOk())
                .andExpect(jsonPath("$.version").value(0));
        as(shop.cashierToken(), get("/api/fx/rates"), null).andExpect(jsonPath("$.rates[0].available").value(false))
                .andExpect(jsonPath("$.rates[0].unavailableReason").value("NO_PUBLISHED_RATE"));
        published("USD", today.minusDays(1), "3.7000");
        MvcResult r = as(shop.cashierToken(), get("/api/fx/rates"), null).andExpect(status().isOk())
                .andExpect(jsonPath("$.rates[0].available").value(true))
                .andExpect(jsonPath("$.rates[0].basis").value("POLICY_AUTO"))
                .andExpect(jsonPath("$.rates[0].ppm").value(3_644_500)) // floor(3.7000 × (10000 − 150) / 10000) per unit
                .andExpect(jsonPath("$.rates[0].rate").value("3.6445"))
                .andExpect(jsonPath("$.rates[0].ageDays").value(1))
                .andExpect(jsonPath("$.rates[0].approvedBy").doesNotExist())
                .andReturn();
        long id = jsonLong(r, "appliedRateId");
        // asking again returns the same row (one active rate per store, currency and day)
        as(shop.adminToken(), get("/api/fx/rates"), null).andExpect(jsonPath("$.rates[0].appliedRateId").value(id));
        Map<String, Object> row = db.queryForMap("SELECT * FROM store_applied_rates WHERE applied_rate_id = ?", id);
        assertThat(row.get("generated_by")).isEqualTo("SYSTEM:fx-daily-rate");
        assertThat(row.get("approved_by")).isNull();
        assertThat(row.get("policy_version")).isEqualTo(0);
        assertThat(db.queryForObject("SELECT actor_type || ':' || actor_component FROM fx_audit WHERE action = 'APPLIED_GENERATED'",
                String.class)).isEqualTo("SYSTEM:SYSTEM:fx-daily-rate"); // actor SYSTEM, component = the generator
        assertThat(db.queryForObject("SELECT actor_user_id FROM fx_audit WHERE action = 'POLICY_CHANGED'", Long.class)).isNotNull();
        // a policy change withdraws the day's automatic rate (system) and a new one is built from the new policy
        policy(shop.adminToken(), "USD", "{\"acceptCash\":true,\"marginBps\":0,\"expectedVersion\":5}")
                .andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("STALE_POLICY"));
        policy(shop.adminToken(), "USD", "{\"acceptCash\":true,\"marginBps\":0,\"expectedVersion\":0}").andExpect(status().isOk());
        assertThat(db.queryForObject("SELECT withdrawn_reason FROM store_applied_rates WHERE applied_rate_id = ?", String.class, id))
                .isEqualTo("POLICY_CHANGED");
        as(shop.cashierToken(), get("/api/fx/rates"), null).andExpect(jsonPath("$.rates[0].ppm").value(3_700_000));
    }

    @Test
    void publishedRateOlderThanTheLimitIsNotUsedAndCorrectionsReplaceDependentRates() throws Exception {
        policy(shop.adminToken(), "EUR", "{\"acceptCash\":true}").andExpect(status().isOk());
        published("EUR", today.minusDays(5), "4.0000");
        published("EUR", today.plusDays(1), "9.0000"); // a date after today's business day is never used
        as(shop.cashierToken(), get("/api/fx/rates"), null)
                .andExpect(jsonPath("$.rates[0].unavailableReason").value("PUBLISHED_RATE_TOO_OLD"));
        published("EUR", today.minusDays(4), "4.1000"); // exactly at the limit (4 calendar days)
        MvcResult r = as(shop.cashierToken(), get("/api/fx/rates"), null).andExpect(jsonPath("$.rates[0].ppm").value(4_100_000))
                .andExpect(jsonPath("$.rates[0].ageDays").value(4)).andExpect(jsonPath("$.rates[0].publishedRevision").value(1))
                .andReturn();
        long first = jsonLong(r, "appliedRateId");
        // the same value again is not a new revision
        long same = published("EUR", today.minusDays(4), "4.1000");
        assertThat(db.queryForObject("SELECT COUNT(*) FROM fx_published_rates WHERE currency = 'EUR' AND rate_date = ?", Integer.class,
                today.minusDays(4).toString())).isEqualTo(1);
        // an official correction: revision 2; the rate built on revision 1 is withdrawn by the system, then rebuilt
        long rev2 = published("EUR", today.minusDays(4), "4.0500");
        assertThat(rev2).isNotEqualTo(same);
        assertThat(db.queryForMap("SELECT status, withdrawn_reason, withdrawn_by_user FROM store_applied_rates WHERE applied_rate_id = ?",
                first)).containsEntry("status", "WITHDRAWN").containsEntry("withdrawn_reason", "SOURCE_REVISED")
                .containsEntry("withdrawn_by_user", null);
        as(shop.cashierToken(), get("/api/fx/rates"), null).andExpect(jsonPath("$.rates[0].ppm").value(4_050_000))
                .andExpect(jsonPath("$.rates[0].publishedRevision").value(2));
        assertThat(db.queryForObject("SELECT COUNT(*) FROM fx_audit WHERE action = 'PUBLISHED_REVISED'", Integer.class)).isEqualTo(1);
        // published values must be exact for their quoted units; JOD-style quoting per 100 units is converted exactly
        assertThatThrownBy(() -> fx.recordPublished("TEST", "EUR", today, "4.1234567", 1, null))
                .isInstanceOf(com.clixsell.pos.common.ValidationException.class);
        long jod = fx.recordPublished("TEST", "JOD", today, "520.15", 100, null);
        assertThat(db.queryForObject("SELECT ils_per_unit_ppm FROM fx_published_rates WHERE published_rate_id = ?", Long.class, jod))
                .isEqualTo(5_201_500L);
    }

    @Test
    void manualRateNeedsTheStoreAdminAReasonAndConfirmationOfALargeDeviation() throws Exception {
        as(shop.adminToken(), post("/api/fx/rates/manual"), "{\"currency\":\"JOD\",\"rate\":\"5.0\",\"reason\":\"Counter rate\"}")
                .andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("CURRENCY_NOT_ACCEPTED"));
        policy(shop.adminToken(), "USD", "{\"acceptCash\":true,\"mode\":\"MANUAL_DAILY\"}").andExpect(status().isOk());
        as(shop.cashierToken(), get("/api/fx/rates"), null)
                .andExpect(jsonPath("$.rates[0].unavailableReason").value("MANUAL_RATE_REQUIRED"));
        published("USD", today, "3.7000"); // reference, not used automatically in MANUAL_DAILY mode
        as(shop.adminToken(), post("/api/fx/rates/manual"), "{\"currency\":\"USD\",\"rate\":\"3.20\",\"reason\":\"ok\"}")
                .andExpect(status().isBadRequest());
        as(shop.adminToken(), post("/api/fx/rates/manual"), "{\"currency\":\"USD\",\"rate\":\"3.2000001\",\"reason\":\"Counter rate\"}")
                .andExpect(status().isBadRequest());
        as(shop.adminToken(), post("/api/fx/rates/manual"), "{\"currency\":\"USD\",\"rate\":\"3.20\",\"reason\":\"Counter rate\"}")
                .andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("RATE_DEVIATION_CONFIRM"));
        MvcResult r = as(shop.adminToken(), post("/api/fx/rates/manual"),
                "{\"currency\":\"USD\",\"rate\":\"3.20\",\"reason\":\"Counter rate\",\"confirmDeviation\":true}")
                .andExpect(status().isOk()).andExpect(jsonPath("$.basis").value("MANUAL"))
                .andExpect(jsonPath("$.ppm").value(3_200_000)).andExpect(jsonPath("$.approvedBy").value(shop.adminUsername()))
                .andReturn();
        long first = jsonLong(r, "appliedRateId");
        // within the deviation limit no confirmation is needed; the previous rate is withdrawn by this admin
        long second = jsonLong(as(shop.adminToken(), post("/api/fx/rates/manual"),
                "{\"currency\":\"USD\",\"rate\":\"3.6\",\"reason\":\"Updated counter rate\"}").andExpect(status().isOk()).andReturn(),
                "appliedRateId");
        assertThat(db.queryForObject("SELECT withdrawn_by_user IS NOT NULL FROM store_applied_rates WHERE applied_rate_id = ?",
                Boolean.class, first)).isTrue();
        // a buying rate above the reference always needs confirmation
        as(shop.adminToken(), post("/api/fx/rates/manual"), "{\"currency\":\"USD\",\"rate\":\"3.71\",\"reason\":\"Above reference\"}")
                .andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("RATE_DEVIATION_CONFIRM"));
        as(shop.cashierToken(), get("/api/fx/rates"), null).andExpect(jsonPath("$.rates[0].appliedRateId").value(second))
                .andExpect(jsonPath("$.rates[0].rate").value("3.60"));
        // withdraw: needs a reason; another store cannot withdraw it; afterwards no rate is available
        as(other.adminToken(), post("/api/fx/rates/" + second + "/withdraw"), "{\"reason\":\"Not mine\"}")
                .andExpect(status().isNotFound());
        as(shop.adminToken(), post("/api/fx/rates/" + second + "/withdraw"), "{\"reason\":\"\"}").andExpect(status().isBadRequest());
        as(shop.adminToken(), post("/api/fx/rates/" + second + "/withdraw"), "{\"reason\":\"Counter closed\"}").andExpect(status().isOk());
        as(shop.adminToken(), post("/api/fx/rates/" + second + "/withdraw"), "{\"reason\":\"Again\"}").andExpect(status().isNotFound());
        as(shop.cashierToken(), get("/api/fx/rates"), null)
                .andExpect(jsonPath("$.rates[0].unavailableReason").value("MANUAL_RATE_REQUIRED"));
        // history shows who did what
        as(shop.adminToken(), get("/api/fx/history"), null).andExpect(status().isOk())
                .andExpect(jsonPath("$.applied.length()").value(2))
                .andExpect(jsonPath("$.applied[0].approved_by").value(shop.adminUsername()))
                .andExpect(jsonPath("$.applied[0].withdrawn_reason").value("Counter closed"));
        assertThat(db.queryForObject("SELECT COUNT(*) FROM fx_audit WHERE action = 'APPLIED_MANUAL' AND actor_type = 'USER'",
                Integer.class)).isEqualTo(2);
        assertThat(db.queryForObject("SELECT COUNT(*) FROM fx_audit WHERE action = 'APPLIED_WITHDRAWN'", Integer.class)).isEqualTo(2);
    }

    @Test
    void storesAreIsolated() throws Exception {
        policy(shop.adminToken(), "USD", "{\"acceptCash\":true,\"marginBps\":100}").andExpect(status().isOk());
        policy(other.adminToken(), "USD", "{\"acceptCash\":true,\"marginBps\":300}").andExpect(status().isOk());
        published("USD", today, "3.0000");
        as(shop.cashierToken(), get("/api/fx/rates"), null).andExpect(jsonPath("$.rates[0].ppm").value(2_970_000));
        as(other.cashierToken(), get("/api/fx/rates"), null).andExpect(jsonPath("$.rates[0].ppm").value(2_910_000));
        as(other.adminToken(), get("/api/fx/history"), null).andExpect(jsonPath("$.applied.length()").value(1))
                .andExpect(jsonPath("$.applied[0].margin_bps").value(300));
        // the database itself refuses an applied rate that does not follow the store's policy
        assertThatThrownBy(() -> db.update("INSERT INTO store_applied_rates (store_id, currency, business_date, ils_per_unit_ppm, basis, "
                        + "published_rate_id, policy_version, margin_bps, generated_by, created_at) SELECT ?, 'USD', ?, 3000000, 'POLICY_AUTO', "
                        + "published_rate_id, 1, 100, 'SYSTEM:fx-daily-rate', 'x' FROM fx_published_rates", other.storeId(), today.plusDays(1).toString()))
                .isInstanceOf(org.springframework.dao.DataAccessException.class);
    }
}
