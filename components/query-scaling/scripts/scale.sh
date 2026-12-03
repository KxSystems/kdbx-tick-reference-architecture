#!/bin/bash
# Scale the query path at runtime: worker triplets (RDB_i + HDB_i + QP_i) and REST adapters.
#
# Usage: ./components/query-scaling/scripts/scale.sh <action> [N] [-e envfile]   (options in any order)
#   up [N]        add N worker triplets (default 1)
#   down [N]      remove the last N triplets
#   to N          scale to exactly N triplets
#   rest-up [N] | rest-down [N] | rest-to N      the same for REST adapters (shared REST_PORT)
#   status        show the running counts and port allocation
#
# New HDBs are registered with the saver for end-of-day reloads: the leader RDB (.rdb.addHdb),
# or the WDB (.wdb.addHdb on WDB_PORT) when intraday-writedown is attached. The counts
# are recorded in $PROCESS_LOG_DIR/.topology (SCALE, REST_GW_COUNT) so monitor.sh and restart.sh
# follow them while the stack runs. The record describes the RUNNING stack only: the next
# startup.sh sizes itself from its own -m (or the default), not from this record.
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../core/scripts/lib/launch.sh"
ra_init

usage() { sed -n '2,11p' "$0" >&2; exit 1; }
action=""
count=""
ENV_FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    -e) [ $# -ge 2 ] || usage; ENV_FILE=$2; shift 2 ;;
    -e*) ENV_FILE=${1#-e}; shift ;;
    -*) echo "Unknown option: $1" >&2; usage ;;
    *)
      if [ -z "$action" ]; then action=$1
      elif [ -z "$count" ] && [ -z "${1//[0-9]/}" ]; then count=$1
      else echo "Unexpected argument: $1" >&2; usage; fi
      shift ;;
  esac
done
[ -n "$action" ] || usage
count=${count:-1}

ra_env_compose "$ENV_FILE"
ra_read_topology || { echo "No topology record — start the stack first" >&2; exit 1; }
case " $RA_COMPONENTS " in *" query-scaling "*) ;; *) echo "query-scaling is not attached to this stack" >&2; exit 1 ;; esac
ra_env_compose "$ENV_FILE"
ra_source_hooks
for c in $RA_COMPONENTS; do ra_call "$c" env >/dev/null; done

# Running counts from the processes themselves (highest index + 1)
running_count() {   # $1 = RDB|HDB|QP|REST_GW
  local max=-1 pid name i
  while read -r pid name; do
    case "$name" in "$1"_[0-9]*) i=${name##*_}; [ "$i" -gt "$max" ] && max=$i ;; esac
  done < <(ra_all_stack_pids)
  echo $((max + 1))
}
set_topology() {   # $1 key, $2 value
  local f; f=$(ra_topology_file)
  if grep -q "^$1=" "$f" 2>/dev/null; then
    sed -i.bak "s/^$1=.*/$1=$2/" "$f" && rm -f "$f.bak"
  else
    echo "$1=$2" >> "$f"
  fi
}
# The saver's HDB reload list: with intraday-writedown attached the saver is the WDB (no RDB
# saves), otherwise the leader RDB.
register_hdb() {
  local saver=RDB port=$RDB_PORT fn=.rdb.addHdb
  case " $RA_COMPONENTS " in *" intraday-writedown "*) saver=WDB; port=$WDB_PORT; fn=.wdb.addHdb ;; esac
  if ra_proc_alive "$saver"; then
    sleep 0.5
    q "$RA_HOME/components/query-scaling/utils/add-hdb-peer.q" -leaderPort "$port" -fn "$fn" -hdbHost localhost -hdbPort "$(comp_query_scaling_i_hdb_port "$1")" </dev/null \
      >> "$PROCESS_LOG_DIR/startup.log" 2>&1 && echo "  Registered HDB_$1 with the saver ($saver) for EOD reloads" \
      || echo "  WARN: could not notify the saver ($saver) (picked up on its next start)"
  else
    echo "  The saver ($saver) is not running: HDB_$1 joins its reload list on its next start"
  fi
}

cur_w=$(running_count QP)
cur_r=$(running_count REST_GW)
case "$action" in
  status)
    echo "Worker triplets: $cur_w"
    for ((i=0; i<cur_w; i++)); do echo "  $i: RDB_$i:$(comp_query_scaling_i_rdb_port $i) HDB_$i:$(comp_query_scaling_i_hdb_port $i) QP_$i:$(comp_query_scaling_i_qp_port $i)"; done
    echo "REST adapters: $cur_r (shared port $REST_PORT)" ;;
  up|to)
    [ "$action" = up ] && target=$((cur_w + count)) || target=$count
    if [ "$target" -gt "$cur_w" ]; then
      echo "Scaling workers $cur_w -> $target"
      for ((i=cur_w; i<target; i++)); do comp_query_scaling_start_triplet "$i"; register_hdb "$i"; done
    elif [ "$target" -lt "$cur_w" ]; then
      echo "Scaling workers $cur_w -> $target"
      for ((i=cur_w-1; i>=target; i--)); do ra_kill "QP_$i"; ra_kill "RDB_$i"; ra_kill "HDB_$i"; done
    else echo "Already at $target workers."; fi
    set_topology SCALE "$target" ;;
  down)
    target=$((cur_w - count)); [ "$target" -lt 0 ] && target=0
    echo "Scaling workers $cur_w -> $target"
    for ((i=cur_w-1; i>=target; i--)); do ra_kill "QP_$i"; ra_kill "RDB_$i"; ra_kill "HDB_$i"; done
    set_topology SCALE "$target" ;;
  rest-up|rest-to)
    [ "$action" = rest-up ] && target=$((cur_r + count)) || target=$count
    if [ "$target" -gt "$cur_r" ]; then
      echo "Scaling REST adapters $cur_r -> $target"
      for ((i=cur_r; i<target; i++)); do comp_query_scaling_start_one "REST_GW_$i"; done
    elif [ "$target" -lt "$cur_r" ]; then
      echo "Scaling REST adapters $cur_r -> $target"
      for ((i=cur_r-1; i>=target; i--)); do ra_kill "REST_GW_$i"; done
    else echo "Already at $target REST adapters."; fi
    set_topology REST_GW_COUNT "$target" ;;
  rest-down)
    target=$((cur_r - count)); [ "$target" -lt 0 ] && target=0
    echo "Scaling REST adapters $cur_r -> $target"
    for ((i=cur_r-1; i>=target; i--)); do ra_kill "REST_GW_$i"; done
    set_topology REST_GW_COUNT "$target" ;;
  *) echo "Unknown action: $action" >&2; sed -n '2,11p' "$0"; exit 1 ;;
esac
echo "Done."
