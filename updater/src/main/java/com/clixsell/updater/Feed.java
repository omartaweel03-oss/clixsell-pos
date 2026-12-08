package com.clixsell.updater;

import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;

/**
 * Where the newest APPROVED release is announced. The feed is NOT trusted: whatever it returns must still pass the
 * signature, environment, expiry and policy checks.
 */
public interface Feed {

    record Announcement(byte[] manifest, byte[] signature) {
    }

    String MANIFEST = "clixsell-manifest.json";
    String SIGNATURE = "clixsell-manifest.json.sig";
    int MAX_MANIFEST_BYTES = 64 * 1024;

    Announcement latest(Downloader dl) throws UpdateRejected;

    /** A folder or web location that holds the two files (tests, store-local mirror). */
    record Url(URI base) implements Feed {
        @Override
        public Announcement latest(Downloader dl) throws UpdateRejected {
            return new Announcement(dl.fetchSmall(base.resolve(MANIFEST), MAX_MANIFEST_BYTES),
                    dl.fetchSmall(base.resolve(SIGNATURE), MAX_MANIFEST_BYTES));
        }
    }

    /**
     * GitHub Releases "latest": GitHub never returns drafts or pre-releases here, so a release candidate (draft or
     * pre-release) reaches no customer; only the owner marking an approved release as the latest one does.
     */
    record GitHubLatest(URI api, String repo) implements Feed {
        public GitHubLatest {
            if (!repo.matches("^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$") || repo.contains("..")) throw new IllegalArgumentException("repository must be owner/name");
        }

        @Override
        public Announcement latest(Downloader dl) throws UpdateRejected {
            byte[] body = dl.fetchSmall(api.resolve("/repos/" + repo + "/releases/latest"), 2 * 1024 * 1024);
            Map<String, Object> rel;
            try {
                rel = Json.parseObject(new String(body, StandardCharsets.UTF_8));
            } catch (RuntimeException e) {
                throw new UpdateRejected(UpdateRejected.Code.BAD_MANIFEST, "the release feed answer is not valid");
            }
            if (Boolean.TRUE.equals(rel.get("draft")) || Boolean.TRUE.equals(rel.get("prerelease"))) {
                throw new UpdateRejected(UpdateRejected.Code.WRONG_CHANNEL, "the feed returned a draft or pre-release");
            }
            String m = null, s = null;
            if (rel.get("assets") instanceof List<?> assets) {
                for (Object o : assets) {
                    if (!(o instanceof Map<?, ?> a)) continue;
                    if (MANIFEST.equals(a.get("name"))) m = String.valueOf(a.get("browser_download_url"));
                    if (SIGNATURE.equals(a.get("name"))) s = String.valueOf(a.get("browser_download_url"));
                }
            }
            if (m == null || s == null) throw new UpdateRejected(UpdateRejected.Code.BAD_MANIFEST, "the latest release has no signed manifest");
            return new Announcement(dl.fetchSmall(URI.create(m), MAX_MANIFEST_BYTES), dl.fetchSmall(URI.create(s), MAX_MANIFEST_BYTES));
        }
    }
}
