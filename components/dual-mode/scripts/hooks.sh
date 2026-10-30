#!/bin/bash
# components/dual-mode/scripts/hooks.sh — lifecycle hooks (sourced by core/scripts/lib/launch.sh)
#
# Attaches by: appending the text-contract schemas to SCHEMA_DIR; registering the content and
# vectors roles in the catalog (catalog-ext.q, early, every process); extending the HDBs with
# the index build/load/search code (hdb-ext.q) and flagging which of them hold indexes; adding
# the search API to the GW (gw-ext.q, after query-api's); registering loader cell parsers
# (batch-ext.q); and, when query-scaling is attached, the worker executors (qp-ext.q) and
# router capability rules (qr-ext.q) plus a readiness wait for a vector-capable worker.

DM_DIR="components/dual-mode"
DM_SCALED=""

comp_dual_mode_env() {
  export SCHEMA_DIR="$SCHEMA_DIR:$RA_HOME/$DM_DIR/schemas"
  ra_add_ext ALL   "$DM_DIR/src/catalog-ext.q"
  ra_add_ext GW    "$DM_DIR/src/gw-ext.q"
  ra_add_ext BATCH "$DM_DIR/src/batch-ext.q"
  ra_add_ext HDB   "$DM_DIR/src/hdb-ext.q"
  case " $RA_COMPONENTS " in
    *" query-scaling "*)
      DM_SCALED=1
      local i n; n=$(comp_query_scaling_i_workers)
      ra_add_ext QR "$DM_DIR/src/qr-ext.q"
      for ((i=0; i<n; i++)); do
        ra_add_ext "HDB_$i" "$DM_DIR/src/hdb-ext.q"
        ra_add_ext "QP_$i"  "$DM_DIR/src/qp-ext.q"
      done
      comp_dual_mode_i_reader_links "$n" ;;
  esac
  echo "  Dual mode:        [model $EMBED_MODEL, $EMBED_DIMS dims, metric $EMBED_METRIC]"
}

# Is worker HDB i a vector HDB (holds the indexes) under VECTOR_HDB_COUNT?
comp_dual_mode_i_is_vector() { [ -z "${VECTOR_HDB_COUNT:-}" ] || [ "$1" -lt "$VECTOR_HDB_COUNT" ]; }

# Readers share the writer's persisted index: AIUROOT is <parent of HDB_DIR>/aiu/<procName>, and
# a reader's default/ is a symlink to HDB_0's. Created before any HDB starts.
comp_dual_mode_i_reader_links() {
  local n=$1 i base; base="$(dirname "${HDB_DIR%/}")/aiu"
  for ((i=1; i<n; i++)); do
    comp_dual_mode_i_is_vector "$i" || continue
    if [ "${INDEX_PER_HDB:-0}" = 1 ]; then
      [ -L "$base/HDB_$i/default" ] && rm -f "$base/HDB_$i/default"
    else
      mkdir -p "$base/HDB_$i"
      rm -rf "$base/HDB_$i/default"
      ln -sfn ../HDB_0/default "$base/HDB_$i/default"
    fi
  done
}

comp_dual_mode_core_args() {
  local i
  case "$1" in
    HDB) [ -z "$DM_SCALED" ] && echo "-buildIndex 1 -vectorWriter 1" ;;
    HDB_[0-9]*)
      i=${1##*_}
      if comp_dual_mode_i_is_vector "$i"; then
        if [ "${INDEX_PER_HDB:-0}" = 1 ] || [ "$i" -eq 0 ]; then echo "-buildIndex 1 -vectorWriter 1"; else echo "-buildIndex 1"; fi
      fi ;;
    *) ;;
  esac
}

comp_dual_mode_verify() {
  printf '  Waiting for a vector-capable HDB... '
  if [ -n "$DM_SCALED" ]; then
    if q "$RA_HOME/components/query-scaling/utils/wait-ready.q" -port "$QR_PORT" -timeout 120 \
         -pred '0<count select from WORKERS where alive, {`vectorCapable in x} each caps' </dev/null 2>/dev/null | grep -q READY; then
      echo "ready."; else echo "NOT READY (check the vector HDB logs)." >&2; fi
  else
    local i=0
    while [ "$i" -lt 120 ]; do
      if q -q <<EOF 2>/dev/null | grep -q READY; then echo "ready."; return 0; fi
h:@[hopen;\`::$HDB_PORT;0Ni]; r:\$[null h;0b;@[h;".hdb.capability[\`vectorCapable]";0b]]; -1 \$[1b~r;"READY";"NOT"]; exit 0
EOF
      sleep 1; i=$((i+1))
    done
    echo "NOT READY (check the HDB log)." >&2
  fi
}
