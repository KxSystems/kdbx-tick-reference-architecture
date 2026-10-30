#!/bin/bash
# Start the core tick architecture, plus any attached components.
#
# Usage: ./core/scripts/startup.sh [-e envfile] [-s secondaries] [-c components] [-m scale]
#   -e  Your configuration file (plain `export X=value` lines); samples/env/core.env fills the gaps
#   -s  Secondary threads per process (default: 0)
#   -c  Comma-separated components to attach, in any order (dependencies are added), or "all"
#   -m  Scale factor handed to components that scale (e.g. query-worker count); default 1
#
# Examples:
#   ./core/scripts/startup.sh                                  # core only, shipped defaults
#   ./core/scripts/startup.sh -e .env -c intraday-writedown    # tick-x equivalent
#   ./core/scripts/startup.sh -e .env -c query-scaling -m 2
#
# The attached set is recorded in $PROCESS_LOG_DIR/.topology so shutdown.sh, restart.sh and
# monitor.sh know the topology without being told again.
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/launch.sh"
ra_init

ENV_FILE=""
COMPONENTS=""
print_usage() {
  printf "Usage: ./core/scripts/startup.sh [-e envfile] [-s secondaries] [-c components] [-m scale]\n"
}
while getopts 's:e:c:m:h' flag; do
  case "${flag}" in
    s) S_FLAG="${OPTARG}" ;;
    e) ENV_FILE="${OPTARG}" ;;
    c) COMPONENTS="${OPTARG}" ;;
    m) RA_SCALE="${OPTARG}" ;;
    *) print_usage; exit 1 ;;
  esac
done

ra_resolve_components "$COMPONENTS"
ra_env_compose "$ENV_FILE"
ra_source_hooks

echo "Starting Tick Reference Architecture (core${RA_COMPONENTS:+ + $RA_COMPONENTS})..."
echo "  Config:           [${ENV_FILE:-defaults}]"
echo "  Secondaries:      [$S_FLAG]"
[ -n "$RA_COMPONENTS" ] && echo "  Scale (-m):       [$RA_SCALE]"
# Component env hooks: adjust launch variables (SCHEMA_DIR, GW_RDB_PORT, RA_EXT_*) and print
# one summary line each, so they run after the header and before the settings they change.
for c in $RA_COMPONENTS; do ra_call "$c" env; done
echo "  Schema dir:       [$SCHEMA_DIR]"
echo "  Catalog:          [$CATALOG_FILE]"
[ "${REALTIME_PERSIST:-1}" = "0" ] && echo "  Persistence:      [EPHEMERAL — no tplog, no EOD writedown]"
ra_ensure_dirs

# Re-arm the watchdog: shutdown.sh leaves a pause flag so a cron'd monitor.sh does not
# resurrect a deliberately stopped stack.
pause=$(ra_pause_file)
if [ -f "$pause" ]; then rm -f "$pause" && echo "  Cleared watchdog pause flag: $pause"; fi

ra_record_topology
echo ""

for c in $RA_COMPONENTS; do ra_call "$c" pre_core; done

core_launch TP
core_launch RDB
core_launch HDB
core_launch FH
core_launch RTE
core_launch GW

for c in $RA_COMPONENTS; do ra_call "$c" start; done

echo ""
echo "Verifying processes..."
# shellcheck disable=SC2046
if ! ra_verify_processes $(ra_expected_processes); then
  echo "" >&2
  echo "Some processes failed to start. See $PROCESS_LOG_DIR/startup.log" >&2
  exit 1
fi

for c in $RA_COMPONENTS; do ra_call "$c" verify; done

echo ""
echo "Stack started. Logs: $PROCESS_LOG_DIR/startup.log"
