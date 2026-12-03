#!/bin/bash
# components/doc-ingest/scripts/hooks.sh — lifecycle hooks (sourced by core/scripts/lib/launch.sh)
#
# Attaches by: starting the INGEST listener after the core (it dials the GW for .rag.search and
# every HDB for the post-write refresh). The HDB list comes from the topology: the core HDB,
# plus every query-scaling worker HDB when that component is attached, so a refresh reaches the
# vector writer and all readers without a ps-grep. One early extension (catalog-ext.q, every
# process) claims the content and vectors role tables for the INGEST writer role; no core
# process's behaviour changes.

DI_DIR="components/doc-ingest"

comp_doc_ingest_env() {
  # table ownership: INGEST (writer role ingest) owns the content and vectors role tables;
  # every process loads the claim so every writer agrees on the owner
  ra_add_ext ALL "$DI_DIR/src/catalog-ext.q"
  echo "  Doc ingest:       [INGEST on $INGEST_PORT, tokenize=$INGEST_TOKENIZE]"
}

# Every HDB the listener refreshes after a write: core HDB + worker HDBs (query-scaling)
comp_doc_ingest_i_hdb_ports() {
  local out="$HDB_PORT"
  case " $RA_COMPONENTS " in
    *" query-scaling "*) out="$out$(comp_query_scaling_i_hdb_ports)" ;;
  esac
  echo "$out"
}

comp_doc_ingest_start() {
  comp_doc_ingest_start_one INGEST
}

comp_doc_ingest_start_one() {
  case "$1" in
    INGEST)
      # shellcheck disable=SC2046
      launch_q INGEST "$RA_HOME/$DI_DIR/src/ingest.q" -p "$INGEST_PORT" -hdbDir "$HDB_DIR" -schemaDir "$SCHEMA_DIR" \
        -gwPort "$GW_PORT" -hdbPort $(comp_doc_ingest_i_hdb_ports)
      printf '  Started %-12s [%s] -> GW:%s HDB:%s\n' INGEST "$INGEST_PORT" "$GW_PORT" "$(comp_doc_ingest_i_hdb_ports | tr -s ' ' ',')" ;;
    *) return 1 ;;
  esac
}

comp_doc_ingest_processes() { echo "INGEST"; }

comp_doc_ingest_port() {
  case "$1" in INGEST) echo "$INGEST_PORT" ;; *) return 1 ;; esac
}

comp_doc_ingest_owns() {
  case "$1" in INGEST) return 0 ;; *) return 1 ;; esac
}

comp_doc_ingest_restart() {
  ra_kill "$1" || echo "  No running process found for $1"
  comp_doc_ingest_start_one "$1"
}

# Readiness: the listener answers .rag.ping (its tokenizer, when enabled, loads at startup)
comp_doc_ingest_verify() {
  local i=0
  printf '  Waiting for INGEST to answer .rag.ping... '
  while [ "$i" -lt 120 ]; do
    if q -q <<EOF 2>/dev/null | grep -q READY; then echo "ready."; return 0; fi
h:@[hopen;\`::$INGEST_PORT;0Ni]; r:\$[null h;0b;@[{x(\`.rag.ping;\`)};h;0b]]; -1 \$[\`pong~r;"READY";"NOT"]; exit 0
EOF
    sleep 1; i=$((i+1))
  done
  echo "NOT READY (check the INGEST log)." >&2
}
