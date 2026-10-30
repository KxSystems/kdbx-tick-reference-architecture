#!/usr/bin/env bash
# components/deploy/docker/entrypoints/reload-ports.sh — container entrypoint (carried from the reference
# containerization/scripts; paths resolve under RA_HOME=/opt/ra, HDBs default to the core HDB port 5012).
#
# Shared reload logic for the batch/enrich entrypoints (and, from k8s, the
# batch-load/enrich Jobs — containerization deployment configurationP4). Sourced,
# not executed: defines reload_ports() and expects the caller to have bash's
# array/`wait -n` support already (both entrypoints already require bash).
#
# Ports bare-metal components/batch-ingest/scripts/reload-hdb.sh's writer-first sequencing, writer-
# health gate, and rolling concurrency into the container path, which was
# previously a flat sequential walk of $RELOAD_PORTS with none of the three:
#
#   - WRITER FIRST. The vector writer is the core HDB (port 5012) without
#     query-scaling and worker HDB_0 (5041 = PARALLEL_PORT_RANGE_START + 1) with
#     it — ps-based discovery (reload-hdb.sh's `ps aux`) cannot see across
#     container/pod namespaces, so the writer port is config, not discovered:
#     RELOAD_WRITER_PORT (default 5012; set 5041 with the `query` profile).
#     Refreshed synchronously before anything else.
#   - WRITER-HEALTH GATE. If the writer refresh fails, ABORT before the
#     reader pass — readers would otherwise load a stale or half-written
#     shared index. RELOAD_FORCE=1 overrides, matching reload-hdb.sh --force.
#   - ROLLING CONCURRENCY. RELOAD_CONCURRENCY (default 2) / RELOAD_STAGGER_SECS
#     (default 0) bound the peak cold-scan fan-out against the reader wave.
#     Keep RELOAD_CONCURRENCY below VECTOR_HDB_COUNT so a capable HDB stays
#     free to serve search during the reload.
#
# Env vars:
#   RELOAD_PORTS          — space-separated HDB ports (includes the writer) —
#                           compose/bare-metal shape, one process per port on
#                           localhost. Consumed via reload_ports() below.
#   RELOAD_WRITER_PORT    — the writer's port/target (default 5012); "" to
#                           skip writer-first ordering entirely (all targets
#                           treated as an unordered reader wave — matches the
#                           OLD flat-loop behaviour, only for callers that
#                           don't know their writer, e.g. a data-only
#                           deployment)
#   RELOAD_FORCE          — "1" to refresh readers even if the writer failed
#   RELOAD_CONCURRENCY    — max concurrent reader refreshes (default 2)
#   RELOAD_STAGGER_SECS   — optional pause between launching readers (default 0)
#
# reload_targets() is the k8s shape: each target is "host:port" (pod DNS, same
# port every replica listens on inside its own pod network namespace — port
# alone can't address a specific pod, unlike compose's fixed-port convention).
# reload_ports() is a thin wrapper over it for the "bare port, localhost"
# compose/bare-metal case, so existing callers are unaffected.

# `:-` not `:=` for RELOAD_WRITER_PORT: an explicitly empty value means "skip
# writer-first ordering" (see the header), which `:=`'s "unset OR null" rule
# would silently overwrite with the default — indistinguishable from having
# never set it.
RELOAD_WRITER_PORT="${RELOAD_WRITER_PORT-5012}"
: "${RELOAD_FORCE:=}"
: "${RELOAD_CONCURRENCY:=2}"
: "${RELOAD_STAGGER_SECS:=0}"

# target is either "port" (compose/bare-metal — dials localhost) or
# "host:port" (k8s — dials the given pod DNS name).
_reload_one() {
  local target=$1 fn=$2 host="" port="$1" result
  case "$target" in
    *:*) host="${target%:*}"; port="${target##*:}" ;;
  esac
  if [ -n "$host" ]; then
    result=$(q components/batch-ingest/utils/reload-hdb-helper.q -host "$host" -port "$port" -fn "$fn" < /dev/null 2>&1 | tail -1)
  else
    result=$(q components/batch-ingest/utils/reload-hdb-helper.q -port "$port" -fn "$fn" < /dev/null 2>&1 | tail -1)
  fi
  if [ "$result" = "OK" ]; then
    echo "  [OK]   [$target]"
  else
    echo "  [FAIL] [$target] — $result"
    return 1
  fi
}

# reload_targets <fn> <targets...>
#   fn      — "refresh" (incremental) or "reload" (full rebuild)
#   targets — space-separated "port" or "host:port" entries (includes the
#             writer); RELOAD_WRITER_PORT must match one of them verbatim
reload_targets() {
  local fn="$1" targets="$2"
  local -a all_targets=($targets)
  local -a reader_targets=()
  local fails=0 running=0

  if [ "$RELOAD_CONCURRENCY" -lt 1 ] 2>/dev/null; then RELOAD_CONCURRENCY=1; fi

  if [ -z "$RELOAD_WRITER_PORT" ]; then
    echo "WARNING: RELOAD_WRITER_PORT is empty/unset — refreshing all targets with"
    echo "         NO writer-first ordering. If they share an index, a reader may"
    echo "         load a half-written copy."
    reader_targets=("${all_targets[@]}")
  else
    echo "Writer first ($RELOAD_WRITER_PORT):"
    if ! _reload_one "$RELOAD_WRITER_PORT" "$fn"; then
      fails=$((fails + 1))
      if [ "$RELOAD_FORCE" != "1" ]; then
        echo "Writer refresh FAILED — leaving the readers alone: loading now would pull a"
        echo "stale or half-written shared index. Fix the writer and re-run (RELOAD_FORCE=1 overrides)."
        return 1
      fi
      echo "  (RELOAD_FORCE=1 given — refreshing readers despite the writer failure.)"
    fi
    for t in "${all_targets[@]}"; do
      [ "$t" = "$RELOAD_WRITER_PORT" ] && continue
      reader_targets+=("$t")
    done
  fi

  # Track PIDs explicitly rather than relying on `wait -n` picking the "next"
  # finished job: if a background job finishes (and bash's job table reaps it)
  # before we get to it — e.g. during a RELOAD_STAGGER_SECS sleep in this
  # process — a bare `wait -n` can return 127 ("no such job") instead of that
  # job's real exit status, silently reporting a false failure.
  local -a pids=()
  _drain_one() {
    local pid=${pids[0]}
    pids=("${pids[@]:1}")
    wait "$pid"
    local st=$?
    running=$((running - 1))
    [ "$st" -ne 0 ] && fails=$((fails + 1))
  }

  for t in "${reader_targets[@]+"${reader_targets[@]}"}"; do
    _reload_one "$t" "$fn" &
    pids+=("$!")
    running=$((running + 1))
    if (( running >= RELOAD_CONCURRENCY )); then
      _drain_one
    fi
    if [ "$RELOAD_STAGGER_SECS" != "0" ]; then sleep "$RELOAD_STAGGER_SECS"; fi
  done
  while (( running > 0 )); do _drain_one; done

  if (( fails > 0 )); then
    echo "Done — $fails HDB(s) failed to refresh."
    return 1
  fi
  echo "Done."
}

# reload_ports <fn> <ports...> — compose/bare-metal wrapper: bare ports,
# always dialed on localhost. Existing callers (enrich/batch-entrypoint.sh)
# are unaffected by the reload_targets() generalisation above.
reload_ports() {
  reload_targets "$1" "$2"
}
