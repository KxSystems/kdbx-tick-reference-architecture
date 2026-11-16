#!/bin/bash
# components/mcp/scripts/hooks.sh — lifecycle hooks (sourced by core/scripts/lib/launch.sh)
#
# The MCP server is a Python process, not a q -procName process, so it is not in the launcher's
# process list (monitor.sh does not watch it; `scripts/mcp.sh status` does). The hooks start it
# after the core (MCP_AUTOSTART=1), wait for its /health endpoint, restart it on request and
# stop it at shutdown — all through scripts/mcp.sh with the same -e file as the stack. Nothing
# in a q process changes.

MCP_DIR="components/mcp"

comp_mcp_env() {
  echo "  MCP:              [${MCP_TRANSPORT} on ${MCP_HOST}:${MCP_PORT} -> GW ${GW_PORT}, autostart=${MCP_AUTOSTART}]"
}

comp_mcp_i_envflag() { [ -n "${RA_ENV_FILE:-}" ] && printf -- '-e %s' "$RA_ENV_FILE"; }

comp_mcp_start() {
  if [ "${MCP_AUTOSTART:-1}" != "1" ]; then
    echo "  MCP not started (MCP_AUTOSTART=0): components/mcp/scripts/mcp.sh start"
    return 0
  fi
  # shellcheck disable=SC2046
  "$RA_HOME/$MCP_DIR/scripts/mcp.sh" start $(comp_mcp_i_envflag) | sed 's/^/  /'
}

comp_mcp_port() {
  case "$1" in MCP) echo "$MCP_PORT" ;; *) return 1 ;; esac
}

comp_mcp_owns() {
  case "$1" in MCP) return 0 ;; *) return 1 ;; esac
}

# restart.sh MCP: mcp.sh restart (scoped to this stack's pid file / MCP_PORT), then the same
# /health wait as startup, so the caller gets a serving server back, not a starting one
comp_mcp_restart() {
  # shellcheck disable=SC2046
  "$RA_HOME/$MCP_DIR/scripts/mcp.sh" restart $(comp_mcp_i_envflag) || return 1
  comp_mcp_verify
}

# Readiness: /health on the server's own port (the HTTP transport); stdio has no listener.
# Returns 1 when the server is still not answering after the wait (startup.sh reports and
# continues; restart.sh's caller sees the status).
comp_mcp_verify() {
  [ "${MCP_AUTOSTART:-1}" = "1" ] || return 0
  [ "${MCP_TRANSPORT:-streamable-http}" = "streamable-http" ] || return 0
  local i=0
  printf '  Waiting for the MCP server /health... '
  while [ "$i" -lt 180 ]; do
    if curl -sf "http://${MCP_HOST:-127.0.0.1}:${MCP_PORT}/health" >/dev/null 2>&1; then echo "ready."; return 0; fi
    sleep 1; i=$((i+1))
  done
  echo "NOT READY (first start syncs the venv and loads the embedding model; see $PROCESS_LOG_DIR/MCP_*.log)." >&2
  return 1
}

comp_mcp_stop() {
  # shellcheck disable=SC2046
  "$RA_HOME/$MCP_DIR/scripts/mcp.sh" stop $(comp_mcp_i_envflag)
}
