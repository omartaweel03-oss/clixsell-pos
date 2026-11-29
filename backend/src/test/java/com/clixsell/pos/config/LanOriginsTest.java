package com.clixsell.pos.config;

import org.junit.jupiter.api.Test;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/** M5.5 (approval A8): a restrictive, configurable allow-list for browsers on other devices of the store's LAN. */
class LanOriginsTest {

    @Test
    void exactOriginsOnly_normalized_deduplicated() {
        assertThat(LanOrigins.parse(null)).isEmpty();
        assertThat(LanOrigins.parse(" ")).isEmpty();
        assertThat(LanOrigins.parse("http://192.168.1.20:8090, https://Till-2.local/ ,http://192.168.1.20:8090"))
                .containsExactly("http://192.168.1.20:8090", "https://till-2.local");
    }

    @Test
    void anythingWiderOrStrange_stopsTheServerWithTheReason() {
        for (String bad : new String[]{"*", "http://*", "http://192.168.1.*:8090", "null", "192.168.1.20:8090",
                "ftp://192.168.1.20", "http://192.168.1.20:8090/app", "http://user:pw@192.168.1.20", "http://h?x=1",
                "http://host:0", "file:///etc/passwd", "javascript:alert(1)"}) {
            assertThatThrownBy(() -> LanOrigins.parse(bad)).as(bad).isInstanceOf(IllegalStateException.class)
                    .hasMessageContaining("clixsell.cors.allowed-origins");
        }
        StringBuilder many = new StringBuilder();
        for (int i = 1; i <= 21; i++) many.append("http://10.0.0.").append(i).append(',');
        assertThatThrownBy(() -> LanOrigins.parse(many.toString())).hasMessageContaining("at most 20");
    }
}
