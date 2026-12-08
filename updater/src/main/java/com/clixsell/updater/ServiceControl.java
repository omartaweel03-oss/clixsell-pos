package com.clixsell.updater;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.concurrent.TimeUnit;

/** Stops and starts the store server's Windows service. Production: sc.exe; tests: a fake. */
public interface ServiceControl {

    enum State { RUNNING, STOPPED, PENDING, MISSING, UNKNOWN }

    State state();

    /** Graceful stop (WinSW sends Ctrl+C; Spring finishes in-flight requests). true = STOPPED in time. */
    boolean stop(Duration timeout);

    /** true = RUNNING in time (the server's health is checked separately). */
    boolean start(Duration timeout);

    final class Sc implements ServiceControl {
        private final String serviceId;

        public Sc(String serviceId) {
            this.serviceId = serviceId;
        }

        @Override
        public State state() {
            String out = run("query", serviceId);
            if (out == null) return State.UNKNOWN;
            if (out.contains("1060")) return State.MISSING;
            if (out.matches("(?s).*STATE\\s+:\\s+4\\s.*")) return State.RUNNING;
            if (out.matches("(?s).*STATE\\s+:\\s+1\\s.*")) return State.STOPPED;
            if (out.matches("(?s).*STATE\\s+:\\s+[2356]\\s.*")) return State.PENDING;
            return State.UNKNOWN;
        }

        @Override
        public boolean stop(Duration timeout) {
            if (state() == State.STOPPED) return true;
            run("stop", serviceId);
            return waitFor(State.STOPPED, timeout);
        }

        @Override
        public boolean start(Duration timeout) {
            if (state() == State.RUNNING) return true;
            run("start", serviceId);
            return waitFor(State.RUNNING, timeout);
        }

        private boolean waitFor(State s, Duration timeout) {
            long end = System.nanoTime() + timeout.toNanos();
            while (System.nanoTime() < end) {
                if (state() == s) return true;
                try {
                    Thread.sleep(1000);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return false;
                }
            }
            return state() == s;
        }

        private static String run(String... args) {
            String[] full = new String[args.length + 1];
            full[0] = "sc.exe";
            System.arraycopy(args, 0, full, 1, args.length);
            try {
                Process p = new ProcessBuilder(full).redirectErrorStream(true).start();
                String out = new String(p.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
                return p.waitFor(60, TimeUnit.SECONDS) ? out : null;
            } catch (IOException e) {
                return null;
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return null;
            }
        }
    }
}
