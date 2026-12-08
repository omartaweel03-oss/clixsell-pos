package com.clixsell.updater;

import java.io.IOException;
import java.util.concurrent.TimeUnit;

/**
 * The installer's own record in HKLM\Software\ClixSell (64-bit view). ClixSell_Setup.exe refuses to install a build or
 * database schema OLDER than what it finds there, so the updater must keep it current:
 * the schema is raised BEFORE a new version can migrate the database (so even a failed update leaves older installers
 * refusing), the version and build once the update is verified.
 */
public interface InstallRegistry {

    void recordSchema(int schema) throws IOException;

    void recordInstalled(String version, String versionDir, int build, int schema) throws IOException;

    static InstallRegistry forPlatform() {
        return System.getProperty("os.name", "").toLowerCase().startsWith("windows") ? new Reg() : NONE;
    }

    InstallRegistry NONE = new InstallRegistry() {
        @Override
        public void recordSchema(int schema) {
        }

        @Override
        public void recordInstalled(String version, String versionDir, int build, int schema) {
        }
    };

    final class Reg implements InstallRegistry {
        private static final String KEY = "HKLM\\Software\\ClixSell";

        @Override
        public void recordSchema(int schema) throws IOException {
            add("Schema", "REG_DWORD", Integer.toString(schema));
        }

        @Override
        public void recordInstalled(String version, String versionDir, int build, int schema) throws IOException {
            add("Version", "REG_SZ", version);
            add("VersionDir", "REG_SZ", versionDir);
            add("Build", "REG_DWORD", Integer.toString(build));
            add("Schema", "REG_DWORD", Integer.toString(schema));
        }

        private static void add(String name, String type, String data) throws IOException {
            if (!data.matches("^[0-9A-Za-z.-]{1,64}$")) throw new IOException("unexpected registry value " + data);
            Process p = new ProcessBuilder("reg.exe", "add", KEY, "/v", name, "/t", type, "/d", data, "/f", "/reg:64")
                    .redirectErrorStream(true).start();
            try {
                p.getInputStream().readAllBytes();
                if (!p.waitFor(30, TimeUnit.SECONDS) || p.exitValue() != 0) throw new IOException("could not write " + KEY + "\\" + name);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new IOException("interrupted");
            }
        }
    }
}
