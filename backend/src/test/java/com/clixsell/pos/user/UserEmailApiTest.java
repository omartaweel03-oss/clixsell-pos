package com.clixsell.pos.user;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/** V9 / M5.4 (approval A2): optional unique e-mail per account; sign in with the username OR the e-mail. */
class UserEmailApiTest extends ApiTestBase {

    private StoreSetup shini;
    private StoreSetup neshan;

    @BeforeEach
    void stores() throws Exception {
        shini = setupStore("Shini Email", "shm");
        neshan = setupStore("Neshan Email", "nem");
    }

    private ResultActions as(String token, MockHttpServletRequestBuilder r, String body) throws Exception {
        if (body != null) r = r.contentType(MediaType.APPLICATION_JSON).content(body);
        return mvc.perform(token == null ? r : r.header("Authorization", bearer(token)));
    }

    private ResultActions signIn(String user, String password) throws Exception {
        return as(null, post("/api/auth/login"), "{\"username\":\"" + user + "\",\"password\":\"" + password + "\"}");
    }

    private long newCashier(String token, String username, String email) throws Exception {
        return jsonLong(as(token, post("/api/store/cashiers"), "{\"username\":\"" + username + "\",\"fullName\":\"Test Cashier\",\"password\":\""
                + CASHIER_PASSWORD + "\"" + (email == null ? "" : ",\"email\":\"" + email + "\"") + "}").andExpect(status().isCreated())
                .andReturn(), "userId");
    }

    @Test
    void optionalEmail_normalized_signInWithEither_sameAnswerForUnknownAndWrong() throws Exception {
        newCashier(shini.adminToken(), "lina.e", "  Lina.Saleh@Example.COM ");
        newCashier(shini.adminToken(), "sami.e", null);
        signIn("lina.saleh@example.com", CASHIER_PASSWORD).andExpect(status().isOk()).andExpect(jsonPath("$.user.username").value("lina.e"))
                .andExpect(jsonPath("$.user.email").value("lina.saleh@example.com"));
        signIn("LINA.SALEH@example.com", CASHIER_PASSWORD).andExpect(status().isOk());
        signIn("lina.e", CASHIER_PASSWORD).andExpect(status().isOk());
        signIn("sami.e", CASHIER_PASSWORD).andExpect(status().isOk()).andExpect(jsonPath("$.user.email").doesNotExist());
        String unknown = signIn("nobody@example.com", CASHIER_PASSWORD).andExpect(status().isUnauthorized()).andReturn().getResponse().getContentAsString();
        String wrong = signIn("lina.saleh@example.com", "Wrong-Password-1").andExpect(status().isUnauthorized()).andReturn().getResponse().getContentAsString();
        assertThat(wrong).isEqualTo(unknown); // no hint which e-mails exist
    }

    @Test
    void uniqueAcrossAllStores_invalidRefused_clearing() throws Exception {
        long lina = newCashier(shini.adminToken(), "lina.u", "lina@example.com");
        as(neshan.adminToken(), post("/api/store/cashiers"), "{\"username\":\"rana.u\",\"fullName\":\"Rana\",\"password\":\"" + CASHIER_PASSWORD
                + "\",\"email\":\"LINA@example.com\"}").andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("DUPLICATE_EMAIL"));
        for (String bad : new String[]{"no-at", "a@b", "two@@x.ps", "sp ace@x.ps"}) {
            as(shini.adminToken(), put("/api/store/cashiers/" + lina + "/email"), "{\"email\":\"" + bad + "\"}")
                    .andExpect(status().isBadRequest()).andExpect(jsonPath("$.fieldErrors.email").exists());
        }
        as(shini.adminToken(), put("/api/store/cashiers/" + lina + "/email"), "{\"email\":\"lina.new@example.com\"}")
                .andExpect(status().isOk()).andExpect(jsonPath("$.email").value("lina.new@example.com"));
        signIn("lina@example.com", CASHIER_PASSWORD).andExpect(status().isUnauthorized());
        signIn("lina.new@example.com", CASHIER_PASSWORD).andExpect(status().isOk());
        as(shini.adminToken(), put("/api/store/cashiers/" + lina + "/email"), "{\"email\":\"  \"}").andExpect(status().isOk())
                .andExpect(jsonPath("$.email").doesNotExist());
        // the freed address can be used again
        newCashier(neshan.adminToken(), "rana.u", "lina.new@example.com");
    }

    @Test
    void storeIsolation_andWhoMayChangeWhat() throws Exception {
        long lina = newCashier(shini.adminToken(), "lina.i", null);
        as(neshan.adminToken(), put("/api/store/cashiers/" + lina + "/email"), "{\"email\":\"x@example.com\"}").andExpect(status().isNotFound());
        as(shini.cashierToken(), put("/api/store/cashiers/" + lina + "/email"), "{\"email\":\"x@example.com\"}").andExpect(status().isForbidden());
        as(shini.cashierToken(), put("/api/auth/me/email"), "{\"email\":\"me@example.com\"}").andExpect(status().isForbidden());
        as(shini.adminToken(), put("/api/auth/me/email"), "{\"email\":\"Owner@Shini.ps\"}").andExpect(status().isOk())
                .andExpect(jsonPath("$.email").value("owner@shini.ps"));
        signIn("owner@shini.ps", STORE_ADMIN_PASSWORD).andExpect(status().isOk()).andExpect(jsonPath("$.user.role").value("STORE_ADMIN"));
        long admin = jsonLong(as(sysadminToken(), post("/api/admin/stores/" + neshan.storeId() + "/admins"), "{\"username\":\"neshan.second\","
                + "\"fullName\":\"Second Admin\",\"password\":\"" + STORE_ADMIN_PASSWORD + "\",\"email\":\"second@neshan.ps\"}")
                .andExpect(status().isCreated()).andReturn(), "userId");
        as(sysadminToken(), put("/api/admin/stores/" + neshan.storeId() + "/admins/" + admin + "/email"), "{\"email\":\"owner@shini.ps\"}")
                .andExpect(status().isConflict());
        as(sysadminToken(), put("/api/admin/stores/" + shini.storeId() + "/admins/" + admin + "/email"), "{\"email\":\"z@neshan.ps\"}")
                .andExpect(status().isNotFound());
        as(shini.adminToken(), put("/api/admin/stores/" + neshan.storeId() + "/admins/" + admin + "/email"), "{\"email\":\"z@neshan.ps\"}")
                .andExpect(status().isForbidden());
    }

    @Test
    void lockoutAppliesTheSameWhenSigningInByEmail() throws Exception {
        newCashier(shini.adminToken(), "lina.l", "lock@example.com");
        for (int i = 0; i < 4; i++) signIn("lock@example.com", "Wrong-Password-1").andExpect(status().isUnauthorized());
        // the 5th wrong password locks the account (429), whichever name was used, as for usernames
        signIn("lock@example.com", "Wrong-Password-1").andExpect(status().isTooManyRequests())
                .andExpect(jsonPath("$.code").value("ACCOUNT_LOCKED"));
        signIn("lina.l", CASHIER_PASSWORD).andExpect(status().isTooManyRequests()).andExpect(jsonPath("$.code").value("ACCOUNT_LOCKED"));
    }
}
