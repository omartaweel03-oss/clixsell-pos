package com.clixsell.pos;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;

/** Starts the ClixSell POS backend on http://localhost:8080. */
@SpringBootApplication
public class ClixsellBackendApplication {

    public static void main(String[] args) {
        // "sync-keygen <file>": create the store server's Ed25519 key file and exit (no server, no database)
        if (args.length > 0 && args[0].equals("sync-keygen")) {
            System.exit(com.clixsell.pos.sync.SyncKeys.keygenCli(java.util.Arrays.copyOfRange(args, 1, args.length),
                    System.out, System.err));
        }
        // "restore ...": the offline restore tool (server stopped; see RestoreTool), then exit
        if (args.length > 0 && args[0].equals("restore")) {
            System.exit(com.clixsell.pos.backup.RestoreTool.run(java.util.Arrays.copyOfRange(args, 1, args.length),
                    System.out, System.err));
        }
        SpringApplication.run(ClixsellBackendApplication.class, args);
    }
}
