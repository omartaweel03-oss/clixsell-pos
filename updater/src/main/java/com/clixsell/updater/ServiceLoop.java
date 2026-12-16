package com.clixsell.updater;

import java.time.Duration;
import java.util.Random;
import java.util.concurrent.Callable;
import java.util.function.Consumer;
import java.util.function.Supplier;

/** The schedule of the ClixSellUpdater service (testable without waiting hours: the sleeper is the only clock). */
final class ServiceLoop {

    record Settings(boolean enabled, String environment, Duration interval, Duration initialDelay, Duration deferredRetry,
                    Supplier<UpdateOrchestrator> orchestrator, StatusReporter reporter) {
        Settings(boolean enabled, String environment, Duration interval, Duration initialDelay, Duration deferredRetry,
                 Supplier<UpdateOrchestrator> orchestrator) {
            this(enabled, environment, interval, initialDelay, deferredRetry, orchestrator, StatusReporter.NONE);
        }
    }

    /** How often a waiting updater tells the server it is alive and asks for "check now" / "postpone". */
    static final Duration POLL = Duration.ofSeconds(30);
    /** The longest postponement the updater honours from one request (the server allows at most 72 h). */
    static final Duration MAX_POSTPONE = Duration.ofHours(72);
    /** Tests: the clock that the (fake) sleeper advances. */
    java.time.Clock clock = java.time.Clock.systemUTC();
    private java.time.Instant lastCheckAt;
    private String lastState = "IDLE";
    private String lastDetail = "waiting for the first check";
    private String[] lastTarget;

    interface Sleeper {
        /** @return false when the service is stopping */
        boolean sleep(Duration d) throws InterruptedException;
    }

    private final Callable<Settings> settings;
    private final Consumer<String> log;
    private final Random random;
    private volatile boolean stopping;
    private final Object wake = new Object();
    Sleeper sleeper = this::sleepUntilStopped;
    /** Tests: stop after this many checks (-1 = run until stopped). */
    int maxChecks = -1;

    ServiceLoop(Callable<Settings> settings, Consumer<String> log, Random random) {
        this.settings = settings;
        this.log = log;
        this.random = random;
    }

    void stop() {
        stopping = true;
        synchronized (wake) {
            wake.notifyAll();
        }
    }

    private boolean sleepUntilStopped(Duration d) throws InterruptedException {
        long end = System.nanoTime() + d.toNanos();
        synchronized (wake) {
            while (!stopping) {
                long left = end - System.nanoTime();
                if (left <= 0) return true;
                wake.wait(Math.max(1, left / 1_000_000));
            }
        }
        return false;
    }

    /** Next wait: the interval with up to 10 % random spread, never shorter than 90 %. */
    Duration jittered(Duration base) {
        long ms = base.toMillis();
        return Duration.ofMillis(ms - (long) (ms * 0.1 * random.nextDouble()));
    }

    /** A recoverable failure left the server not healthy: the repair is retried this soon (M-06). */
    static final Duration RETRY_SOON = Duration.ofMinutes(5);

    static String stateOf(UpdateOrchestrator.Outcome o) {
        return switch (o) {
            case NO_UPDATE -> "UP_TO_DATE";
            case DEFERRED -> "WAITING_FOR_SAFE_TIME";
            case FAILED_NEEDS_ATTENTION -> "NEEDS_ATTENTION";
            default -> o.name();   // REJECTED, INSTALLED, ROLLED_BACK, ABORTED, BUSY, ERROR, REPAIRED, RESOLVED
        };
    }

    /** Records and reports the state the app shows until the next change; returns the administrator's requests. */
    private StatusReporter.Requests setState(Settings s, String state, String detail, String[] target) {
        lastState = state;
        lastDetail = detail;
        lastTarget = target;
        return s.reporter().report(common(stateMap(null), s));
    }

    private java.util.Map<String, Object> stateMap(java.time.Instant nextCheckAt) {
        java.util.Map<String, Object> m = new java.util.LinkedHashMap<>();
        m.put("state", lastState);
        m.put("detail", lastDetail);
        String[] t = lastTarget;
        if (t != null) {
            m.put("fromVersionDir", t[0]);
            m.put("toVersion", t[1]);
            m.put("toBuild", Long.parseLong(t[2]));
            m.put("toVersionDir", t[3]);
        }
        if (nextCheckAt != null) m.put("nextCheckAt", nextCheckAt.toString());
        return m;
    }

    private java.util.Map<String, Object> common(java.util.Map<String, Object> m, Settings s) {
        java.util.Map<String, Object> out = new java.util.LinkedHashMap<>(m);
        Object d = out.get("detail");
        if (d instanceof String str) {
            str = str.replaceAll("\\p{Cntrl}", " ");
            out.put("detail", str.length() > 300 ? str.substring(0, 297) + "..." : str);
        }
        out.put("environment", s.environment());
        out.put("enabled", s.enabled());
        out.put("updaterVersion", (long) UpdatePolicy.UPDATER_VERSION);
        out.put("at", clock.instant().toString());
        return out;
    }

