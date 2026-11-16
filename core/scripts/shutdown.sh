#!/bin/bash
# Stop this stack: every q process launched from this checkout by this user whose -procName and
# configured port match, plus anything the attached components run outside q (comp_<n>_stop).
#
# Usage: ./core/scripts/shutdown.sh [-e envfile]
#
# Pass the same -e file used at startup so the ports match. The attached component set is read
# from $PROCESS_LOG_DIR/.topology. A watchdog pause flag is left behind so a cron'd monitor.sh
# does not resurrect the stack; startup.sh clears it.
#
# Scope: only a process whose -procName this topology can resolve to a port, AND whose -p
# matches that port, is killed. A name this topology does not know (another stack's QR, RDB_i,
# IDB, INGEST... in the same checkout) is listed and skipped, never killed: several stacks of
# one checkout may run side by side (the test harnesses do), and the topology record is what
# tells them apart. If the record is missing, pass the -e file that was used at startup.
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/launch.sh"
ra_init

ENV_FILE=""
while getopts 'e:' flag; do
  case "$flag" in e) ENV_FILE=$OPTARG ;; *) printf "Usage: ./core/scripts/shutdown.sh [-e envfile]\n" >&2; exit 1 ;; esac
done
shift $((OPTIND-1))
[ $# -eq 0 ] || { echo "Unexpected argument(s): $*" >&2; printf "Usage: ./core/scripts/shutdown.sh [-e envfile]\n" >&2; exit 1; }

ra_env_compose "$ENV_FILE"
ra_read_topology || true
ra_env_compose "$ENV_FILE"      # re-source so component envs are included
ra_source_hooks
for c in $RA_COMPONENTS; do ra_call "$c" env >/dev/null; done   # launch variables only; the summary lines belong to startup.sh

for c in $RA_COMPONENTS; do ra_call "$c" stop; done

# The pause flag lives next to the topology record. Shutdown never creates directories: if the
# log directory does not exist, nothing was ever started there and there is no watchdog to pause.
if [ -d "$(dirname "$(ra_pause_file)")" ] && touch "$(ra_pause_file)" 2>/dev/null; then
  echo "Watchdog paused (created $(ra_pause_file)) — startup.sh will clear it."
fi

echo "Killing processes:"
killed=0
skipped=0
while read -r pid name; do
  [ -z "$pid" ] && continue
  port=$(ra_port_of "$name" 2>/dev/null) || port=""
  if [ -z "$port" ]; then
    # Not a name of this topology: another stack of this checkout (or a component that is not
    # attached here). Leave it alone.
    printf '  %-12s [%s] skipped: not in this topology (components: %s)\n' "$name" "$pid" "${RA_COMPONENTS:-none}"
    skipped=$((skipped+1))
    continue
  fi
  cmd=$(ps -o args= -p "$pid" 2>/dev/null) || continue
  case " $cmd " in *" -p $port "*|*" -p rp,$port "*) ;; *) continue ;; esac
  if kill -9 "$pid" 2>/dev/null; then
    printf '  %-12s [%s]\n' "$name" "$pid"
    killed=$((killed+1))
  fi
done < <(ra_all_stack_pids)
[ "$killed" -eq 0 ] && echo "  (none running)"
[ "$skipped" -gt 0 ] && echo "  ($skipped process(es) of other stacks in this checkout left running)"
exit 0
