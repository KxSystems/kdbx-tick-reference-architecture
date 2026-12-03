#!/bin/bash
# components/deploy/docker/entrypoints/run-proc.sh — run ONE process of the stack in the foreground.
#
# Usage (container CMD):  run-proc.sh <PROC>      PROC = TP RDB HDB FH RTE GW, or a component's
#                                                  process (QR, RDB_0, HDB_0, QP_0, REST_GW_0,
#                                                  IDB, WDB, INGEST)
# Env: RA_STACK   comma list of attached components (same meaning as startup.sh -c); every
#                 container of one stack must carry the same value, because a component changes
#                 the core processes' arguments (RDB role, GW tiers, HDB index flags, -ext lists)
#      RA_SCALE   worker count for query-scaling (default 1)
#      plus the stack's ports and directories (samples/env/core.env defaults; host networking)
#
# Reuses the lifecycle library and the components' hooks.sh exactly as startup.sh does, so a
# container process gets byte-identical arguments to its bare-metal twin: `launch_q` is
# redefined to exec in the foreground (logs to stdout: LOG_FILE=0 LOG_STDOUT=1 in the image)
# instead of backgrounding into startup.log.
# -e is deliberate for the setup phase, so note the one trap it sets: ra_call returns 1 when a
# component simply does not define a hook, and a plain assignment takes its command
# substitution's exit status — so every optional hook call below carries `|| true`.
set -euo pipefail
PROC="${1:?process name}"
export RA_HOME="${RA_HOME:-/opt/ra}"
# shellcheck disable=SC1091
. "$RA_HOME/core/scripts/lib/launch.sh"
ra_init
ra_resolve_components "${RA_STACK:-}"
ra_env_compose "${RA_ENV_FILE:-}"
ra_source_hooks
for c in $RA_COMPONENTS; do ra_call "$c" env >/dev/null || true; done
# Also creates <HDB_DIR>/sym (ra_ensure_sym: temp file + hard link), so every container of the
# stack may be the first to reach a fresh HDB volume and no two writers race to create it.
ra_ensure_dirs
export RA_TOPOLOGY_FILE="${RA_TOPOLOGY_FILE:-/tmp/.topology}"
ra_record_topology

# Foreground launcher with the same argument assembly as core/scripts/lib/launch.sh
launch_q() {
  local name=$1; shift
  local c extra="" penv=""
  for c in $RA_COMPONENTS; do
    extra="$extra $(ra_call "$c" core_args "$name" 2>/dev/null || true)"
    penv="$penv $(ra_call "$c" core_env "$name" 2>/dev/null || true)"
  done
  echo "run-proc: $name <- env [$penv] q $* -s $S_FLAG $TLS_FLAG $extra -procName $name"
  # shellcheck disable=SC2086
  exec env $penv q "$@" -s "$S_FLAG" $TLS_FLAG $extra -procName "$name" < /dev/null
}

case " $CORE_PROCESSES " in
  *" $PROC "*)
    args=$(core_args "$PROC") || { echo "run-proc: unknown core process $PROC" >&2; exit 1; }
    # shellcheck disable=SC2086
    launch_q "$PROC" $args ;;
  *)
    for c in $RA_COMPONENTS; do
      if ra_call "$c" owns "$PROC" 2>/dev/null; then
        # start_one calls the redefined launch_q, which execs; reaching the next line means it did not
        ra_call "$c" start_one "$PROC" || { echo "run-proc: component $c has no start_one for $PROC" >&2; exit 1; }
        exit 1
      fi
    done
    echo "run-proc: no attached component owns process $PROC (RA_STACK=${RA_STACK:-})" >&2
    exit 1 ;;
esac
