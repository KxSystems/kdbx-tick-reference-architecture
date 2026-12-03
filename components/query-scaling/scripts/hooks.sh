#!/bin/bash
# components/query-scaling/scripts/hooks.sh — lifecycle hooks (sourced by core/scripts/lib/launch.sh)
#
# Attaches by: starting the QR before the core (the GW dials it at load); replacing the GW's
# dispatch with the deferred-sync router path (gw-ext.q) and turning off its in-process REST
# listener; adding leader failover to the TP (tp-ext.q); widening the leader RDB's -hdbPort
# list with every worker HDB so end-of-day reloads reach them (RDB_HDB_PORTS: with
# intraday-writedown attached the WDB is the saver and its hooks read the same list for the
# WDB's -hdbPort, so a restarted WDB reloads every worker HDB); and starting RA_SCALE worker
# triplets (RDB_i follower, HDB_i, QP_i) plus REST_GW_COUNT REST adapters after the core.
# scale.sh changes the worker and adapter counts at runtime and records them in the topology.
#
# Counts (the rule in launch.sh's header): RA_SCALE is the worker count and RA_TOPO_REST_GW_COUNT
# (the record's REST_GW_COUNT line, present only in scripts that act on a running stack) else
# REST_GW_COUNT the adapter count. startup.sh sets RA_SCALE from -m or the default and never
# reads the record; restart/monitor/shutdown/scale.sh load both from the record. The hooks never
# open the record themselves, so a fresh start cannot inherit the previous run's counts.

QS_DIR="components/query-scaling"

comp_query_scaling_i_rdb_port() { echo $(( PARALLEL_PORT_RANGE_START + 3*$1 )); }
comp_query_scaling_i_hdb_port() { echo $(( PARALLEL_PORT_RANGE_START + 3*$1 + 1 )); }
comp_query_scaling_i_qp_port()  { echo $(( PARALLEL_PORT_RANGE_START + 3*$1 + 2 )); }

# Worker count: RA_SCALE (-m at startup; the topology record once the stack runs)
comp_query_scaling_i_workers() { echo "${RA_SCALE:-1}"; }
# REST adapter count: the topology record once the stack runs (scale.sh rest-*), else REST_GW_COUNT
comp_query_scaling_i_rest_count() { echo "${RA_TOPO_REST_GW_COUNT:-${REST_GW_COUNT:-1}}"; }

# This component sizes itself from -m (startup.sh warns when -m is given and nothing does)
comp_query_scaling_scales() { return 0; }
# Extra lines for the topology record (read back as RA_TOPO_REST_GW_COUNT)
comp_query_scaling_topology() { echo "REST_GW_COUNT=$(comp_query_scaling_i_rest_count)"; }
comp_query_scaling_i_hdb_ports() {   # all worker HDB ports for the leader's EOD reload list
  local i out=""
  for ((i=0; i<$(comp_query_scaling_i_workers); i++)); do out="$out $(comp_query_scaling_i_hdb_port "$i")"; done
  echo "$out"
}

comp_query_scaling_env() {
  export GW_NO_REST=1
  export RDB_HDB_PORTS="$HDB_PORT$(comp_query_scaling_i_hdb_ports)"
  ra_add_ext GW "$QS_DIR/src/gw-ext.q"
  ra_add_ext TP "$QS_DIR/src/tp-ext.q"
  echo "  Query scaling:    [$(comp_query_scaling_i_workers) worker triplet(s), $(comp_query_scaling_i_rest_count) REST adapter(s) on port $REST_PORT]"
}

comp_query_scaling_pre_core() {
  comp_query_scaling_start_one QR
  ra_wait_port "$QR_PORT" 20 || echo "  WARN: QR did not bind $QR_PORT yet; GW will retry" >&2
}

comp_query_scaling_core_args() {
  case "$1" in
    GW) echo "-qrPort $QR_PORT -reqTimeout $REQ_TIMEOUT" ;;
    *) ;;
  esac
}

comp_query_scaling_start() {
  local i
  for ((i=0; i<$(comp_query_scaling_i_workers); i++)); do comp_query_scaling_start_triplet "$i"; done
  for ((i=0; i<$(comp_query_scaling_i_rest_count); i++)); do comp_query_scaling_start_one "REST_GW_$i"; done
}

comp_query_scaling_start_triplet() {
  comp_query_scaling_start_one "RDB_$1"
  comp_query_scaling_start_one "HDB_$1"
  comp_query_scaling_start_one "QP_$1"
}

