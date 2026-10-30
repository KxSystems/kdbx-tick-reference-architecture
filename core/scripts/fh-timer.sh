#!/bin/bash
# Start or stop the feedhandler publish timer without restarting the FH process.
# Source this file to expose start_fh_timer and stop_fh_timer:
#
#   source ./core/scripts/fh-timer.sh            # or: ENV_FILE=.env source ./core/scripts/fh-timer.sh
#   start_fh_timer   # publish every $FH_TIMER ms
#   stop_fh_timer    # pause publishing
#
# FH_PORT / FH_TIMER come from the composed environment (your ENV_FILE, then core.env).
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/launch.sh"
ra_init
ra_env_compose "${ENV_FILE:-}"

start_fh_timer() {
  echo "fh:hopen \`::$FH_PORT; fh\"\\\\t $FH_TIMER\";exit 0" | q -q
  echo "FH timer started on port $FH_PORT at $FH_TIMER ms"
}

stop_fh_timer() {
  echo "fh:hopen \`::$FH_PORT; fh\"\\\\t 0\";exit 0" | q -q
  echo "FH timer stopped on port $FH_PORT"
}
