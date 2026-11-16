#!/bin/bash
# Restart one process without taking down the stack.
#
# Usage: ./core/scripts/restart.sh <procName> [-e envfile] [-s secondaries]   (options in any order)
#   procName: TP | RDB | HDB | FH | RTE | GW, or a process of an attached component
#
# The attached component set, the scale and the secondaries used at startup are read from
# $PROCESS_LOG_DIR/.topology; -s overrides. Pass the same -e file used at startup.
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/launch.sh"
ra_init

usage() { printf "Usage: ./core/scripts/restart.sh <procName> [-e envfile] [-s secondaries]\n" >&2; exit 1; }

# The process name may come before or after the options
proc_name=""
ENV_FILE=""
S_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    -e) [ $# -ge 2 ] || usage; ENV_FILE=$2; shift 2 ;;
    -s) [ $# -ge 2 ] || usage; S_OVERRIDE=$2; shift 2 ;;
    -e*) ENV_FILE=${1#-e}; shift ;;
    -s*) S_OVERRIDE=${1#-s}; shift ;;
    -*) echo "Unknown option: $1" >&2; usage ;;
    *) [ -z "$proc_name" ] || { echo "Only one process name is accepted (got $proc_name and $1)" >&2; usage; }; proc_name=$1; shift ;;
  esac
done
[ -n "$proc_name" ] || usage

ra_env_compose "$ENV_FILE"
ra_read_topology || true
[ -n "$S_OVERRIDE" ] && S_FLAG=$S_OVERRIDE
ra_env_compose "$ENV_FILE"
ra_source_hooks
for c in $RA_COMPONENTS; do ra_call "$c" env >/dev/null; done   # launch variables only; the summary lines belong to startup.sh

echo "Restarting [$proc_name]..."
case " $CORE_PROCESSES " in
  *" $proc_name "*)
    ra_kill "$proc_name" || echo "  No running process found for $proc_name"
    core_launch "$proc_name"
    ;;
  *)
    owner=""
    for c in $RA_COMPONENTS; do
      if ra_call "$c" owns "$proc_name" 2>/dev/null; then owner=$c; break; fi
    done
    if [ -z "$owner" ]; then
      echo "Unknown procName: $proc_name" >&2
      echo "Valid: $(ra_expected_processes | tr '\n' ' ')" >&2
      exit 1
    fi
    ra_call "$owner" restart "$proc_name"
    ;;
esac
echo "Done."
