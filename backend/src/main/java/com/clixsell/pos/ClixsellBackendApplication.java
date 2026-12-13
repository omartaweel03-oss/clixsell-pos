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
        // "db-check --database <file>": read-only SQLite integrity check of a (backup) database file, then exit
        if (args.length > 0 && args[0].equals("db-check")) {
            System.exit(com.clixsell.pos.backup.DatabaseCheckTool.run(java.util.Arrays.copyOfRange(args, 1, args.length),
                    System.out, System.err));
        }
        // a failed schema-changing update put the server on hold: refuse to start until an administrator resolves it
        String hold = com.clixsell.pos.system.UpdateHold.check(args);
        if (hold != null) {
            System.err.println(hold);
            System.out.println(hold);   // the service log (WinSW records both)
            System.exit(com.clixsell.pos.system.UpdateHold.EXIT_CODE);
        }
        SpringApplication.run(ClixsellBackendApplication.class, args);
    }
}
