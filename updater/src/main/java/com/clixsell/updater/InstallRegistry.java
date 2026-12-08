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

    /**
     * Writes the values through the .NET registry API of Windows PowerShell, opening the key with ONLY the rights setup
     * granted the updater's virtual account (QueryValues, SetValue). reg.exe asks for more (it creates the key), which
     * the least-privilege account rightly does not have. No modules are loaded and every value is validated first.
     */
    final class Reg implements InstallRegistry {
        private static final String KEY = "HKLM\\Software\\ClixSell";

        @Override
        public void recordSchema(int schema) throws IOException {
            write(new String[][]{{"Schema", "DWord", Integer.toString(schema)}});
        }

        @Override
        public void recordInstalled(String version, String versionDir, int build, int schema) throws IOException {
            write(new String[][]{
                    {"Version", "String", version},
                    {"VersionDir", "String", versionDir},
                    {"Build", "DWord", Integer.toString(build)},
                    {"Schema", "DWord", Integer.toString(schema)}});
        }

        static String script(String[][] values) throws IOException {
            StringBuilder sb = new StringBuilder("$ErrorActionPreference='Stop';"
                    + "$k=[Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Registry64').OpenSubKey('SOFTWARE\\ClixSell',"
                    + "[Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,[System.Security.AccessControl.RegistryRights]'SetValue, QueryValues');"
                    + "if(-not $k){[Console]::Error.WriteLine('key missing');exit 4};try{");
            for (String[] v : values) {
                if (!v[0].matches("^[A-Za-z]{1,32}$") || !v[2].matches("^[0-9A-Za-z.-]{1,64}$")) {
                    throw new IOException("unexpected registry value " + v[0] + "=" + v[2]);
                }
                if (v[1].equals("DWord")) {
                    if (!v[2].matches("^[0-9]{1,9}$")) throw new IOException("unexpected number " + v[0] + "=" + v[2]);
                    sb.append("$k.SetValue('").append(v[0]).append("',[int]").append(Integer.parseInt(v[2]))
                            .append(",[Microsoft.Win32.RegistryValueKind]::DWord);");
                } else {
                    sb.append("$k.SetValue('").append(v[0]).append("','").append(v[2])
                            .append("',[Microsoft.Win32.RegistryValueKind]::String);");
                }
            }
            return sb.append("}finally{$k.Close()}").toString();
        }

        private static void write(String[][] values) throws IOException {
            String root = System.getenv().getOrDefault("SystemRoot", "C:\\Windows");
            String ps = root + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
            Process p = new ProcessBuilder(ps, "-NoProfile", "-NonInteractive", "-Command", script(values))
                    .redirectErrorStream(true).start();
            try {
                String out = new String(p.getInputStream().readAllBytes(), java.nio.charset.StandardCharsets.UTF_8).trim();
                if (!p.waitFor(60, TimeUnit.SECONDS) || p.exitValue() != 0) {
                    if (out.length() > 300) out = out.substring(0, 300);
                    throw new IOException("could not write " + KEY + " (" + values[0][0] + "): " + out);
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new IOException("interrupted");
            }
        }
    }
}
