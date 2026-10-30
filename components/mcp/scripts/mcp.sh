#!/bin/bash
# components/mcp/scripts/mcp.sh — start / stop / restart / status of the MCP server.
#
# Usage: ./components/mcp/scripts/mcp.sh {start|stop|restart|status} [-e envfile]
#
# Composes the same environment as the lifecycle scripts (your -e file, samples/env/core.env, the
# attached components' fragments) and derives the server's KDBX_* settings from it, so the MCP
# server always points at this stack's gateway and embeds with the deployment's model:
#   KDBX_DB_HOST=127.0.0.1 KDBX_DB_PORT=$GW_PORT KDBX_DB_TLS (from TLS_MODE)
#   KDBX_MCP_HOST/PORT/TRANSPORT/LOG_LEVEL/SERVER_NAME from MCP_*
#   EMBED_MODEL/EMBED_DIMS/EMBED_QUERY_PREFIX/EMBED_DEVICE, HF_HUB_OFFLINE, TRANSFORMERS_OFFLINE
# The server runs from components/mcp/kdb-x-mcp-server with uv (`uv sync` once to create its
# .venv, gitignored). Pid file and log live in PROCESS_LOG_DIR (MCP.pid, MCP_<timestamp>.log).
set -uo pipefail
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../core/scripts/lib/launch.sh"
ra_init

ACTION="${1:-start}"
shift || true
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
LOG_DIR="${PROCESS_LOG_DIR:-$RA_HOME/app/proclogs}"
mkdir -p "$LOG_DIR"
PIDFILE="$LOG_DIR/MCP.pid"
UV="${MCP_UV:-uv}"

# The pid file alone is not proof: a recycled pid must also be OUR server binary
is_running() {
  local pid
  [ -f "$PIDFILE" ] || return 1
  pid=$(cat "$PIDFILE" 2>/dev/null) || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  case " $(ps -o args= -p "$pid" 2>/dev/null) " in *"$SERVER_DIR/.venv/bin/mcp-server"*) return 0 ;; *) return 1 ;; esac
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
}

start() {
  if is_running; then echo "MCP already running (pid $(cat "$PIDFILE"))"; return 0; fi
  [ -d "$SERVER_DIR" ] || { echo "ERROR: MCP server directory not found: $SERVER_DIR" >&2; return 1; }
  command -v "$UV" >/dev/null 2>&1 || { echo "ERROR: uv not found (MCP_UV=$UV); install uv to run the MCP server" >&2; return 1; }
  if [ ! -x "$SERVER_DIR/.venv/bin/mcp-server" ]; then
    echo "Creating the MCP server venv (uv sync, first start only)..."
    ( cd "$SERVER_DIR" && "$UV" sync --frozen --no-dev ) || { echo "ERROR: uv sync failed" >&2; return 1; }
  fi
  local log="$LOG_DIR/MCP_$(date -u +%Y%m%dT%H%M%S).log"
  # The subshell exec's into the server, so $! is the server's pid and ALL of its descriptors
  # point at the log/devnull: nothing inherits a caller's pipe (a leaked write end would keep
  # `startup.sh | ...` waiting for EOF forever). nohup makes it survive the caller's terminal.
  ( cd "$SERVER_DIR" && server_env && exec nohup "$SERVER_DIR/.venv/bin/mcp-server" ) >> "$log" 2>&1 < /dev/null &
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

stop() {
  local stopped=0 pid
  if is_running; then
    pid=$(cat "$PIDFILE")
    if kill "$pid" 2>/dev/null; then
      stopped=1
      local i=0
      while [ "$i" -lt 20 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.25; i=$((i+1)); done
      kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null
    fi
  fi
  rm -f "$PIDFILE"
  # a server started outside the pid file from THIS checkout's venv
  for pid in $(pgrep -u "$(id -un)" -f -- "$SERVER_DIR/.venv/bin/mcp-server" 2>/dev/null); do
    kill "$pid" 2>/dev/null && stopped=1
  done
  [ "$stopped" -eq 1 ] && echo "MCP stopped" || echo "MCP not running"
}

status() {
  if is_running; then echo "MCP running (pid $(cat "$PIDFILE")) on ${MCP_HOST}:${MCP_PORT}"
  elif pgrep -u "$(id -un)" -f -- "$SERVER_DIR/.venv/bin/mcp-server" >/dev/null 2>&1; then echo "MCP running (no pid file)"
  else echo "MCP not running"; return 1; fi
}

case "$ACTION" in
  start)   start ;;
  stop)    stop ;;
  restart) stop; sleep 1; start ;;
  status)  status ;;
  *) echo "Usage: $0 {start|stop|restart|status} [-e envfile]" >&2; exit 1 ;;
esac