    /**
     * Waits until the next regular check. With a reporter, it wakes every {@link #POLL} to tell the server it is alive
     * (the app shows "next check at ...") and starts at once when a store administrator pressed "Check now".
     * Without one (tests, no local server) it is the plain sleep it always was.
     * @return false when the service is stopping
     */
    private boolean waitForNextCheck(Duration next, Settings s) throws InterruptedException {
        if (s.reporter() == StatusReporter.NONE) return sleeper.sleep(next);
        java.time.Instant due = clock.instant().plus(next);
        while (true) {
            StatusReporter.Requests asked = s.reporter().report(common(stateMap(due), s));
            if (asked.checkRequestedAfter(lastCheckAt)) {
                log.accept("check requested by a store administrator in the app");
                return true;
            }
            Duration left = Duration.between(clock.instant(), due);
            if (left.isZero() || left.isNegative()) return true;
            if (!sleeper.sleep(left.compareTo(POLL) < 0 ? left : POLL)) return false;
        }
    }

    int run() throws Exception {
        log.accept("ClixSell updater service started (updater " + UpdatePolicy.UPDATER_VERSION + ")");
        Settings s = settings.call();
        UpdateOrchestrator.Result repaired = s.orchestrator().get().recover();
        log.accept("start-up repair: " + repaired.outcome());
        boolean repairPending = repaired.retrySoon();
        Duration next = repairPending && RETRY_SOON.compareTo(s.initialDelay()) < 0 ? RETRY_SOON : s.initialDelay();
        int checks = 0;
        lastCheckAt = clock.instant();
        while (!stopping && (maxChecks < 0 || checks < maxChecks)) {
            if (!(repairPending ? sleeper.sleep(next) : waitForNextCheck(next, s))) break;
            if (repairPending) {
                // only the repair (restart of the previous version), no update check: works even with updates disabled
                checks++;
                try {
                    s = settings.call();
                } catch (Exception e) {
                    log.accept("WARNING: updater settings unreadable (" + e.getMessage() + "); repairing with the previous settings");
                }
                UpdateOrchestrator.Result r = s.orchestrator().get().recover();
                repairPending = r.retrySoon();
                next = repairPending ? RETRY_SOON : jittered(s.interval());
                log.accept("repair retry: " + r.outcome() + "; next " + (repairPending ? "repair attempt" : "check") + " in " + next.toMinutes() + " min");
                continue;
            }
            try {
                s = settings.call();   // settings are re-read every time (an administrator may change them)
            } catch (Exception e) {
                log.accept("ERROR: updater settings unreadable (" + e.getMessage() + "); no update attempted");
                next = Duration.ofHours(1);
                continue;
            }
            checks++;
            lastCheckAt = clock.instant();
            if (!s.enabled()) {
                log.accept("automatic updates are DISABLED: no approved " + s.environment() + " release key is built in (no request made)");
                setState(s, "DISABLED", "no approved " + s.environment() + " release key: this computer does not look for updates", null);
                next = s.interval();
                continue;
            }
            StatusReporter.Requests asked = setState(s, "CHECKING", "checking the update feed", null);
            if (asked.postponedAt(clock.instant())) {
                java.time.Instant until = asked.postponedUntil();
                Duration wait = Duration.between(clock.instant(), until);
                if (wait.compareTo(MAX_POSTPONE) > 0) wait = MAX_POSTPONE;
                log.accept("POSTPONED: a store administrator postponed automatic updates until " + until + "; no update attempted");
                setState(s, "POSTPONED", "postponed by a store administrator until " + until, null);
                next = wait.compareTo(s.interval()) < 0 ? wait.plusSeconds(5) : jittered(s.interval());
                log.accept("next check in " + next.toMinutes() + " min");
                continue;
            }
            UpdateOrchestrator o = s.orchestrator().get();
            Settings cur = s;
            o.onStatus(m -> cur.reporter().report(common(m, cur)));
            UpdateOrchestrator.Result r = o.runOnce();
            setState(s, stateOf(r.outcome()), r.detail(), o.target());
            if (r.retrySoon()) {
                repairPending = true;
                next = RETRY_SOON;
                log.accept("the store server is not healthy yet: repair attempt in " + next.toMinutes() + " min");
                continue;
            }
            switch (r.outcome()) {
                case DEFERRED:
                case BUSY:
                    next = s.deferredRetry();
                    break;
                case INSTALLED:
                    log.accept("restarting the updater service so the newly installed updater is used");
                    return Main.RESTART_FOR_NEW_UPDATER;
                default:
                    next = jittered(s.interval());
            }
            log.accept("next check in " + next.toMinutes() + " min");
        }
        log.accept("ClixSell updater service stopped");
        return 0;
    }
}
