#!/bin/bash
# components/mcp/scripts/mcp.sh — start / stop / restart / status of the MCP server.
#
# Usage: ./components/mcp/scripts/mcp.sh {start|stop|restart|status} [-e envfile]
# The action is required: no action, or an unknown one, prints the usage text on stderr and exits 1
# (it does not default to start).
#
# Composes the same environment as the lifecycle scripts (your -e file, samples/env/core.env, the
# attached components' fragments) and derives the server's KDBX_* settings from it, so the MCP
# server always points at this stack's gateway and embeds with the deployment's model:
#   KDBX_DB_HOST=127.0.0.1 KDBX_DB_PORT=$GW_PORT KDBX_DB_TLS (from TLS_MODE)
#   KDBX_MCP_HOST/PORT/TRANSPORT/LOG_LEVEL/SERVER_NAME from MCP_*
#   EMBED_MODEL/EMBED_DIMS/EMBED_QUERY_PREFIX/EMBED_DEVICE, HF_HUB_OFFLINE, TRANSFORMERS_OFFLINE
# The server runs from components/mcp/kdb-x-mcp-server with uv (`uv sync` once to create its
# .venv, gitignored). Pid file and log live in PROCESS_LOG_DIR (MCP.pid, MCP_<timestamp>.log).
#
# Scope. stop and status act on THIS stack's server only: the pid in this stack's pid file
# ($PROCESS_LOG_DIR/MCP.pid), or — when the pid file is missing or stale — the process listening
# on this stack's MCP_PORT, and only if that process is this user's and runs this checkout's
# server binary. There is no pattern kill: several stacks run from one checkout (different -e
# files, different MCP_PORT and PROCESS_LOG_DIR) and a `pgrep -f .venv/bin/mcp-server` would
# match every one of them. The stdio transport has no port, so there the pid file is the only
# handle.
set -uo pipefail
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../core/scripts/lib/launch.sh"
ra_init

USAGE="Usage: $0 {start|stop|restart|status} [-e envfile]"
ACTION="${1:-}"
case "$ACTION" in
  start|stop|restart|status) ;;
  *) echo "$USAGE" >&2; exit 1 ;;
esac
shift
ENV_FILE=""
while getopts 'e:' flag; do
  case "$flag" in e) ENV_FILE=$OPTARG ;; *) exit 1 ;; esac
done

ra_env_compose "$ENV_FILE"
ra_read_topology || true
# No -e given but the running stack recorded one: use the same file, so a hand-run
# `mcp.sh status|stop` sees the stack's GW_PORT/MCP_PORT rather than the defaults
if [ -z "$ENV_FILE" ]; then
  ENV_FILE=$(sed -n 's/^ENV_FILE=//p' "$(ra_topology_file)" 2>/dev/null || true)
  [ -n "$ENV_FILE" ] && [ ! -f "$ENV_FILE" ] && ENV_FILE=""
fi
ra_env_compose "$ENV_FILE"       # re-source so the attached components' envs are included
# The component's own defaults even when it is not in the topology (started by hand)
# shellcheck disable=SC1091
. "$RA_HOME/components/mcp/component.env"

SERVER_DIR="$RA_HOME/components/mcp/kdb-x-mcp-server"
SERVER_BIN="$SERVER_DIR/.venv/bin/mcp-server"
LOG_DIR="${PROCESS_LOG_DIR:-$RA_HOME/app/proclogs}"
mkdir -p "$LOG_DIR"
PIDFILE="$LOG_DIR/MCP.pid"
UV="${MCP_UV:-uv}"

# Is PID this user's process running THIS checkout's server binary? (a pid file can hold a
# recycled pid; a port can be held by anything)
is_ours() {
  local pid=$1
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  [ "$(ps -o uid= -p "$pid" 2>/dev/null | tr -d ' ')" = "$(id -u)" ] || return 1
  case " $(ps -o args= -p "$pid" 2>/dev/null) " in *"$SERVER_BIN"*) return 0 ;; *) return 1 ;; esac
}

# The pid file alone is not proof: the pid must also be our server
is_running() {
  local pid
  [ -f "$PIDFILE" ] || return 1
  pid=$(cat "$PIDFILE" 2>/dev/null) || return 1
  is_ours "$pid"
}

# The pid listening on this stack's MCP_PORT (HTTP transport only; stdio has no listener).
# lsof on macOS and most Linux hosts, ss where lsof is absent. Prints nothing when no one listens.
port_pid() {
  [ "${MCP_TRANSPORT:-streamable-http}" = "streamable-http" ] || return 1
  local pid=""
  if command -v lsof >/dev/null 2>&1; then
    pid=$(lsof -nP -iTCP:"$MCP_PORT" -sTCP:LISTEN -t 2>/dev/null | head -1)
  elif command -v ss >/dev/null 2>&1; then
    pid=$(ss -ltnpH "sport = :$MCP_PORT" 2>/dev/null | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -1)
  fi
  [ -n "$pid" ] || return 1
  echo "$pid"
}

# Resolve this stack's server: the pid file first, else the listener on MCP_PORT when it is
# ours. Prints "<pid> <how>" (how: pidfile | port) or nothing.
find_server() {
  local pid
  if is_running; then echo "$(cat "$PIDFILE") pidfile"; return 0; fi
  if pid=$(port_pid) && is_ours "$pid"; then echo "$pid port"; return 0; fi
  return 1
}

