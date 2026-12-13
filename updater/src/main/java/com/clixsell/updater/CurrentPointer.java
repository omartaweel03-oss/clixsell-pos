package com.clixsell.updater;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.concurrent.TimeUnit;

/**
 * The "current" link: Program Files\ClixSell\current -> versions\&lt;dir&gt;. The service definition and the app
 * shortcuts point through it, so switching it switches the version. Windows: a directory junction (the same kind the
 * installer creates; "rmdir" removes only the link, never the files). Elsewhere (tests): a symbolic link.
 */
public interface CurrentPointer {

    /** The version folder name "current" points to, or null when there is no link. */
    String target() throws IOException;

    void switchTo(String versionDir) throws IOException;

    static CurrentPointer forPlatform(Path appDir) {
        return System.getProperty("os.name", "").toLowerCase().startsWith("windows")
                ? new Junction(appDir) : new Symlink(appDir);
    }

    final class Symlink implements CurrentPointer {
        private final Path appDir;

        public Symlink(Path appDir) {
            this.appDir = appDir;
        }

        @Override
        public String target() throws IOException {
            Path c = appDir.resolve("current");
            if (!Files.exists(c, LinkOption.NOFOLLOW_LINKS)) return null;
            if (!Files.isSymbolicLink(c)) throw new IOException(c + " is not a link: not touched");
            return Files.readSymbolicLink(c).getFileName().toString();
        }

        @Override
        public void switchTo(String versionDir) throws IOException {
            Path target = appDir.resolve("versions").resolve(versionDir);
            if (!Files.isDirectory(target)) throw new IOException("version folder missing: " + target);
            target();   // refuses a real folder named "current"
            Path tmp = appDir.resolve("current.new");
            Files.deleteIfExists(tmp);
            Files.createSymbolicLink(tmp, target);
            Files.move(tmp, appDir.resolve("current"), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
        }
    }

    final class Junction implements CurrentPointer {
        private final Path appDir;

        public Junction(Path appDir) {
            this.appDir = appDir;
        }

        @Override
        public String target() throws IOException {
            Path c = appDir.resolve("current");
            if (!Files.exists(c, LinkOption.NOFOLLOW_LINKS)) return null;
            Path real = c.toRealPath();
            Path versions = appDir.resolve("versions").toRealPath();
            if (real.equals(c.toAbsolutePath()) || !versions.equals(real.getParent())) {
                throw new IOException(c + " is not a junction into versions\\: not touched");
            }
            return real.getFileName().toString();
        }

        /**
         * Windows cannot replace a directory link in one step, so the window without a "current" link is kept as
         * short as possible: the new link is made first (current.new), then the old one is removed and the new one
         * renamed. If a power failure still hits that window, the updater (whose service runs from its own version
         * folder, not through "current") puts the link back at its next start (see UpdateOrchestrator.recover).
         */
        @Override
        public void switchTo(String versionDir) throws IOException {
            Path c = appDir.resolve("current");
            Path n = appDir.resolve("current.new");
            Path target = appDir.resolve("versions").resolve(versionDir);
            if (!Files.isDirectory(target)) throw new IOException("version folder missing: " + target);
            String before = target();                                    // refuses a real folder named "current"
            if (Files.exists(n, LinkOption.NOFOLLOW_LINKS)) {
                if (!Files.isSymbolicLink(n) && !isJunction(n)) throw new IOException(n + " is not a link: not touched");
                cmd("rmdir", n.toString());                              // a leftover link only
            }
            cmd("mklink", "/J", n.toString(), target.toString());
            if (before != null) cmd("rmdir", c.toString());              // removes the LINK only
            try {
                Files.move(n, c);                                        // renames the link itself
            } catch (IOException e) {
                cmd("ren", n.toString(), "current");
            }
            if (!versionDir.equals(target())) throw new IOException("could not point " + c + " to " + target);
        }

        private static boolean isJunction(Path p) {
            try {
                Object o = Files.readAttributes(p, "dos:attributes", LinkOption.NOFOLLOW_LINKS).get("attributes");
                return o instanceof Integer a && (a & 0x400) != 0;     // FILE_ATTRIBUTE_REPARSE_POINT
            } catch (IOException | UnsupportedOperationException | IllegalArgumentException e) {
                return false;
            }
        }

        private static void cmd(String... args) throws IOException {
            String[] full = new String[args.length + 3];
            full[0] = "cmd.exe";
            full[1] = "/d";
            full[2] = "/c";
            System.arraycopy(args, 0, full, 3, args.length);
            Process p = new ProcessBuilder(full).redirectErrorStream(true).start();
            try {
                p.getInputStream().readAllBytes();
                if (!p.waitFor(60, TimeUnit.SECONDS) || p.exitValue() != 0) throw new IOException(String.join(" ", args) + " failed");
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new IOException("interrupted");
            }
        }
    }
}
