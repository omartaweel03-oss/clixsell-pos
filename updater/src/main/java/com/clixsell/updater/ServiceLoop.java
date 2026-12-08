package com.clixsell.updater;

import java.time.Duration;
import java.util.Random;
import java.util.concurrent.Callable;
import java.util.function.Consumer;
import java.util.function.Supplier;

/** The schedule of the ClixSellUpdater service (testable without waiting hours: the sleeper is the only clock). */
final class ServiceLoop {

    record Settings(boolean enabled, String environment, Duration interval, Duration initialDelay, Duration deferredRetry,
                    Supplier<UpdateOrchestrator> orchestrator) {
    }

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

    int run() throws Exception {
        log.accept("ClixSell updater service started (updater " + UpdatePolicy.UPDATER_VERSION + ")");
        Settings s = settings.call();
        UpdateOrchestrator.Result repaired = s.orchestrator().get().recover();
        log.accept("start-up repair: " + repaired.outcome());
        Duration next = s.initialDelay();
        int checks = 0;
        while (!stopping && (maxChecks < 0 || checks < maxChecks)) {
            if (!sleeper.sleep(next)) break;
            try {
                s = settings.call();   // settings are re-read every time (an administrator may change them)
            } catch (Exception e) {
                log.accept("ERROR: updater settings unreadable (" + e.getMessage() + "); no update attempted");
                next = Duration.ofHours(1);
                continue;
            }
            checks++;
            if (!s.enabled()) {
                log.accept("automatic updates are DISABLED: no approved " + s.environment() + " release key is built in (no request made)");
                next = s.interval();
                continue;
            }
            UpdateOrchestrator.Result r = s.orchestrator().get().runOnce();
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
