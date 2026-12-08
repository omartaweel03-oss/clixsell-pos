package com.clixsell.updater;

import java.nio.file.Path;

/** Child process for the duplicate-updater test: holds the updater lock until it is killed. */
public final class LockHolder {
    public static void main(String[] args) throws Exception {
        try (UpdaterLock l = UpdaterLock.acquire(Path.of(args[0]))) {
            System.out.println("LOCKED");
            System.out.flush();
            Thread.sleep(120_000);
        }
    }
}
