package com.clixsell.pos.system;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Files;
import java.nio.file.Path;

import static org.assertj.core.api.Assertions.assertThat;

/** Review H-02: the server refuses to start while a failed schema-changing update holds it; nothing else blocks it. */
class UpdateHoldTest {

    @TempDir
    Path dir;

    private String[] args(Path f) {
        return new String[]{"--server.port=8080", UpdateHold.ARG + f};
    }

    @Test
    void holdInInstallState_refusesToStart_withTheReasonAndWhatToDo() throws Exception {
        Path f = dir.resolve("install-state.json");
        Files.writeString(f, "{\"mode\":\"server\",\"versionDir\":\"1.0.1-b100000\",\"serverHold\":{\"reason\":\"1.0.3-e300000 (schema V11) did not start\","
                + "\"versionDir\":\"1.0.3-e300000\",\"backup\":\"C:\\\\ProgramData\\\\ClixSell\\\\backups\\\\update-x\"}}");
        String msg = UpdateHold.check(args(f));
        assertThat(msg).contains("ON HOLD").contains("schema V11").contains("clixsell-updater status");
    }

    @Test
    void noHold_noFile_unreadableFile_orNoArgument_neverBlockTheStore() throws Exception {
        Path f = dir.resolve("install-state.json");
        Files.writeString(f, "{\"mode\":\"server\",\"versionDir\":\"1.0.1-b100000\"}");
        assertThat(UpdateHold.check(args(f))).isNull();
        assertThat(UpdateHold.check(args(dir.resolve("missing.json")))).isNull();
        Files.writeString(f, "{\"mode\":\"ser");   // torn write
        assertThat(UpdateHold.check(args(f))).isNull();
        assertThat(UpdateHold.check(new String[]{"--server.port=8080"})).isNull();
    }
}
