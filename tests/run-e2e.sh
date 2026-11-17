#!/usr/bin/env bash
# Disposable full-stack test run: temporary data and log directories, default ports, automatic
# shutdown. Refuses to start if any default port is occupied. Evidence stays in the printed dir.
# Usage: tests/run-e2e.sh tick|tick-x
set -euo pipefail
cd "$(dirname "$0")/.."
level=${1:?Usage: tests/run-e2e.sh tick|tick-x}
case "$level" in tick|tick-x) ;; *) echo "Usage: tests/run-e2e.sh tick|tick-x" >&2; exit 2 ;; esac
command -v q >/dev/null || { echo "q is not on PATH" >&2; exit 2; }
ports="5010 5011 5012 5013 5014 5016"
[[ "$level" == tick-x ]] && ports="$ports 5015 5017"
python3 - $ports <<'PY'
import socket, sys
for port in map(int, sys.argv[1:]):
    with socket.socket() as s:
        if s.connect_ex(('127.0.0.1', port)) == 0:
            raise SystemExit(f'Port {port} already occupied; stop that stack first.')
PY
run_dir=$(mktemp -d "${TMPDIR:-/tmp}/rte-${level}.XXXXXX")
config=$run_dir/env
cat > "$config" <<CONFIG
. "$(pwd -P)/samples/sample_env"
export TPLOG_DIR="$run_dir/tplogs"
export HDB_DIR="$run_dir/hdb"
export IDB_DIR="$run_dir/idb"
export PROCESS_LOG_DIR="$run_dir/proclogs"
CONFIG
# tick-x: flush every minute on a 1s feed, so the IDB tier is genuinely exercised by the
# E2E's end-of-day check and the IDB restart check, rather than passing while empty
[[ "$level" == tick-x ]] && printf 'export FLUSH_INTV_MIN=1\nexport FH_TIMER=1000\n' >> "$config"
. "$config"
trap '"./$level/scripts/shutdown.sh" -e "$config"; echo "Test evidence: $run_dir"' EXIT
"./$level/scripts/startup.sh" -e "$config"
python3 - $ports <<'PY'
import socket, sys, time
for port in map(int, sys.argv[1:]):
    for attempt in range(100):
        with socket.socket() as s:
            if s.connect_ex(('127.0.0.1', port)) == 0:
                break
        time.sleep(.1)
    else:
        raise SystemExit(f'Process on port {port} did not start')
PY
# The gateway retries connections on a 60s cadence; ready.q forces a reconnect so the run does
# not depend on process launch order.
q tests/ready.q </dev/null
q tests/heat-index-test.q </dev/null
q tests/harness-test.q </dev/null
python3 tests/test_lifecycle.py 2>&1 | tee "$run_dir/lifecycle.out"
q tests/system-test.q -level "$level" -envFile "$config" </dev/null | tee "$run_dir/system.out"
python3 tests/http-qa.py 2>&1 | tee "$run_dir/http-qa.out"
q tests/api-docs.q -level "$level" </dev/null
[[ "$level" != tick-x ]] || q tests/wait-flush.q </dev/null
q "$level/tests/e2e-test.q" -gwPort 5013 -tpPort 5010 -fhPort 5014 \
    -procName e2e -envFile "$config" </dev/null | tee "$run_dir/e2e.out"
cat "$run_dir"/proclogs/e2e_*.log
q tests/recovery-test.q -level "$level" -envFile "$config" </dev/null | tee "$run_dir/recovery.out"
