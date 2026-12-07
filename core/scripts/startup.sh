#!/bin/bash
# Start the core tick architecture, plus any attached components.
#
# Usage: ./core/scripts/startup.sh [-e envfile] [-s secondaries] [-c components] [-m scale] [-n]
#   -e  Your configuration file (plain `export X=value` lines); samples/env/core.env fills the gaps.
#       A relative path is relative to your current directory.
#   -s  Secondary threads per process (default: 0)
#   -c  Comma-separated components to attach, in any order (dependencies are added); "all" may
#       stand alone or appear in the list. Templates (_*) and deploy are not attachable.
#   -m  Scale factor handed to components that scale (query-scaling: worker triplets); a positive
#       integer. An explicit -m always wins; without it a fresh start uses 1 (or RA_SCALE from the
#       environment), never the previous run's topology record. Warned about when nothing attached scales.
#   -n  Dry run: resolve, compose and validate everything, print the header, start nothing (exit 0)
#
# Examples:
#   ./core/scripts/startup.sh                                  # core only, shipped defaults
#   ./core/scripts/startup.sh -e .env -c intraday-writedown    # core plus the intraday tier
#   ./core/scripts/startup.sh -e .env -c query-scaling -m 2
#
# The attached set is recorded in $PROCESS_LOG_DIR/.topology so shutdown.sh, restart.sh and
# monitor.sh know the topology without being told again.
#
# Refuses (exit 1, nothing started) when a process of this stack — same checkout, same configured
# port — is already running: use monitor.sh to relaunch dead members, restart.sh for one process,
# or shutdown.sh first. Also refuses when a stack port is held by a foreign process. If a process
# dies during initialisation the others are left running (their logs are the evidence); the exact
# list and the shutdown command are printed, and the exit status is 1.
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/launch.sh"
ra_init

ENV_FILE=""
COMPONENTS=""
DRY_RUN=0
print_usage() {
  printf "Usage: ./core/scripts/startup.sh [-e envfile] [-s secondaries] [-c components] [-m scale] [-n]\n"
}
while getopts 's:e:c:m:nh' flag; do
  case "${flag}" in
    s) S_FLAG="${OPTARG}" ;;
    e) ENV_FILE="${OPTARG}" ;;
    c) COMPONENTS="${OPTARG}" ;;
    m) ra_validate_scale "${OPTARG}"; RA_SCALE="${OPTARG}"; RA_SCALE_EXPLICIT=1 ;;
    n) DRY_RUN=1 ;;
    *) print_usage; exit 1 ;;
  esac
done
shift $((OPTIND-1))
[ $# -eq 0 ] || { echo "Unexpected argument(s): $*" >&2; print_usage; exit 1; }

ra_resolve_components "$COMPONENTS"
ra_env_compose "$ENV_FILE"
ra_source_hooks

echo "Starting Tick Reference Architecture (core${RA_COMPONENTS:+ + $RA_COMPONENTS})..."
echo "  Config:           [${RA_ENV_FILE:-defaults}]"
echo "  Secondaries:      [$S_FLAG]"
if [ -n "$RA_COMPONENTS" ]; then
  if [ "$RA_SCALE_EXPLICIT" = 1 ]; then echo "  Scale (-m):       [$RA_SCALE]"; else echo "  Scale (-m):       [$RA_SCALE] (default; pass -m to change)"; fi
fi
# Component env hooks: adjust launch variables (SCHEMA_DIR, GW_RDB_PORT, RA_EXT_*) and print
# one summary line each, so they run after the header and before the settings they change.
for c in $RA_COMPONENTS; do ra_call "$c" env; done
if [ "$RA_SCALE_EXPLICIT" = 1 ] && [ -z "$(ra_scaling_components)" ]; then
  echo "  WARN: -m $RA_SCALE has no effect: none of the attached components scales (query-scaling does)" >&2
fi
echo "  Schema dir:       [$SCHEMA_DIR]"
echo "  Catalog:          [$CATALOG_FILE]"
[ "${REALTIME_PERSIST:-1}" = "0" ] && echo "  Persistence:      [EPHEMERAL — no tplog, no EOD writedown]"

# Already running? Only processes of THIS stack count: same user, same checkout, the port this
# configuration gives them. Another stack of the checkout on other ports is not in the way.
expected=$(ra_expected_processes | tr '\n' ' ')
# shellcheck disable=SC2086
alive=$(ra_alive_processes $expected)
if [ -n "$alive" ]; then
  echo "" >&2
  echo "ERROR: this stack is already running (config [${RA_ENV_FILE:-defaults}]). Up now:" >&2
  echo "$alive" | while read -r n p; do printf '  [UP]   %-12s port %s\n' "$n" "$p" >&2; done
  echo "Nothing was started. To relaunch dead members: ./core/scripts/monitor.sh${ENV_FILE:+ -e $ENV_FILE}" >&2
  echo "To restart one process: ./core/scripts/restart.sh <NAME>${ENV_FILE:+ -e $ENV_FILE}" >&2
  echo "To start over:          ./core/scripts/shutdown.sh${ENV_FILE:+ -e $ENV_FILE} && $0${ENV_FILE:+ -e $ENV_FILE}${COMPONENTS:+ -c $COMPONENTS}$([ "$RA_SCALE_EXPLICIT" = 1 ] && echo " -m $RA_SCALE")" >&2
  exit 1
fi
# A stack port held by something else (another stack, a stray q, an unrelated service) would make
# that process die with "Address already in use" after the fork: refuse before starting anything.
held=""
for n in $expected; do
  p=$(ra_port_of "$n" 2>/dev/null) || continue
  case " $held " in *" $p "*) continue ;; esac
  ra_port_in_use "$p" && { held="$held $p"; printf '  [BUSY] %-12s port %s is already in use by another process\n' "$n" "$p" >&2; }
