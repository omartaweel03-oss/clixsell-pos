package com.clixsell.pos.backup;

import com.clixsell.pos.ApiTestBase;
import org.junit.jupiter.api.Test;

import java.nio.file.Files;
import java.nio.file.Path;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/** M5.3: the System Admin downloads a listed backup; nothing else can be read through this path. */
public class BackupDownloadApiTest extends ApiTestBase {

    @Test
    void systemAdminDownloadsExactlyThatFile_othersRefused_noPathTricks() throws Exception {
        String sys = sysadminToken();
        String name = mvc.perform(post("/api/admin/backups").header("Authorization", bearer(sys))).andExpect(status().isCreated())
                .andReturn().getResponse().getContentAsString().replaceAll(".*\"fileName\":\"([^\"]+)\".*", "$1");
        byte[] body = mvc.perform(get("/api/admin/backups/" + name + "/download").header("Authorization", bearer(sys)))
                .andExpect(status().isOk())
                .andExpect(header().string("Content-Disposition", "attachment; filename=\"" + name + "\""))
                .andExpect(header().string("Cache-Control", "no-store"))
                .andReturn().getResponse().getContentAsByteArray();
        assertThat(body).isEqualTo(Files.readAllBytes(Path.of("test-backups", name)));
        StoreSetup s = setupStore("Download Store", "dl");
        mvc.perform(get("/api/admin/backups/" + name + "/download").header("Authorization", bearer(s.adminToken())))
                .andExpect(status().isForbidden());
        mvc.perform(get("/api/admin/backups/" + name + "/download")).andExpect(status().isUnauthorized());
        for (String bad : new String[]{"test-clixsell.db", "..%2Ftest-clixsell.db", "clixsell-backup-20991231-000000.db",
                "clixsell-backup-x.db", "%2Fetc%2Fpasswd", "clixsell-backup-20261129-100000.db.bak"}) {
            int code = mvc.perform(get("/api/admin/backups/" + bad + "/download").header("Authorization", bearer(sys)))
                    .andReturn().getResponse().getStatus();
            assertThat(code).as(bad).isIn(400, 404);
        }
    }
}
