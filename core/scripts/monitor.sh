#!/bin/bash
# Watchdog: check every expected process is alive and relaunch the dead ones.
# Designed to run from cron (e.g. */1 * * * *) or by hand.
#
# Usage: ./core/scripts/monitor.sh [status] [-e envfile]
#   status   read-only: report [OK]/[DEAD], exit non-zero if anything is down, launch nothing
#
# The desired topology (components, scale, secondaries) is the one startup.sh recorded in
# $PROCESS_LOG_DIR/.topology, so scale changes made through the component scripts are honoured
# and the watchdog never fights them. Safety: a lock makes concurrent runs exit instead of
# double-launching; the pause flag shutdown.sh leaves stops the watchdog resurrecting a stack
# that was stopped on purpose (startup.sh clears it).
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/launch.sh"
ra_init

status_mode=0
args=()
for a in "$@"; do
  if [ "$a" = "status" ]; then status_mode=1; else args+=("$a"); fi
done
set -- ${args[@]+"${args[@]}"}

ENV_FILE=""
while getopts 'e:' flag; do
  case "$flag" in e) ENV_FILE=$OPTARG ;; *) printf "Usage: ./core/scripts/monitor.sh [status] [-e envfile]\n" >&2; exit 1 ;; esac
done
shift $((OPTIND-1))
[ $# -eq 0 ] || { echo "Unexpected argument(s): $*" >&2; printf "Usage: ./core/scripts/monitor.sh [status] [-e envfile]\n" >&2; exit 1; }

ra_env_compose "$ENV_FILE"
# The desired topology (components, RA_SCALE, per-component counts) is the record of the
# running stack, kept current by scale.sh.
if ! ra_read_topology; then
  echo "No topology record at $(ra_topology_file) — start the stack with startup.sh first." >&2
  exit 1
fi
ra_env_compose "$ENV_FILE"
ra_source_hooks
for c in $RA_COMPONENTS; do ra_call "$c" env >/dev/null; done   # launch variables only; the summary lines belong to startup.sh

ts=$(date '+%Y-%m-%dT%H:%M:%S')
lock="${MONITOR_LOCK_FILE:-${MONITOR_STATE_DIR:-$PROCESS_LOG_DIR}/.monitor.lock}"

if [ "$status_mode" != "1" ]; then
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$lock" 2>/dev/null || true
    if ! flock -n 9; then echo "[$ts] another monitor run holds the lock — skipping this tick"; exit 0; fi
  elif [ -f "$lock" ] && kill -0 "$(cat "$lock" 2>/dev/null)" 2>/dev/null; then
    echo "[$ts] another monitor run (pid $(cat "$lock")) is active — skipping this tick"; exit 0
  else
    echo $$ > "$lock"
    trap 'rm -f "$lock"' EXIT
  fi
  if [ -f "$(ra_pause_file)" ]; then
    echo "[$ts] monitor paused ($(ra_pause_file) exists) — not restarting anything."
    echo "  The stack was stopped deliberately. Run ./core/scripts/startup.sh (which clears the flag), or delete the file to re-arm."
    exit 0
  fi
fi

dead=0
restarts=0
for n in $(ra_expected_processes); do
  if ra_proc_alive "$n"; then
    echo "[$ts] [OK]   $n"
    continue
  fi
  if [ "$status_mode" = "1" ]; then
    echo "[$ts] [DEAD] $n"
    dead=$((dead+1))
    continue
  fi
  echo "[$ts] [DEAD] $n — restarting..."
  restarts=$((restarts+1))
  case " $CORE_PROCESSES " in
    *" $n "*) core_launch "$n" ;;
    *)
      for c in $RA_COMPONENTS; do
        if ra_call "$c" owns "$n" 2>/dev/null; then ra_call "$c" restart "$n"; break; fi
      done ;;
  esac
done

if [ "$status_mode" = "1" ]; then
  if [ "$dead" -eq 0 ]; then echo "[$ts] All processes healthy."; exit 0; fi
  echo "[$ts] $dead process(es) DOWN (status mode — nothing restarted)."; exit 1
fi
if [ "$restarts" -eq 0 ]; then echo "[$ts] All processes healthy."; else echo "[$ts] Restarted $restarts process(es)."; fi
