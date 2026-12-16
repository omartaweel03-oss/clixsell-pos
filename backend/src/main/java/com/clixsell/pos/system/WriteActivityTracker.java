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
 * The updater uses it, through {@link UpdateReadinessController}, to wait until no sale, return, payment or other
 * change is being processed and the store has been quiet for a while.
 *
 * <p><b>Update gate</b> (closes the race between "is it safe?" and "stop the server"): {@link #tryCloseGate} checks
 * the conditions and, in the SAME critical section that every new write must pass, refuses all new writes for a
 * limited lease. A write that arrives while the gate is closed gets 503 UPDATE_IN_PROGRESS and changes nothing
 * (the app keeps its cart and the cashier can retry after the update). The gate opens again when the updater says
 * so, when the lease expires, or when the server restarts.</p>
 */
@Component
public class WriteActivityTracker extends OncePerRequestFilter {

    private final AtomicInteger inFlight = new AtomicInteger();
    private volatile Instant lastFinished;
    private final Object gateLock = new Object();
    private Instant gateClosedUntil;   // guarded by gateLock

    static boolean isWrite(HttpServletRequest request) {
        String m = request.getMethod();
        if (!("POST".equals(m) || "PUT".equals(m) || "PATCH".equals(m) || "DELETE".equals(m))) return false;
        String path = request.getRequestURI();
        if (path == null || !path.startsWith("/api/")) return false;
        // logging in/out changes no store data; the update gate is the updater itself (it must not block itself);
        // the update status (updater reports, "check now", "postpone") changes no store data either and must neither
        // restart the quiet period nor be refused while the gate is closed
        return !path.equals("/api/auth/login") && !path.equals("/api/auth/logout") && !path.equals("/api/system/update-gate")
                && !path.startsWith("/api/system/update-status");
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain chain)
            throws ServletException, IOException {
        if (!isWrite(request)) {
            chain.doFilter(request, response);
            return;
        }
        synchronized (gateLock) {
            if (gateClosedLocked(Instant.now())) {
                response.setStatus(HttpServletResponse.SC_SERVICE_UNAVAILABLE);
                response.setHeader("Retry-After", "300");
                response.setContentType("application/json");
                response.setCharacterEncoding("UTF-8");
                response.getWriter().write("{\"status\":503,\"code\":\"UPDATE_IN_PROGRESS\",\"message\":"
                        + "\"The store server is being updated. Nothing was saved. Please try again in a few minutes.\",\"fieldErrors\":{}}");
                return;
            }
            inFlight.incrementAndGet();
        }
        try {
            chain.doFilter(request, response);
        } finally {
            lastFinished = Instant.now();
            inFlight.decrementAndGet();
        }
    }

    private boolean gateClosedLocked(Instant now) {
        return gateClosedUntil != null && now.isBefore(gateClosedUntil);
    }

    /**
     * Closes the gate for {@code lease} when the store is idle: no write in progress, none during the quiet period,
     * and {@code openShifts} reports none (checked while new writes are held back, so nothing can start in between).
     *
     * @return the reasons it was NOT closed; empty = closed
     */
    public java.util.List<String> tryCloseGate(java.time.Duration lease, java.time.Duration quiet,
                                               java.util.function.IntSupplier openShifts) {
        synchronized (gateLock) {
            Instant now = Instant.now();
            java.util.List<String> reasons = new java.util.ArrayList<>();
            if (inFlight.get() > 0) reasons.add("WRITE_IN_PROGRESS");
            Instant last = lastFinished;
            if (last != null && java.time.Duration.between(last, now).compareTo(quiet) < 0) reasons.add("RECENT_ACTIVITY");
            if (openShifts.getAsInt() > 0) reasons.add("OPEN_SHIFTS");
            if (reasons.isEmpty()) gateClosedUntil = now.plus(lease);
            return reasons;
        }
    }

    public void openGate() {
        synchronized (gateLock) {
            gateClosedUntil = null;
        }
    }

    public boolean gateClosed() {
        synchronized (gateLock) {
            return gateClosedLocked(Instant.now());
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

    /** Tests only: pretend the last write finished at {@code when}. */
    void lastFinishedForTests(Instant when) {
        lastFinished = when;
    }

    /** Tests only: forget the activity of earlier tests (the server is shared between test classes). */
    void resetForTests() {
        lastFinished = null;
        openGate();
    }
}
