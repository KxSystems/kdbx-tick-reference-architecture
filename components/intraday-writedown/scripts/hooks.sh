#!/bin/bash
# components/intraday-writedown/scripts/hooks.sh — lifecycle hooks (sourced by core/scripts/lib/launch.sh)
#
# Attaches by: giving the core RDB the query role with its shed-on-cut extension (rdb-query.q:
# it serves the `rdb tier, holds only the un-flushed rows and never saves); adding the saver
# registry and the cut / confirmation relay to the TP (tp-ext.q); registering the `idb tier on
# the GW (gw-ext.q); appending `idb to the catalog tiers and to every persisted table's
# placement and claiming the persisted tables for the writer role `wdb (catalog-ext.q, loaded
# early in every process); starting the IDB before the core so the first load signal lands on a
# live IDB; and starting the WDB (the only saver) after the core, or right after the TP when
# there is no TP log (see "Start order" below). The GW's rdb tier points at
# the core RDB (RDB_PORT): nothing here redirects it.
# With query-scaling attached every QP worker also gets -idbPort, so the IDB is a third peer of
# each worker (qp.q derives one peer per -<tier>Port in .catalog.tiers) and `all fans out to it;
# every replica RDB_i gets -idbDir, -idbPort and rdb-query.q through -ext, so it sheds on the
# cuts like the core RDB; and the WDB's HDB reload list is RDB_HDB_PORTS, the list query-scaling
# builds from the topology record (the base HDB plus every worker HDB).

IW_DIR="components/intraday-writedown"

comp_intraday_writedown_env() {
  export RDB_ROLE=query
  ra_add_ext ALL "$IW_DIR/src/catalog-ext.q"
  ra_add_ext TP  "$IW_DIR/src/tp-ext.q"
  ra_add_ext RDB "$IW_DIR/src/rdb-query.q"
  ra_add_ext GW  "$IW_DIR/src/gw-ext.q"
  echo "  Intraday flush:   [${FLUSH_INTV_MIN} min] staging [$IDB_DIR] saver [WDB:$WDB_PORT]"
  if [ "${REALTIME_PERSIST:-1}" = "0" ]; then
    echo "  Intraday flush:   REALTIME_PERSIST=0 means NO TP LOG, not nothing on disk: the WDB still flushes and merges; rows that arrive while it is down are lost"
  fi
}

comp_intraday_writedown_pre_core() {
  ra_ensure_dirs "$IDB_DIR"
  comp_intraday_writedown_start_one IDB
}

comp_intraday_writedown_core_args() {
  case "$1" in
    RDB) echo "-idbDir $IDB_DIR -idbPort $IDB_PORT" ;;
    GW)  echo "-idbPort $IDB_PORT" ;;
    QP_[0-9]*) echo "-idbPort $IDB_PORT" ;;
    RDB_[0-9]*) echo "-idbDir $IDB_DIR -idbPort $IDB_PORT -ext $RA_HOME/$IW_DIR/src/rdb-query.q" ;;
    *) ;;
  esac
}

# Supervision. Nothing here restarts a dead WDB. core/scripts/monitor.sh relaunches dead
# processes through the owns/restart hooks below when it is run, by hand or from cron; it is
# not a daemon. Unattended restart on bare metal depends on the systemd units of the later MR.
# wdb.q recovers its own state whenever it starts: the days it did not close are found on disk
# and rebuilt from their TP logs before it goes live.
#
# Start order. With a TP log the WDB starts after the core (start): whatever was published before
# it registered is replayed from the log. With REALTIME_PERSIST=0 there is no log, so the WDB is
# started right after the TP (post_tp) and the launcher waits for its registration before the
# RDB, the feed and the rest: otherwise the feed's first messages reach the TP before the WDB
# does, are never staged, and every day that begins with a stack start closes complete=0
# reason=gap. A publisher outside this launcher that beats the WDB to the TP still loses those
# rows (the accepted -noPersist loss: nothing can be rebuilt without a log).
comp_intraday_writedown_start() {
  [ "${REALTIME_PERSIST:-1}" = "0" ] && return 0      # started by post_tp
  comp_intraday_writedown_start_one WDB
}

comp_intraday_writedown_post_tp() {
  [ "${REALTIME_PERSIST:-1}" = "0" ] || return 0
  comp_intraday_writedown_start_one WDB
  comp_intraday_writedown_wait_saver "$!" "${WDB_START_WAIT_S:-30}"
}

# Wait until the WDB with pid $1 has registered as the saver. It writes <IDB_DIR>/.saver with its
# pid twice: with state=claimed when the TP gives it the saver role (it then closes the days it
# finds unclosed, and is not subscribed yet), and with state=registered once the TP accepted the
# registration. Only the second counts here: a feed started while the WDB is still recovering
# would publish rows nobody saves. Gives up, with a warning, after $2 seconds or as soon as the
# process is gone; the start carries on either way.
comp_intraday_writedown_wait_saver() {
  local pid=$1 secs=${2:-30} i=0
  while [ "$i" -lt "$((secs*10))" ]; do
    if grep -q "^pid=$pid\$" "$IDB_DIR/.saver" 2>/dev/null && ! grep -q '^state=claimed$' "$IDB_DIR/.saver" 2>/dev/null; then
      echo "  WDB registered as the saver before the feed starts (REALTIME_PERSIST=0)"
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || { echo "  WARN: the WDB exited before it registered; see $PROCESS_LOG_DIR/startup.log" >&2; return 1; }
    sleep 0.1; i=$((i+1))
  done
  echo "  WARN: the WDB did not register within ${secs}s (WDB_START_WAIT_S); rows published before it does are not saved (REALTIME_PERSIST=0)" >&2
  return 1
}

comp_intraday_writedown_start_one() {
  case "$1" in
    IDB)
      launch_q IDB "$RA_HOME/$IW_DIR/src/idb.q" -p "$IDB_PORT" -T "$QUERY_TIMEOUT" \
        -hdbDir "$HDB_DIR" -idbDir "$IDB_DIR" -schemaDir "$SCHEMA_DIR" -tpPort "$TICK_PORT"
      printf '  Started %-12s [%s]\n' IDB "$IDB_PORT" ;;
    WDB)
      # The reload list: RDB_HDB_PORTS when query-scaling built it (base HDB + every worker HDB)
      # shellcheck disable=SC2086
      launch_q WDB "$RA_HOME/$IW_DIR/src/wdb.q" -p "$WDB_PORT" \
        -tpPort "$TICK_PORT" -hdbDir "$HDB_DIR" -idbDir "$IDB_DIR" -idbPort "$IDB_PORT" \
        -tplogDir "$TPLOG_DIR" -schemaDir "$SCHEMA_DIR" -hdbPort ${RDB_HDB_PORTS:-$HDB_PORT} \
        -flushIntvMin "$FLUSH_INTV_MIN" $PERSIST_FLAG
      printf '  Started %-12s [%s]\n' WDB "$WDB_PORT" ;;
    *) return 1 ;;
  esac
}

comp_intraday_writedown_processes() { echo "IDB WDB"; }

comp_intraday_writedown_port() {
  case "$1" in
    IDB) echo "$IDB_PORT" ;;
    WDB) echo "$WDB_PORT" ;;
    *) return 1 ;;
  esac
}

comp_intraday_writedown_owns() {
  case "$1" in IDB|WDB) return 0 ;; *) return 1 ;; esac
}

comp_intraday_writedown_restart() {
  ra_kill "$1" || echo "  No running process found for $1"
  comp_intraday_writedown_start_one "$1"
}
