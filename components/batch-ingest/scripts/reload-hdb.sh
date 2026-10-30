#!/bin/bash
# Refresh every running HDB of this stack so data written outside the tickerplant path
# (batch loads, embedding loads, document ingest) becomes queryable without a restart.
#
# Usage: ./components/batch-ingest/scripts/reload-hdb.sh [-e envfile] [--rebuild] [--force]
#   default    .hdb.refresh[]  — remap partitions; index components append incrementally
#   --rebuild  .hdb.reload[]   — remap and let index components rebuild from scratch
#   --force    continue even if a writer HDB is missing or its refresh failed
#
# Writer-first sequencing: an HDB that advertises the `vectorWriter capability (a component that
# persists a shared index) is refreshed first and waited on, so readers never load a half-written
# copy; the rest follow with at most RELOAD_CONCURRENCY in flight and RELOAD_STAGGER_SECS between
# launches. Each refresh disarms the HDB's per-query timeout for its duration (the HDB restores it
# itself if this process dies).
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../core/scripts/lib/launch.sh"
ra_init

ENV_FILE=""; fn=refresh; force=0
while [ $# -gt 0 ]; do
  case "$1" in
    -e) ENV_FILE="$2"; shift 2 ;;
    --rebuild) fn=reload; shift ;;
    --force) force=1; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done
ra_env_compose "$ENV_FILE"
ra_read_topology || true
ra_env_compose "$ENV_FILE"
ra_source_hooks
for c in $RA_COMPONENTS; do ra_call "$c" env >/dev/null 2>&1; done

HELPER="$RA_HOME/components/batch-ingest/utils/reload-hdb-helper.q"
conc=${RELOAD_CONCURRENCY:-2}; [ "$conc" -lt 1 ] 2>/dev/null && conc=1
stagger=${RELOAD_STAGGER_SECS:-0}

# "name port" for every HDB-like process of this stack
hdbs=""
while read -r pid name; do
  case "$name" in HDB|HDB_*) port=$(ra_port_of "$name" 2>/dev/null) || continue; hdbs="$hdbs $name:$port" ;; esac
done < <(ra_all_stack_pids)
[ -n "$hdbs" ] || { echo "No running HDB processes found."; exit 0; }

is_writer() { [ "$(q "$HELPER" -port "$1" -fn probeWriter </dev/null 2>/dev/null | tail -1)" = "WRITER" ]; }
reload_one() {   # name port
  local out; out=$(q "$HELPER" -port "$2" -fn "$fn" </dev/null 2>&1 | tail -1)
  if [ "$out" = "OK" ]; then echo "  [OK]   $1 [$2]"; else echo "  [FAIL] $1 [$2] — $out"; return 1; fi
}

echo "Refreshing HDBs (fn=$fn, concurrency=$conc, stagger=${stagger}s)..."
writers=""; readers=""
for e in $hdbs; do
  if is_writer "${e#*:}"; then writers="$writers $e"; else readers="$readers $e"; fi
done

fails=0
if [ -n "$writers" ]; then
  echo "Writer(s) first:"
  for e in $writers; do
    if ! reload_one "${e%%:*}" "${e#*:}"; then
      fails=$((fails+1))
      if [ "$force" != 1 ]; then
        echo "Writer refresh FAILED — not touching the readers (they would load a stale or half-written index). Fix the writer or re-run with --force." >&2
        exit 1
      fi
    fi
  done
fi

# Readers in waves of $conc (bash 3.2 has no `wait -n`, so wait on each pid of the wave)
pids=()
for e in $readers; do
  reload_one "${e%%:*}" "${e#*:}" &
  pids+=($!)
  if [ "${#pids[@]}" -ge "$conc" ]; then
    for pid in "${pids[@]}"; do wait "$pid" || fails=$((fails+1)); done
    pids=()
  fi
  [ "$stagger" != 0 ] && sleep "$stagger"
done
for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || fails=$((fails+1)); done
if [ "$fails" -gt 0 ]; then echo "Done — $fails HDB(s) failed to refresh." >&2; exit 1; fi
echo "Done."
