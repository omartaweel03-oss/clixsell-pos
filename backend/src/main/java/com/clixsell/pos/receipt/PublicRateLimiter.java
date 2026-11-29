package com.clixsell.pos.receipt;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import java.util.ArrayDeque;
import java.util.Deque;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Per-client limit for the public receipt page: at most {@code max} requests per {@code windowSeconds} from one
 * address (the socket's address, not a forwarded header that a client could fake). Bounded memory: the oldest
 * clients are forgotten first.
 */
@Component
public class PublicRateLimiter {

    private static final int MAX_CLIENTS = 10_000;
    private final int max;
    private final long windowMillis;
    private final Map<String, Deque<Long>> hits = new LinkedHashMap<>(16, 0.75f, true) {
        @Override
        protected boolean removeEldestEntry(Map.Entry<String, Deque<Long>> eldest) {
            return size() > MAX_CLIENTS;
        }
    };

    public PublicRateLimiter(@Value("${clixsell.receipt.rate-limit:30}") int max,
                             @Value("${clixsell.receipt.rate-window-seconds:300}") long windowSeconds) {
        this.max = max;
        this.windowMillis = windowSeconds * 1000;
    }

    public synchronized boolean allow(String client) {
        long now = System.currentTimeMillis();
        Deque<Long> d = hits.computeIfAbsent(client == null ? "?" : client, c -> new ArrayDeque<>());
        while (!d.isEmpty() && now - d.peekFirst() > windowMillis) d.pollFirst();
        if (d.size() >= max) return false;
        d.addLast(now);
        return true;
    }

    public synchronized void reset() {
        hits.clear();
    }
}
