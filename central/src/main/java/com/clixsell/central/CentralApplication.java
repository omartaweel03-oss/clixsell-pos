package com.clixsell.central;

import com.clixsell.central.admin.CentralAdmin;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.context.annotation.Bean;

import java.time.Clock;
import java.util.Arrays;

/**
 * ClixSell central sync service (Offline and Sync, Phase 3) — for local testing against a disposable PostgreSQL.
 * {@code java -jar clixsell-central.jar} serves the ingest API; {@code java -jar clixsell-central.jar admin ...} runs
 * one administration command (register an installation, its stores and public keys, rotate, revoke, status).
 */
@SpringBootApplication
public class CentralApplication {

    public static void main(String[] args) throws Exception {
        if (args.length > 0 && args[0].equals("admin")) {
            System.exit(CentralAdmin.run(Arrays.copyOfRange(args, 1, args.length), System.out, System.err));
        }
        SpringApplication.run(CentralApplication.class, args);
    }

    @Bean
    Clock clock() {
        return Clock.systemUTC();
    }
}
