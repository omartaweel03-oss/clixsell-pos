#!/usr/bin/env bash
# ClixSell end-to-end checks on DISPOSABLE demo databases only.
#
#   CLIXSELL_E2E=1 tools/e2e/run.sh <backend.jar> <flutter-web-build-dir> [suite ...]
#   suites: api settings reports guardian full pos supplier purchase communication purchase-ui import-export shift store-ops store-ops-ui cheque-ui resilience offline-internet fx-ui fx-integrity pos-link ai product-requests product-requests-off product-requests-ui   (default: all, in this order)
#
# For every suite: a new folder from mktemp (outside the project) with a marker file and a
# random token, a new backend started there with the demo profile on <folder>/e2e.db, the
# suite, then the backend is stopped and ONLY that folder is removed. Logs and screenshots go
# to tools/e2e/out/<suite>/ (never a database). The scripts refuse to run without the
# variables set here (safety.py / safety.js). Never point anything at backend/clixsell.db.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
PROJECT=$(cd "$HERE/../.." && pwd)

if [ "${CLIXSELL_E2E:-}" != "1" ]; then
  echo "Refusing to run: set CLIXSELL_E2E=1 to confirm this is a test environment." >&2; exit 2
fi
if [ $# -lt 2 ]; then
  echo "Usage: CLIXSELL_E2E=1 $0 <backend.jar> <flutter-web-build-dir> [api settings reports guardian full pos supplier purchase communication purchase-ui import-export shift store-ops store-ops-ui cheque-ui resilience offline-internet fx-ui fx-integrity pos-link ai product-requests product-requests-off product-requests-ui]" >&2; exit 2
fi
JAR=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
WEB=$(cd "$2" && pwd)
shift 2
SUITES=("$@"); [ ${#SUITES[@]} -eq 0 ] && SUITES=(api settings reports guardian full pos supplier purchase communication purchase-ui import-export shift store-ops store-ops-ui cheque-ui resilience offline-internet fx-ui fx-integrity pos-link ai product-requests product-requests-off product-requests-ui)
[ -f "$JAR" ] || { echo "No such jar: $JAR" >&2; exit 2; }
[ -f "$WEB/index.html" ] || { echo "Not a Flutter web build: $WEB" >&2; exit 2; }

# P4-D8: browser suites only run against a web build made from exactly the current sources
# (fingerprint of the file contents, written by build_web.sh; not file times).
UI_SUITES=" reports guardian full pos supplier purchase-ui import-export store-ops-ui cheque-ui resilience offline-internet fx-ui fx-integrity product-requests-ui "
needs_ui=0
for s_ in "${SUITES[@]:-}"; do case "$UI_SUITES" in *" $s_ "*) needs_ui=1;; esac; done
if [ ${#SUITES[@]} -eq 0 ] || [ $needs_ui -eq 1 ]; then
  want="$("$HERE/web_stamp.sh")"
  have="$(sed -n 's/^stamp=//p' "$WEB/.clixsell_web_stamp" 2>/dev/null || true)"
  if [ "$want" != "$have" ]; then
    echo "Refusing to run browser suites: $WEB was not built from the current sources" >&2
    echo "  (expected stamp $want, found '${have:-none}'). Run tools/e2e/build_web.sh first." >&2
    exit 2
  fi
  echo "Web build matches the current sources (stamp $want, $(sed -n 's/^commit=//p' "$WEB/.clixsell_web_stamp"))"
fi

port_busy() { python3 -c "import socket,sys; s=socket.socket(); s.settimeout(1); sys.exit(0 if s.connect_ex(('127.0.0.1', $1)) == 0 else 1)"; }
for port in 8080 8090; do
  if port_busy $port; then
    echo "Refusing to run: port $port is already in use (it may be a REAL ClixSell backend). Stop it first." >&2; exit 2
  fi
done

# Optional, TEST ONLY: run the whole stack (backend, scripts, browser) on a simulated date, e.g.
#   CLIXSELL_E2E_FAKETIME="2027-01-01 08:30:00" ... run.sh ... guardian
# One shared offset (libfaketime "+N" seconds) for every process, so the backend and the checks agree to the
# second and time keeps running. Used to prove the date-dependent suites on the 1st of a month, in January
# and around 29 February. Nothing is faked unless this variable is set.
if [ -n "${CLIXSELL_E2E_FAKETIME:-}" ]; then
  FT_LIB=""
  for f in /usr/lib/x86_64-linux-gnu/faketime/libfaketime.so.1 /usr/lib/faketime/libfaketime.so.1 /usr/local/lib/faketime/libfaketime.so.1; do
    [ -f "$f" ] && { FT_LIB=$f; break; }
  done
  [ -n "$FT_LIB" ] || { echo "CLIXSELL_E2E_FAKETIME needs libfaketime (apt-get install faketime)" >&2; exit 2; }
  target=$(date -d "$CLIXSELL_E2E_FAKETIME" +%s) || { echo "Bad CLIXSELL_E2E_FAKETIME: $CLIXSELL_E2E_FAKETIME" >&2; exit 2; }
  offset=$(( target - $(date +%s) ))
  # libfaketime: "+N" or "-N" ("+-N" is silently ignored = the real date, seen on a past date)
  if [ "$offset" -ge 0 ]; then offset="+$offset"; fi
  export LD_PRELOAD="$FT_LIB" FAKETIME="$offset" FAKETIME_DONT_FAKE_MONOTONIC=1
  seen=$(date +%s)
  if [ $(( seen - target )) -gt 120 ] || [ $(( target - seen )) -gt 120 ]; then
    echo "E2E STOP: the simulated clock is not in effect (asked $CLIXSELL_E2E_FAKETIME, processes see $(date '+%F %T'))" >&2; exit 2
  fi
  echo "SIMULATED DATE (test only): every process of this run sees $(date '+%Y-%m-%d %H:%M:%S %Z') as now"
fi

export NODE_PATH="${NODE_PATH:-$(npm root -g 2>/dev/null || true)}"
OUT_ROOT="${CLIXSELL_E2E_OUT_ROOT:-$HERE/out}"
BACKEND_PID=""; WEB_PID=""; WORK=""; TOKEN=""
stop_backend() {
  if [ -n "$BACKEND_PID" ]; then kill "$BACKEND_PID" 2>/dev/null || true; wait "$BACKEND_PID" 2>/dev/null || true; BACKEND_PID=""; fi
}
remove_work() {
  # Only the folder this run created, and only if its marker still holds this run's token.
  if [ -n "$WORK" ] && [ -f "$WORK/.clixsell-e2e-disposable" ] && [ "$(cat "$WORK/.clixsell-e2e-disposable")" = "$TOKEN" ] \
     && [ "${CLIXSELL_E2E_KEEP_WORK:-}" != "1" ]; then
    rm -rf -- "$WORK"
  fi
  WORK=""
}
cleanup() { stop_backend; remove_work; [ -n "$WEB_PID" ] && kill "$WEB_PID" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

python3 -m http.server 8090 --bind 127.0.0.1 --directory "$WEB" >/dev/null 2>&1 &
WEB_PID=$!

declare -A RESULT
for suite in "${SUITES[@]}"; do
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/clixsell-e2e.XXXXXXXX")
  case "$WORK" in "$PROJECT"/*) echo "Refusing: work folder inside the project" >&2; exit 2;; esac
  TOKEN=$(python3 -c 'import secrets; print(secrets.token_hex(16))')
  printf '%s' "$TOKEN" > "$WORK/.clixsell-e2e-disposable"
  DB="$WORK/e2e.db"
  OUT="$OUT_ROOT/$suite"; mkdir -p "$OUT"
  # Offline & Sync M1: "offline-internet" runs the backend with NO way out to the internet — every
  # proxy points to a closed local port and the proxy variables are removed — so any outbound call fails.
  NET=()
  # product requests: switched ON only for this suite's disposable backend (the installation default stays OFF)
  EXTRA=(); case "$suite" in product-requests|product-requests-ui) EXTRA=("--clixsell.product-requests.enabled=true");; esac
  if [ "$suite" = "offline-internet" ] || [ "$suite" = "ai" ] || [ "$suite" = "product-requests" ] || [ "$suite" = "product-requests-off" ]; then
    NET=(env -u HTTP_PROXY -u CLIXSELL_GEMINI_API_KEY -u CLIXSELL_GEMINI_API_KEY_FILE -u HTTPS_PROXY -u http_proxy -u https_proxy -u ALL_PROXY -u all_proxy
         "JAVA_TOOL_OPTIONS=-Djava.net.useSystemProxies=false -Dhttp.proxyHost=127.0.0.1 -Dhttp.proxyPort=9 -Dhttps.proxyHost=127.0.0.1 -Dhttps.proxyPort=9 -DsocksProxyHost=127.0.0.1 -DsocksProxyPort=9")
  fi
  (cd "$WORK" && exec ${NET[@]+"${NET[@]}"} java -jar "$JAR" --spring.profiles.active=demo \
      "--spring.datasource.url=jdbc:sqlite:$DB?foreign_keys=on" "--clixsell.db.create-if-missing=true" "--clixsell.backup.dir=$WORK/backups" \
      ${EXTRA[@]+"${EXTRA[@]}"} > "$OUT/backend.log" 2>&1) &
  BACKEND_PID=$!
  ready=0
  for _ in $(seq 1 150); do
    kill -0 "$BACKEND_PID" 2>/dev/null || break
    # Ready = the demo data AND the System Admin exist (two separate start-up tasks whose order
    # is not fixed; a script that logs in as sysadmin too early would otherwise fail).
    code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
      -d '{"username":"neshan.cashier","password":"Cashier-Pass-1"}' http://127.0.0.1:8080/api/auth/login || true)
    sys=$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
      -d '{"username":"sysadmin","password":"Admin12345"}' http://127.0.0.1:8080/api/auth/login || true)
    [ "$code" = "200" ] && [ "$sys" = "200" ] && { ready=1; break; }
    sleep 1
  done
  if [ $ready -ne 1 ]; then echo "[$suite] backend did not start (see $OUT/backend.log)"; RESULT[$suite]=ERROR; stop_backend; remove_work; continue; fi
  export CLIXSELL_E2E=1 CLIXSELL_E2E_WORKDIR="$WORK" CLIXSELL_E2E_TOKEN="$TOKEN" CLIXSELL_E2E_DB="$DB" \
         CLIXSELL_E2E_BACKEND_PID="$BACKEND_PID" CLIXSELL_E2E_OUT="$OUT"
  set +e
  case "$suite" in
    api)      python3 "$HERE/api_check.py" "$DB" ;;
    settings) python3 "$HERE/settings_check.py" "$DB" ;;
    reports)  python3 "$HERE/reports_boundary_check.py" "$DB" && node "$HERE/reports_ui.js" ;;
    guardian) python3 "$HERE/guardian_scenario.py" "$DB" && node "$HERE/guardian_ui.js" ;;
    full)     node "$HERE/full_e2e.js" ;;
    pos)      node "$HERE/real_pos.js" ;;
    supplier) python3 "$HERE/supplier_check.py" "$DB" && node "$HERE/supplier_ui.js" ;;
    purchase) python3 "$HERE/purchase_check.py" "$DB" ;;
    communication) python3 "$HERE/communication_check.py" "$DB" ;;
    shift)    python3 "$HERE/shift_check.py" "$DB" ;;
    store-ops) python3 "$HERE/store_ops_check.py" "$DB" ;;
    store-ops-ui) node "$HERE/store_ops_ui.js" ;;
    cheque-ui) node "$HERE/cheque_refund_ui.js" ;;
    fx-ui)    node "$HERE/fx_ui.js" ;;
    fx-integrity) python3 "$HERE/fx_integrity_check.py" "$DB" ;;
    resilience) python3 "$HERE/resilience_check.py" "$DB" && node "$HERE/resilience_ui.js" resilience ;;
    offline-internet) node "$HERE/resilience_ui.js" offline-internet ;;
    purchase-ui) node "$HERE/purchase_ui.js" ;;
    import-export) node "$HERE/import_export_ui.js" ;;
    pos-link) python3 "$HERE/pos_link_check.py" "$DB" ;;
    ai)       python3 "$HERE/ai_check.py" "$DB" ;;   # no AI key, no internet: AI refused clearly, POS unaffected
    product-requests)     python3 "$HERE/product_requests_check.py" "$DB" on ;;    # V11, switched on for this test only
    product-requests-off) python3 "$HERE/product_requests_check.py" "$DB" off ;;   # V11 default: off, POS unaffected
    product-requests-ui)  node "$HERE/product_requests_ui.js" ;;                     # V11 manager review in the real app
    *)        echo "Unknown suite: $suite"; false ;;
  esac > "$OUT/result.log" 2>&1
  status=$?
  set -e
  grep -E 'PASS [0-9]+ +FAIL|^FAILED|FAILED:|SAFETY STOP|Traceback|Error' "$OUT/result.log" | head -12 | sed "s/^/[$suite] /" || true
  RESULT[$suite]=$([ $status -eq 0 ] && grep -qE 'FAIL 0' "$OUT/result.log" && ! grep -qE 'FAIL [1-9]' "$OUT/result.log" && echo PASS || echo FAIL)
  stop_backend; remove_work
done

echo; echo "Summary (logs in $OUT_ROOT):"
overall=0
for suite in "${SUITES[@]}"; do echo "  $suite: ${RESULT[$suite]}"; [ "${RESULT[$suite]}" = PASS ] || overall=1; done
exit $overall
