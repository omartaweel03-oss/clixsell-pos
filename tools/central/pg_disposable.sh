#!/usr/bin/env bash
# Disposable local PostgreSQL 16 for central-sync tests (Offline & Sync M3.0). Test use only.
#   start            -> creates a temp cluster on 127.0.0.1:<port> (default 55432), prints an env file path
#   stop <dir>       -> stops that cluster and removes its folder (only a folder this script created)
# The cluster lives in a fresh mktemp folder outside the repository, owned by the "postgres" OS user, listens only
# on 127.0.0.1 with its socket inside the folder, and gets a per-run random password. Nothing else is touched.
set -euo pipefail
PGBIN="${PGBIN:-/usr/lib/postgresql/16/bin}"
PORT="${CLIXSELL_PG_PORT:-55432}"
MARK=".clixsell-disposable-pg"
as_pg() { runuser -u postgres -- "$@"; }

case "${1:-}" in
  start)
    [ -x "$PGBIN/initdb" ] || { echo "PostgreSQL binaries not found in $PGBIN" >&2; exit 2; }
    if (echo > "/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then echo "port $PORT is already in use" >&2; exit 2; fi
    DIR="$(mktemp -d /tmp/clixsell-pg.XXXXXXXX)"
    touch "$DIR/$MARK"
    mkdir "$DIR/data" "$DIR/sock"
    chown -R postgres:postgres "$DIR"
    chmod 700 "$DIR"
    PW="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    printf '%s\n' "$PW" > "$DIR/pwfile"; chown postgres "$DIR/pwfile"; chmod 600 "$DIR/pwfile"
    as_pg "$PGBIN/initdb" -D "$DIR/data" -U postgres --auth=scram-sha-256 --pwfile="$DIR/pwfile" -E UTF8 --locale=C.UTF-8 >"$DIR/initdb.log" 2>&1
    as_pg "$PGBIN/pg_ctl" -D "$DIR/data" -l "$DIR/server.log" -w \
      -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories=$DIR/sock -c fsync=off" start >/dev/null
    PGPASSWORD="$PW" "$PGBIN/psql" -h 127.0.0.1 -p "$PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -q \
      -c "CREATE ROLE clixsell_central LOGIN PASSWORD '$PW'" -c "CREATE DATABASE clixsell_central OWNER clixsell_central"
    {
      echo "export CLIXSELL_PG_URL=jdbc:postgresql://127.0.0.1:$PORT/clixsell_central"
      echo "export CLIXSELL_PG_USER=clixsell_central"
      echo "export CLIXSELL_PG_PASSWORD=$PW"
      echo "export CLIXSELL_PG_DIR=$DIR"
    } > "$DIR/env"
    chmod 600 "$DIR/env"
    rm -f "$DIR/pwfile"
    echo "$DIR/env"
    ;;
  stop)
    DIR="${2:-}"
    case "$DIR" in /tmp/clixsell-pg.????????) ;; *) echo "refusing: '$DIR' is not a folder made by this script" >&2; exit 2;; esac
    [ -f "$DIR/$MARK" ] && [ -f "$DIR/data/PG_VERSION" ] || { echo "refusing: $DIR has no disposable-cluster marker" >&2; exit 2; }
    as_pg "$PGBIN/pg_ctl" -D "$DIR/data" -m fast -w stop >/dev/null 2>&1 || true
    rm -rf --one-file-system -- "$DIR"
    echo "stopped and removed $DIR"
    ;;
  *) echo "usage: $0 start | stop <dir>" >&2; exit 2;;
esac