done
if [ -n "$held" ]; then
  echo "ERROR: port(s)$held already in use; nothing was started. Free them (lsof -nP -i :PORT) or change the ports in the env file." >&2
  exit 1
fi

if [ "$DRY_RUN" = 1 ]; then
  echo "  Would start:      [$(echo $expected)]"
  echo "Dry run (-n): nothing started."
  exit 0
fi
ra_ensure_dirs

# Re-arm the watchdog: shutdown.sh leaves a pause flag so a cron'd monitor.sh does not
# resurrect a deliberately stopped stack.
pause=$(ra_pause_file)
if [ -f "$pause" ]; then rm -f "$pause" && echo "  Cleared watchdog pause flag: $pause"; fi

ra_record_topology
echo ""

for c in $RA_COMPONENTS; do ra_call "$c" pre_core; done

core_launch TP
# Components that must be subscribed before any publisher starts (intraday-writedown under
# REALTIME_PERSIST=0: with no TP log, what is published before the WDB registers is never saved)
for c in $RA_COMPONENTS; do ra_call "$c" post_tp; done
core_launch RDB
rdb_pid=$RA_LAUNCHED_PID
core_launch HDB
# No TP log (REALTIME_PERSIST=0): nothing replays what a subscriber missed, so the publishers (FH,
# RTE) start only once the RDB is subscribed. Otherwise the feed's first messages reach the TP
# before the RDB does and are never on the rdb tier (with intraday-writedown they then appear on
# the idb at the first flush: the gateway's rdb+idb count grows across a flush that should only
# move rows). With a log the RDB replays the gap, so the order and the timing are unchanged.
if [ "${REALTIME_PERSIST:-1}" = "0" ]; then ra_wait_subscribed RDB "${RDB_START_WAIT_S:-30}" "$rdb_pid"; fi
core_launch FH
core_launch RTE
core_launch GW

for c in $RA_COMPONENTS; do ra_call "$c" start; done

echo ""
echo "Verifying processes..."
# shellcheck disable=SC2086
if ! ra_verify_processes $expected; then
  echo "" >&2
  echo "Some processes failed to start. See $PROCESS_LOG_DIR/startup.log and the dead process's <NAME>_<timestamp>.log" >&2
  # shellcheck disable=SC2086
  alive=$(ra_alive_processes $expected)
  if [ -n "$alive" ]; then
    echo "Left running (not rolled back, so their logs and state can be inspected):" >&2
    echo "$alive" | while read -r n p; do printf '  [UP]   %-12s port %s\n' "$n" "$p" >&2; done
    echo "Relaunch the dead ones: ./core/scripts/monitor.sh${ENV_FILE:+ -e $ENV_FILE}" >&2
    echo "Or stop everything:     ./core/scripts/shutdown.sh${ENV_FILE:+ -e $ENV_FILE}" >&2
  fi
  exit 1
fi

for c in $RA_COMPONENTS; do ra_call "$c" verify; done

echo ""
echo "Stack started. Logs: $PROCESS_LOG_DIR/startup.log"
