#!/bin/bash
# components/intraday-writedown/scripts/hooks.sh — lifecycle hooks (sourced by core/scripts/lib/launch.sh)
#
# Attaches by: giving the core RDB the writedown role with its flush extension; relaying the
# flush watermark through the TP (tp-ext.q); registering the `idb tier on the GW (gw-ext.q);
# appending `idb to the catalog tiers and to every persisted table's placement
# (catalog-ext.q, loaded early in every process); starting the IDB before the core RDB so the
# first flush signal lands on a live IDB; starting a chained (query-role) RDB after the core.
# With query-scaling attached every QP worker also gets -idbPort, so the IDB is a third peer of
# each worker (qp.q derives one peer per -<tier>Port in .catalog.tiers) and `all fans out to it;
# and every replica RDB_i gets -idbDir plus rdb-chained.q through -ext, so it sheds on the flush
# watermark like the CHAINED_RDB (a worker's rdb tier is the un-flushed tail, never the flushed
# rows the idb tier also holds) and is ineligible for end of day (only the writedown RDB saves).

IW_DIR="components/intraday-writedown"

comp_intraday_writedown_env() {
  export RDB_ROLE=writedown
  export GW_RDB_PORT="$CHAINED_RDB_PORT"
  ra_add_ext ALL "$IW_DIR/src/catalog-ext.q"
  ra_add_ext TP  "$IW_DIR/src/tp-ext.q"
  ra_add_ext RDB "$IW_DIR/src/rdb-writedown.q"
  ra_add_ext GW  "$IW_DIR/src/gw-ext.q"
  ra_add_ext CHAINED_RDB "$IW_DIR/src/rdb-chained.q"
  echo "  Intraday flush:   [${FLUSH_INTV_MIN} min] staging [$IDB_DIR]"
}

comp_intraday_writedown_pre_core() {
  ra_ensure_dirs "$IDB_DIR"
  comp_intraday_writedown_start_one IDB
}

comp_intraday_writedown_core_args() {
  case "$1" in
    RDB) echo "-idbDir $IDB_DIR -idbPort $IDB_PORT -flushIntvMin $FLUSH_INTV_MIN" ;;
    GW)  echo "-idbPort $IDB_PORT" ;;
    QP_[0-9]*) echo "-idbPort $IDB_PORT" ;;
    RDB_[0-9]*) echo "-idbDir $IDB_DIR -ext $RA_HOME/$IW_DIR/src/rdb-chained.q" ;;
    *) ;;
  esac
}

comp_intraday_writedown_start() {
  comp_intraday_writedown_start_one CHAINED_RDB
}

comp_intraday_writedown_start_one() {
  case "$1" in
    IDB)
      launch_q IDB "$RA_HOME/$IW_DIR/src/idb.q" -p "$IDB_PORT" -T "$QUERY_TIMEOUT" \
        -hdbDir "$HDB_DIR" -idbDir "$IDB_DIR" -schemaDir "$SCHEMA_DIR"
      printf '  Started %-12s [%s]\n' IDB "$IDB_PORT" ;;
    CHAINED_RDB)
      # shellcheck disable=SC2086
      launch_q CHAINED_RDB "$RA_CORE/src/rdb.q" -p "$CHAINED_RDB_PORT" -T "$QUERY_TIMEOUT" \
        -tplogDir "$TPLOG_DIR" -hdbDir "$HDB_DIR" -schemaDir "$SCHEMA_DIR" \
        -tpPort "$TICK_PORT" -hdbPort "$HDB_PORT" -idbDir "$IDB_DIR" -role chained $PERSIST_FLAG
      printf '  Started %-12s [%s]\n' CHAINED_RDB "$CHAINED_RDB_PORT" ;;
    *) return 1 ;;
  esac
}

comp_intraday_writedown_processes() { echo "IDB CHAINED_RDB"; }

comp_intraday_writedown_port() {
  case "$1" in
    IDB) echo "$IDB_PORT" ;;
    CHAINED_RDB) echo "$CHAINED_RDB_PORT" ;;
    *) return 1 ;;
  esac
}

comp_intraday_writedown_owns() {
  case "$1" in IDB|CHAINED_RDB) return 0 ;; *) return 1 ;; esac
}

comp_intraday_writedown_restart() {
  ra_kill "$1" || echo "  No running process found for $1"
  comp_intraday_writedown_start_one "$1"
}
