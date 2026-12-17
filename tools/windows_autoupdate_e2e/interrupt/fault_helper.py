"""ClixSell POS - TEST ONLY fault injector for the interrupted V10 -> V11 update tests (disposable machines only).

It never changes a ClixSell binary or the database contents. It waits until the INSTALLED updater's journal reaches
a given phase (the old server is stopped and the pre-update backup is written), then creates ONE outside condition
that the unmodified new version meets when it starts, and keeps it until the test creates the release file:

  lock-exclusive  BEGIN EXCLUSIVE on the store database: the new server cannot even read it, so it stops before the
                  V11 pre-flight, before the V11 backup and before any schema write.
  lock-reserved   BEGIN IMMEDIATE (a pending write) on the store database: the new server can read, so the V11
                  pre-flight passes and the V11 backup is written; the first schema statement inside the V11
                  transaction then fails with SQLITE_BUSY and is rolled back (an exception, not a process exit).
  port            listens on the server port: the new server migrates to V11 and commits, then cannot open its web
                  port and exits, so the updater's health check fails AFTER the commit.

The ready file records when and in which journal phase the condition started (proof of the timing).
Usage:
  python fault_helper.py MODE --journal J --phases BACKED_UP,SWITCHING --db DB --port 8080 --ready R --release X
         --max-seconds 1800
"""
import argparse
import datetime
import json
import os
import socket
import sqlite3
import sys
import time


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def read_phase(journal):
    try:
        with open(journal, encoding="utf-8") as f:
            return json.load(f).get("phase")
    except (OSError, ValueError):
        return None


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("mode", choices=["lock-exclusive", "lock-reserved", "port"])
    p.add_argument("--journal", required=True)
    p.add_argument("--phases", default="BACKED_UP,SWITCHING,SWITCHED")
    p.add_argument("--db")
    p.add_argument("--port", type=int, default=8080)
    p.add_argument("--ready", required=True)
    p.add_argument("--release", required=True)
    p.add_argument("--max-seconds", type=int, default=1800)
    p.add_argument("--arm-timeout", type=int, default=3600)
    a = p.parse_args(argv)
    if not (os.environ.get("GITHUB_ACTIONS") == "true" or os.environ.get("CLIXSELL_E2E_DISPOSABLE_MACHINE") == "1"):
        print("refusing to run: disposable test machines only", file=sys.stderr)
        return 2
    phases = set(a.phases.split(","))
    end = time.time() + a.arm_timeout
    seen = None
    while time.time() < end:
        seen = read_phase(a.journal)
        if seen in phases:
            break
        time.sleep(0.05)
    else:
        print(f"journal never reached {sorted(phases)} (last {seen})", file=sys.stderr)
        return 3
    armed_phase = seen
    held = None
    if a.mode.startswith("lock"):
        deadline = time.time() + 60
        while True:
            try:
                c = sqlite3.connect(a.db, isolation_level=None, timeout=0)
                c.execute("BEGIN EXCLUSIVE" if a.mode == "lock-exclusive" else "BEGIN IMMEDIATE")
                held = c
                break
            except sqlite3.OperationalError as e:
                if time.time() > deadline:
                    print(f"could not lock the database: {e}", file=sys.stderr)
                    return 4
                time.sleep(0.05)
    else:
        deadline = time.time() + 60
        while True:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                try:
                    s.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
                except OSError:
                    pass
            try:
                s.bind(("0.0.0.0", a.port))
                s.listen(1)
                held = s
                break
            except OSError as e:
                s.close()
                if time.time() > deadline:
                    print(f"could not listen on port {a.port}: {e}", file=sys.stderr)
                    return 4
                time.sleep(0.1)
    info = {"mode": a.mode, "armedAt": now(), "journalPhaseWhenArmed": armed_phase, "pid": os.getpid()}
    with open(a.ready + ".tmp", "w", encoding="utf-8") as f:
        json.dump(info, f)
    os.replace(a.ready + ".tmp", a.ready)
    print(json.dumps(info), flush=True)
    stop = time.time() + a.max_seconds
    while time.time() < stop and not os.path.exists(a.release):
        time.sleep(0.1)
    if a.mode.startswith("lock"):
        held.execute("ROLLBACK")
    held.close()
    info["releasedAt"] = now()
    info["releasedBy"] = "release file" if os.path.exists(a.release) else "max-seconds"
    with open(a.ready + ".tmp", "w", encoding="utf-8") as f:
        json.dump(info, f)
    os.replace(a.ready + ".tmp", a.ready)
    print(json.dumps(info), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
