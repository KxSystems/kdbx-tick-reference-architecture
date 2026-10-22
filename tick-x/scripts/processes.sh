#!/bin/bash
# Source after loading the environment. Match the script, role and configured port.
stack_pids() {
  local role=$1 port script pid cmd
  case "$role" in
    TP) port=$TICK_PORT; script=tick ;;
    RDB) port=$RDB_PORT; script=rdb ;;
    CHAINED_RDB) port=$CHAINED_RDB_PORT; script=chainedrdb ;;
    IDB) port=$IDB_PORT; script=idb ;;
    HDB) port=$HDB_PORT; script=hdb ;;
    FH) port=$FH_PORT; script=fh ;;
    RTE) port=$RTE_PORT; script=rte ;;
    GW) port=$GW_PORT; script=gw ;;
    *) return 1 ;;
  esac
  for pid in $(pgrep -f "tick-x/src/$script.q" || true); do
    cmd=$(ps -p "$pid" -o args= 2>/dev/null) || continue
    [[ " $cmd " == *" tick-x/src/$script.q "* ]] || continue
    [[ " $cmd " == *" -p $port "* ]] || continue
    [[ " $cmd " == *" -procName $role "* ]] || continue
    printf '%s\n' "$pid"
  done
}
