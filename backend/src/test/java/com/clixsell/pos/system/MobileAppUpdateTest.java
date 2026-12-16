package com.clixsell.pos.system;

import com.clixsell.pos.ApiTestBase;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.springframework.http.ResponseEntity;
import org.springframework.core.io.Resource;

import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.util.HexFormat;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * The Android companion update NOTICE: an APK is offered only when its SHA-256, name, application id and version in
 * the description are valid; the phone installs nothing itself (Android's installer asks the user).
 */
class MobileAppUpdateTest extends ApiTestBase {

    @TempDir
    Path dir;

    private static String sha(byte[] b) throws Exception {
        return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(b));
    }

    private String desc(String file, String appId, String sha, long code) {
        return "{\"file\":\"" + file + "\",\"applicationId\":\"" + appId + "\",\"versionName\":\"1.0.2-demo\","
                + "\"versionCode\":" + code + ",\"sha256\":\"" + sha + "\",\"size\":5,"
                + "\"certificateSha256\":\"" + "b".repeat(64) + "\",\"signing\":\"persistent-test\"}";
    }

    private MobileAppUpdateController setup(byte[] apk, String descJson) throws Exception {
        Files.write(dir.resolve("ClixSell_Android_DEMO_TEST.apk"), apk);
        Files.writeString(dir.resolve(MobileAppUpdateController.DESCRIPTION), descJson);
        return new MobileAppUpdateController(dir.toString());
    }

    @Test
    void validPackage_isOffered_withItsVersionAndHash_andServed() throws Exception {
        byte[] apk = "APK-BYTES".getBytes();
        MobileAppUpdateController c = setup(apk, desc("ClixSell_Android_DEMO_TEST.apk", "com.clixsell.clixsell_pos.demo", sha(apk), 3));
        Map<String, Object> m = c.info();
        assertEquals(true, m.get("available"));
        assertEquals(3L, m.get("versionCode"));
        assertEquals(sha(apk), m.get("sha256"));
        assertEquals("/api/mobile/app-update/apk", m.get("downloadPath"));
        ResponseEntity<Resource> r = c.apk();
        assertEquals(200, r.getStatusCode().value());
        assertEquals("application/vnd.android.package-archive", r.getHeaders().getContentType().toString());
        assertEquals(sha(apk), r.getHeaders().getFirst("X-Content-SHA256"));
    }

    @Test
    void notConfigured_tamperedOrInvalid_isNeverOffered() throws Exception {
        assertEquals("NOT_CONFIGURED", new MobileAppUpdateController(dir.toString()).info().get("reason"));

        byte[] apk = "APK-BYTES".getBytes();
        // file changed after the description was made
        MobileAppUpdateController c = setup("OTHER-BYTES".getBytes(), desc("ClixSell_Android_DEMO_TEST.apk", "com.clixsell.clixsell_pos.demo", sha(apk), 3));
        assertEquals("HASH_MISMATCH", c.info().get("reason"));
        assertEquals(404, c.apk().getStatusCode().value());
        // path traversal / foreign file names, foreign app ids, bad versions, malformed JSON
        for (String d : new String[]{
                desc("../secret.apk", "com.clixsell.clixsell_pos.demo", sha(apk), 3),
                desc("..\\\\x.apk", "com.clixsell.clixsell_pos.demo", sha(apk), 3),
                desc("ClixSell_Android_DEMO_TEST.exe", "com.clixsell.clixsell_pos.demo", sha(apk), 3),
                desc("ClixSell_Android_DEMO_TEST.apk", "com.evil.app", sha(apk), 3),
                desc("ClixSell_Android_DEMO_TEST.apk", "com.clixsell.clixsell_pos.demo", "XYZ", 3),
                desc("ClixSell_Android_DEMO_TEST.apk", "com.clixsell.clixsell_pos.demo", sha(apk), 0),
                "{not json"}) {
            MobileAppUpdateController x = setup(apk, d);
            Map<String, Object> m = x.info();
            assertEquals(false, m.get("available"), d);
            assertEquals(404, x.apk().getStatusCode().value(), d);
        }
        // description pointing to a missing file
        Files.delete(dir.resolve("ClixSell_Android_DEMO_TEST.apk"));
        Files.writeString(dir.resolve(MobileAppUpdateController.DESCRIPTION),
                desc("ClixSell_Android_DEMO_TEST.apk", "com.clixsell.clixsell_pos.demo", sha(apk), 3));
        assertEquals("APK_MISSING", new MobileAppUpdateController(dir.toString()).info().get("reason"));
    }

    @Test
    void replacedApk_isCheckedAgain() throws Exception {
        byte[] apk = "APK-BYTES".getBytes();
        MobileAppUpdateController c = setup(apk, desc("ClixSell_Android_DEMO_TEST.apk", "com.clixsell.clixsell_pos.demo", sha(apk), 3));
        assertEquals(true, c.info().get("available"));
        Path f = dir.resolve("ClixSell_Android_DEMO_TEST.apk");
        Files.write(f, "TAMPERED-BYTES-LONGER".getBytes());
        assertEquals("HASH_MISMATCH", c.info().get("reason"));
        assertFalse((Boolean) c.info().get("available"));
        assertTrue(Files.exists(f), "the server never deletes the owner's files");
    }

    @Test
    void versionCheck_needsSignIn_downloadIsPublic_noneConfiguredByDefault() throws Exception {
        StoreSetup shop = setupStore("Mob Upd", "mobupd");
        mvc.perform(get("/api/mobile/app-update")).andExpect(status().isUnauthorized());
        mvc.perform(get("/api/mobile/app-update").header("Authorization", bearer(shop.cashierToken())))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.available").value(false))
                .andExpect(jsonPath("$.reason").value("NOT_CONFIGURED"));
        mvc.perform(get("/api/mobile/app-update/apk")).andExpect(status().isNotFound());   // public, but nothing to serve
    }
}
