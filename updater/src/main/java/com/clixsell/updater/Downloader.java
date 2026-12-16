package com.clixsell.updater;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.time.Duration;

/**
 * Downloads a file of KNOWN size and SHA-256 into the updater's own download folder. Resumes an interrupted
 * download with an HTTP Range request (".partial" file), retries network errors with back-off, never accepts more
 * bytes than announced, and only returns a file whose size and hash both match. A file that fails the hash is
 * deleted (never used, never kept as a resume base).
 */
public final class Downloader {

    public interface Sleeper {
        void sleep(Duration d) throws InterruptedException;
    }

    private final HttpClient http;
    private final int maxAttempts;
    private final Duration firstBackoff;
    private final Sleeper sleeper;

    public Downloader(HttpClient http, int maxAttempts, Duration firstBackoff, Sleeper sleeper) {
        this.http = http;
        this.maxAttempts = maxAttempts;
        this.firstBackoff = firstBackoff;
        this.sleeper = sleeper;
    }

    public static HttpClient defaultClient() {
        return HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(20)).followRedirects(HttpClient.Redirect.NORMAL).build();
    }

    /** Small documents (manifest, signature): whole body, refused above {@code maxBytes}. */
    public byte[] fetchSmall(URI uri, int maxBytes) throws UpdateRejected {
        UpdateRejected last = null;
        for (int attempt = 1; attempt <= maxAttempts; attempt++) {
            try {
                HttpResponse<InputStream> r = http.send(request(uri).build(), HttpResponse.BodyHandlers.ofInputStream());
                try (InputStream in = r.body()) {
                    if (r.statusCode() != 200) throw new IOException("HTTP " + r.statusCode() + " for " + uri);
                    byte[] b = in.readNBytes(maxBytes + 1);
                    if (b.length > maxBytes) throw new UpdateRejected(UpdateRejected.Code.SIZE_MISMATCH, uri + " is larger than " + maxBytes + " bytes");
                    return b;
                }
            } catch (IOException e) {
                last = new UpdateRejected(UpdateRejected.Code.NETWORK, e.getMessage());
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new UpdateRejected(UpdateRejected.Code.NETWORK, "interrupted");
            }
            backoff(attempt);
        }
        throw last;
    }

    public Path download(URI uri, Path target, long size, String sha256) throws UpdateRejected, IOException {
        Files.createDirectories(target.getParent());
        if (Files.isRegularFile(target) && Files.size(target) == size && Files2.sha256(target).equals(sha256)) return target;
        Files.deleteIfExists(target);
        Path partial = target.resolveSibling(target.getFileName() + ".partial");
        UpdateRejected last = null;
        for (int attempt = 1; attempt <= maxAttempts; attempt++) {
            try {
                transfer(uri, partial, size);
                break;
            } catch (IOException e) {
                last = new UpdateRejected(UpdateRejected.Code.NETWORK, e.getMessage() + " (attempt " + attempt + ", "
                        + (Files.exists(partial) ? Files.size(partial) : 0) + " of " + size + " bytes kept for resume)");
                if (attempt == maxAttempts) throw last;
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new UpdateRejected(UpdateRejected.Code.NETWORK, "interrupted");
            }
            backoff(attempt);
        }
        if (Files.size(partial) != size) {
            Files.deleteIfExists(partial);
            throw new UpdateRejected(UpdateRejected.Code.SIZE_MISMATCH, "downloaded size differs from the manifest");
        }
        String actual = Files2.sha256(partial);
        if (!actual.equals(sha256)) {
            Files.deleteIfExists(partial);
            throw new UpdateRejected(UpdateRejected.Code.HASH_MISMATCH, "package SHA-256 " + actual + " is not the signed " + sha256);
        }
        Files.move(partial, target, StandardCopyOption.REPLACE_EXISTING);
        return target;
    }

    private void transfer(URI uri, Path partial, long size) throws IOException, InterruptedException, UpdateRejected {
        long have = Files.exists(partial) ? Files.size(partial) : 0;
        if (have > size) {
            Files.delete(partial);
            have = 0;
        }
        if (have == size) return;
        HttpRequest.Builder rb = request(uri);
        if (have > 0) rb.header("Range", "bytes=" + have + "-");
        HttpResponse<InputStream> r = http.send(rb.build(), HttpResponse.BodyHandlers.ofInputStream());
        try (InputStream in = r.body()) {
            boolean append;
            if (r.statusCode() == 206 && have > 0) {
                String cr = r.headers().firstValue("Content-Range").orElse("");
                if (!cr.startsWith("bytes " + have + "-")) throw new IOException("unexpected Content-Range '" + cr + "'");
                append = true;
            } else if (r.statusCode() == 200) {
                append = false;   // the server ignored the range: start again
                have = 0;
            } else {
                throw new IOException("HTTP " + r.statusCode() + " for " + uri);
            }
            try (OutputStream out = Files.newOutputStream(partial, StandardOpenOption.CREATE, StandardOpenOption.WRITE,
                    append ? StandardOpenOption.APPEND : StandardOpenOption.TRUNCATE_EXISTING)) {
                byte[] buf = new byte[64 * 1024];
                long total = have;
                long lastReport = 0;
                int n;
                progress.bytes(total, size);
                while ((n = in.read(buf)) > 0) {
                    total += n;
                    if (total > size) {
                        throw new UpdateRejected(UpdateRejected.Code.SIZE_MISMATCH, "the server sent more than the signed " + size + " bytes");
                    }
                    out.write(buf, 0, n);
                    long t = System.nanoTime();
                    if (t - lastReport > 1_000_000_000L || total == size) {   // at most once a second: real bytes written
                        lastReport = t;
                        progress.bytes(total, size);
                    }
                }
            }
        } catch (UpdateRejected e) {
            Files.deleteIfExists(partial);
            throw e;
        }
        if (Files.size(partial) < size) throw new IOException("connection ended early");
    }

    /** Download progress (bytes really written to the .partial file so far, of the signed size). Display only. */
    public interface Progress {
        void bytes(long done, long total);
    }

    private volatile Progress progress = (d, s) -> { };

    /** Sets where download progress goes (the updater's status report); never affects the download itself. */
    public Downloader onProgress(Progress p) {
        this.progress = p == null ? (d, s) -> { } : (d, s) -> {
            try {
                p.bytes(d, s);
            } catch (RuntimeException ignored) {
                // display only
            }
        };
        return this;
    }

    private static HttpRequest.Builder request(URI uri) {
        return HttpRequest.newBuilder(uri).timeout(Duration.ofMinutes(5)).header("User-Agent", "ClixSell-Updater/" + UpdatePolicy.UPDATER_VERSION);
    }

    private void backoff(int attempt) throws UpdateRejected {
        try {
            sleeper.sleep(firstBackoff.multipliedBy(1L << Math.min(attempt - 1, 6)));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new UpdateRejected(UpdateRejected.Code.NETWORK, "interrupted");
        }
    }
}