comp_query_scaling_start_one() {
  local n=$1 i=${1##*_}
  case "$n" in
    QR)
      launch_q QR "$RA_HOME/$QS_DIR/src/qr.q" -p "$QR_PORT"
      printf '  Started %-12s [%s]\n' QR "$QR_PORT" ;;
    RDB_[0-9]*)
      # shellcheck disable=SC2086
      launch_q "$n" "$RA_CORE/src/rdb.q" -p "$(comp_query_scaling_i_rdb_port "$i")" -T "$QUERY_TIMEOUT" \
        -tplogDir "$TPLOG_DIR" -hdbDir "$HDB_DIR" -schemaDir "$SCHEMA_DIR" \
        -tpPort "$TICK_PORT" -hdbPort "$(comp_query_scaling_i_hdb_port "$i")" -role follower $PERSIST_FLAG
      printf '  Started %-12s [%s]\n' "$n" "$(comp_query_scaling_i_rdb_port "$i")" ;;
    HDB_[0-9]*)
      launch_q "$n" "$RA_CORE/src/hdb.q" -p "$(comp_query_scaling_i_hdb_port "$i")" -T "$QUERY_TIMEOUT" \
        -hdbDir "$HDB_DIR" -schemaDir "$SCHEMA_DIR"
      printf '  Started %-12s [%s]\n' "$n" "$(comp_query_scaling_i_hdb_port "$i")" ;;
    QP_[0-9]*)
      launch_q "$n" "$RA_HOME/$QS_DIR/src/qp.q" -p "$(comp_query_scaling_i_qp_port "$i")" -T "$QUERY_TIMEOUT" \
        -qrPort "$QR_PORT" -gwPort "$GW_PORT" -rdbPort "$(comp_query_scaling_i_rdb_port "$i")" -hdbPort "$(comp_query_scaling_i_hdb_port "$i")"
      printf '  Started %-12s [%s] -> RDB_%s:%s HDB_%s:%s\n' "$n" "$(comp_query_scaling_i_qp_port "$i")" "$i" "$(comp_query_scaling_i_rdb_port "$i")" "$i" "$(comp_query_scaling_i_hdb_port "$i")" ;;
    REST_GW_[0-9]*)
      launch_q "$n" "$RA_HOME/$QS_DIR/src/rest-gw.q" -p "rp,$REST_PORT" -gwPort "$GW_PORT" -analyticsDir "$ANALYTIC_DIR"
      printf '  Started %-12s [rp,%s] -> GW:%s\n' "$n" "$REST_PORT" "$GW_PORT" ;;
    *) return 1 ;;
  esac
}

comp_query_scaling_processes() {
  local i out="QR"
  for ((i=0; i<$(comp_query_scaling_i_workers); i++)); do out="$out RDB_$i HDB_$i QP_$i"; done
  for ((i=0; i<$(comp_query_scaling_i_rest_count); i++)); do out="$out REST_GW_$i"; done
  echo "$out"
}

comp_query_scaling_port() {
  local i=${1##*_}
  case "$1" in
    QR) echo "$QR_PORT" ;;
    RDB_[0-9]*) comp_query_scaling_i_rdb_port "$i" ;;
    HDB_[0-9]*) comp_query_scaling_i_hdb_port "$i" ;;
    QP_[0-9]*)  comp_query_scaling_i_qp_port "$i" ;;
    REST_GW_[0-9]*) echo "$REST_PORT" ;;
    *) return 1 ;;
  esac
}

comp_query_scaling_owns() {
  case "$1" in QR|RDB_[0-9]*|HDB_[0-9]*|QP_[0-9]*|REST_GW_[0-9]*) return 0 ;; *) return 1 ;; esac
}

comp_query_scaling_restart() {
  ra_kill "$1" || echo "  No running process found for $1"
  comp_query_scaling_start_one "$1"
}

comp_query_scaling_verify() {
  local n; n=$(comp_query_scaling_i_workers)
  # startup.sh validates -m as a positive integer; guard anyway so "0<=count" can never pass vacuously
  case $n in ''|*[!0-9]*|0*) echo "  ERROR: worker count '$n' is not a positive integer; no workers to wait for" >&2; return 1 ;; esac
  printf '  Waiting for %s worker(s) to register with the QR... ' "$n"
  if q "$RA_HOME/$QS_DIR/utils/wait-ready.q" -port "$QR_PORT" -timeout 60 \
       -pred "(${n}>0)and ${n}<=count select from WORKERS where alive" </dev/null 2>/dev/null | grep -q READY; then
    echo "ready."
  else
    echo "NOT READY (workers register on their own schedule; check the QP logs)." >&2
  fi
}