# Export the server's settings into the CURRENT shell (called inside the launch subshell only).
# Plain exports, never an `env A=b C=d` word list: EMBED_QUERY_PREFIX for an asymmetric model is
# "query: " with a space, and the server name may have spaces too — word splitting would hand
# half the value to `env` as the command to run.
server_env() {
  local tls="false"
  [ "${TLS_MODE:-0}" != "0" ] && tls="true"
  export KDBX_DB_HOST=127.0.0.1 KDBX_DB_PORT="${GW_PORT}" KDBX_DB_TLS="${tls}"
  export KDBX_MCP_HOST="${MCP_HOST}" KDBX_MCP_PORT="${MCP_PORT}" KDBX_MCP_TRANSPORT="${MCP_TRANSPORT}"
  export KDBX_MCP_LOG_LEVEL="${MCP_LOG_LEVEL}" KDBX_MCP_SERVER_NAME="${MCP_SERVER_NAME}" MCP_TOON_OUTPUT="${MCP_TOON_OUTPUT}"
  [ -n "${EMBED_MODEL:-}" ] && export EMBED_MODEL
  [ -n "${EMBED_DIMS:-}" ] && export EMBED_DIMS
  export EMBED_QUERY_PREFIX="${EMBED_QUERY_PREFIX-}"
  [ -n "${EMBED_DEVICE:-}" ] && export EMBED_DEVICE
  export HF_HUB_OFFLINE="${HF_HUB_OFFLINE:-1}" TRANSFORMERS_OFFLINE="${TRANSFORMERS_OFFLINE:-1}" PYKX_LICENSED=true
  # The venv's editable install (.pth) points at the checkout the venv was built in. A private
  # copy of the tree symlinks that venv, so without this the copy would run the CHECKOUT's
  # mcp_server. PYTHONPATH precedes site-packages, so this tree's src always wins; in the
  # checkout itself both resolve to the same directory.
  export PYTHONPATH="$SERVER_DIR/src${PYTHONPATH:+:$PYTHONPATH}"
}

start() {
  local found
  if found=$(find_server); then
    echo "MCP already running (pid ${found%% *}) on ${MCP_HOST}:${MCP_PORT}"
    # a server found through its port has no (valid) pid file: adopt it so stop/status are direct
    [ "${found##* }" = "port" ] && echo "${found%% *}" > "$PIDFILE"
    return 0
  fi
  [ -d "$SERVER_DIR" ] || { echo "ERROR: MCP server directory not found: $SERVER_DIR" >&2; return 1; }
  command -v "$UV" >/dev/null 2>&1 || { echo "ERROR: uv not found (MCP_UV=$UV); install uv to run the MCP server" >&2; return 1; }
  if [ ! -x "$SERVER_BIN" ]; then
    echo "Creating the MCP server venv (uv sync, first start only)..."
    ( cd "$SERVER_DIR" && "$UV" sync --frozen --no-dev ) || { echo "ERROR: uv sync failed" >&2; return 1; }
  fi
  local log="$LOG_DIR/MCP_$(date -u +%Y%m%dT%H%M%S).log"
  # The subshell exec's into the server, so $! is the server's pid and ALL of its descriptors
  # point at the log/devnull: nothing inherits a caller's pipe (a leaked write end would keep
  # `startup.sh | ...` waiting for EOF forever). nohup makes it survive the caller's terminal.
  ( cd "$SERVER_DIR" && server_env && exec nohup "$SERVER_BIN" ) >> "$log" 2>&1 < /dev/null &
  echo $! > "$PIDFILE"
  sleep 1
  if is_running; then
    echo "Started MCP [pid $(cat "$PIDFILE")] ${MCP_TRANSPORT} ${MCP_HOST}:${MCP_PORT} -> GW ${GW_PORT}; log: $log"
  else
    echo "ERROR: MCP failed to start — see $log" >&2
    tail -5 "$log" 2>/dev/null
    rm -f "$PIDFILE"
    return 1
  fi
}

# Stop this stack's server only (see "Scope" above). A listener on MCP_PORT that is not our
# server is reported and left alone.
stop() {
  local found pid how i
  if found=$(find_server); then
    pid=${found%% *}; how=${found##* }
    [ "$how" = "port" ] && echo "MCP pid file missing or stale; stopping the server on port ${MCP_PORT} (pid $pid)"
    if kill "$pid" 2>/dev/null; then
      i=0
      while [ "$i" -lt 20 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.25; i=$((i+1)); done
      kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null
    fi
    rm -f "$PIDFILE"
    echo "MCP stopped"
    return 0
  fi
  rm -f "$PIDFILE"
  if pid=$(port_pid); then
    echo "MCP not running (port ${MCP_PORT} is held by pid $pid, which is not this checkout's MCP server — left alone)"
  else
    echo "MCP not running"
  fi
}

status() {
  local found pid
  if found=$(find_server); then
    pid=${found%% *}
    if [ "${found##* }" = "pidfile" ]; then echo "MCP running (pid $pid) on ${MCP_HOST}:${MCP_PORT}"
    else echo "MCP running (pid $pid on port ${MCP_PORT}, no pid file)"; fi
    return 0
  fi
  if pid=$(port_pid); then echo "MCP not running (port ${MCP_PORT} is held by pid $pid, not this checkout's MCP server)"
  else echo "MCP not running"; fi
  return 1
}

case "$ACTION" in
  start)   start ;;
  stop)    stop ;;
  restart) stop; sleep 1; start ;;
  status)  status ;;
  *) echo "$USAGE" >&2; exit 1 ;;
esac
