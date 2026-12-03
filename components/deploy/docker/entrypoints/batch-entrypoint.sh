#!/usr/bin/env bash
# components/deploy/docker/entrypoints/batch-entrypoint.sh — container entrypoint (carried from the reference
# containerization/scripts; paths resolve under RA_HOME=/opt/ra, HDBs default to the core HDB port 5012).
#
# ENTRYPOINT invoked by the dual-mode `batch_load` compose service (and, from
# k8s, the batch-load Job). Baked as a script rather than left inline in
# compose's `command:` so `docker run dual-mode:dev components/deploy/docker/entrypoints/batch-entrypoint.sh`
# and a k8s Job drive the SAME tested path (containerization
# deployment configuration). Not set as the image's default ENTRYPOINT/CMD — the
# base image's CMD stays the HDB role used by every other service.
#
# Env vars:
#   BATCH_TABLE     — target table (e.g. trade, content)          [required]
#   BATCH_DATE      — partition date, e.g. 2026.04.17           [required]
#   BATCH_DELIMITER — CSV delimiter (default ,)
#   BATCH_MODE      — append (default) | overwrite
#   BATCH_COLMAP    — `csvCol:schemaCol,csvCol:schemaCol`
#   BATCH_SYM       — symbol to inject into the `sym` column
#   BATCH_REBUILD   — "1" forces a full index rebuild instead of incremental
#   RELOAD_PORTS    — HDB ports to reload after the load
#   RELOAD_WRITER_PORT, RELOAD_FORCE, RELOAD_CONCURRENCY, RELOAD_STAGGER_SECS
#                   — see reload-ports.sh (writer-first ordering, the
#                     writer-health gate, and rolling reader concurrency)
set -uo pipefail

if [ -z "${BASH_VERSION:-}" ]; then
  echo "ERROR: batch-entrypoint.sh requires bash, not sh" >&2
  exit 1
fi

: "${BATCH_TABLE:=}"
: "${BATCH_DATE:=}"
: "${BATCH_DELIMITER:=,}"
: "${BATCH_MODE:=append}"
: "${BATCH_COLMAP:=}"
: "${BATCH_SYM:=}"
: "${BATCH_REBUILD:=}"
: "${RELOAD_PORTS:=5012}"

# Sourced early (not just before use) so its RELOAD_WRITER_PORT/RELOAD_FORCE/
# RELOAD_CONCURRENCY/RELOAD_STAGGER_SECS default-assignments run before this
# script's `set -u` would otherwise reject referencing them unset.
# shellcheck source=./reload-ports.sh
source "$(dirname "${BASH_SOURCE[0]}")/reload-ports.sh"

[ -n "$BATCH_TABLE" ] || { echo "ERROR: set BATCH_TABLE env var (compose: TABLE=trade)" >&2; exit 1; }
[ -n "$BATCH_DATE" ]  || { echo "ERROR: set BATCH_DATE env var (compose: LOAD_DATE=2026.04.17)" >&2; exit 1; }
[ -s /opt/ra/input.csv ] || { echo "ERROR: set BATCH_FILE env var to a non-empty host CSV path" >&2; exit 1; }

# The HDB sym file must exist before the first .Q.en: this job can be a first writer of a fresh
# HDB alongside the stack's own writers (ensure-sym.sh: atomic, a no-op when sym is in place).
"$(dirname "${BASH_SOURCE[0]}")/ensure-sym.sh" /opt/ra/app/hdb || exit 1

echo "── batch.q: $BATCH_TABLE / $BATCH_DATE (mode=$BATCH_MODE) ──"
OPT_ARGS=()
[ -n "$BATCH_COLMAP" ] && OPT_ARGS+=(-colMap "$BATCH_COLMAP")
[ -n "$BATCH_SYM" ]    && OPT_ARGS+=(-sym "$BATCH_SYM")

q components/batch-ingest/src/batch.q \
  -file /opt/ra/input.csv \
  -table "$BATCH_TABLE" \
  -date "$BATCH_DATE" \
  -delimiter "$BATCH_DELIMITER" \
  -hdbDir /opt/ra/app/hdb \
  -schemaDir "${SCHEMA_DIR:-/opt/ra/samples/schemas:/opt/ra/components/dual-mode/schemas}" \
  -mode "$BATCH_MODE" \
  -procName BATCH "${OPT_ARGS[@]+"${OPT_ARGS[@]}"}" < /dev/null
batch_rc=$?
[ "$batch_rc" -eq 0 ] || { echo "ERROR: batch.q exited $batch_rc" >&2; exit "$batch_rc"; }

# Incremental refresh by default, matching enrich-entrypoint.sh and bare-metal
# batch-load.sh's own reload-hdb.sh call. BATCH_REBUILD=1 forces a full
# rebuild — batch.q was previously the one caller left on an unconditional
# .hdb.reload (containerization deployment configuration).
RELOAD_FN=refresh
[ "$BATCH_REBUILD" = "1" ] && RELOAD_FN=reload
echo "── Reloading HDBs ($RELOAD_FN: $RELOAD_PORTS, writer=$RELOAD_WRITER_PORT) ──"
reload_ports "$RELOAD_FN" "$RELOAD_PORTS"
