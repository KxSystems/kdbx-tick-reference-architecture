#!/bin/bash
# Stop only this level's processes on the ports configured by -e.
ENV_FILE="samples/sample_env"
while getopts 'e:' flag; do
  case "$flag" in e) ENV_FILE=$OPTARG ;; *) exit 1 ;; esac
done
[ -f "$ENV_FILE" ] || { echo "Config file not found: $ENV_FILE" >&2; exit 1; }
. "$ENV_FILE"
. "tick-x/scripts/processes.sh"
echo "Killing processes:"
for role in TP RDB CHAINED_RDB IDB HDB FH RTE GW; do
  for pid in $(stack_pids "$role"); do
    kill -9 "$pid" 2>/dev/null
    printf '  %s [%s]\n' "$role" "$pid"
  done
done
