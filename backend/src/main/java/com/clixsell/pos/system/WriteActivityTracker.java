package com.clixsell.pos.system;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

import java.io.IOException;
import java.time.Instant;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Automatic updates (update readiness): counts the API requests that may CHANGE store data (POST, PUT, PATCH,
 * DELETE under /api/, except logging in and out) while they run, and remembers when the last one finished.
 * It only observes: it never blocks, delays or changes a request. The updater uses it, through
 * {@link UpdateReadinessController}, to wait until no sale, return, payment or other change is being processed
 * and the store has been quiet for a while.
 */
@Component
public class WriteActivityTracker extends OncePerRequestFilter {

    private final AtomicInteger inFlight = new AtomicInteger();
    private volatile Instant lastFinished;

    static boolean isWrite(HttpServletRequest request) {
        String m = request.getMethod();
        if (!("POST".equals(m) || "PUT".equals(m) || "PATCH".equals(m) || "DELETE".equals(m))) return false;
        String path = request.getRequestURI();
        if (path == null || !path.startsWith("/api/")) return false;
        return !path.equals("/api/auth/login") && !path.equals("/api/auth/logout");
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain chain)
            throws ServletException, IOException {
        if (!isWrite(request)) {
            chain.doFilter(request, response);
            return;
        }
        inFlight.incrementAndGet();
        try {
            chain.doFilter(request, response);
        } finally {
            lastFinished = Instant.now();
            inFlight.decrementAndGet();
        }
    }

    /** Write requests being processed right now. */
    public int inFlight() {
        return inFlight.get();
    }

    /** When the last write request finished, or null when none has run since the server started. */
    public Instant lastFinished() {
        return lastFinished;
    }

    /** Tests only: forget the activity of earlier tests (the server is shared between test classes). */
    void resetForTests() {
        lastFinished = null;
    }
}
