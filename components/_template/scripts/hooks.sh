#!/bin/bash
# components/<name>/scripts/hooks.sh — lifecycle hooks, sourced by core/scripts/lib/launch.sh.
#
# Function names are comp_<name>_<hook> with dashes in <name> replaced by underscores. Every
# hook is optional; define the ones the component needs. The library's launch_q, ra_kill,
# ra_add_ext, ra_wait_port, ra_proc_alive and the composed environment are available.
#
# Order at startup: env -> pre_core -> (core processes, each asking core_args) -> start -> verify.

# Adjust launch variables before anything starts: e.g. point the GW's rdb tier elsewhere,
# widen the leader RDB's -hdbPort list, or attach extension files to core processes.
comp_template_env() {
  :
  # export GW_RDB_PORT="$EXAMPLE_PORT"
  # ra_add_ext TP "components/template/src/tp-ext.q"
  # ra_add_ext ALL "components/template/src/catalog-ext.q"     # early extension, every process
}

# Processes the core depends on at startup (e.g. an IDB the RDB signals on its first flush)
comp_template_pre_core() {
  :
}

# Extra q arguments for a core process ("$1" is TP|RDB|HDB|FH|RTE|GW); echo them
comp_template_core_args() {
  case "$1" in
    *) ;;
  esac
}

# Environment for one core process only ("$1" is TP|RDB|HDB|...); echo VAR=value words. The
# launcher puts them in front of that q with `env`, so nothing leaks to other processes.
comp_template_core_env() {
  case "$1" in
    *) ;;
  esac
}

# Start the component's own processes (after the core is up)
comp_template_start() {
  :
  # launch_q EXAMPLE "$RA_HOME/components/template/src/example.q" -p "$EXAMPLE_PORT"
  # printf '  Started %-12s [%s]\n' EXAMPLE "$EXAMPLE_PORT"
}

# Names of the component's processes, for verification, monitoring and shutdown
comp_template_processes() {
  :
  # echo "EXAMPLE"
}

# Configured port of one of its processes ("$1")
comp_template_port() {
  case "$1" in
    *) return 1 ;;
  esac
}

# Is "$1" one of this component's processes?
comp_template_owns() {
  case "$1" in
    *) return 1 ;;
  esac
}

# Kill and relaunch one of its processes ("$1")
comp_template_restart() {
  ra_kill "$1" || echo "  No running process found for $1"
  comp_template_start_one "$1"
}

comp_template_start_one() {
  :
}

# Readiness wait after everything is up (print a line, never fail the startup)
comp_template_verify() {
  :
}

# Stop anything that is not a -procName q process (a Python server, say)
comp_template_stop() {
  :
}

# Optional: define this if the component sizes itself from RA_SCALE (startup.sh -m). startup.sh
# warns when -m is given and no attached component defines it. Read RA_SCALE in the hooks above;
# never read $PROCESS_LOG_DIR/.topology yourself (a fresh start must not inherit the last run).
# comp_template_scales() { return 0; }

# Optional: extra KEY=value lines for the topology record of the running stack; the scripts that
# act on a running stack (restart, monitor, shutdown, scale) hand them back as RA_TOPO_<KEY>.
# comp_template_topology() { echo "EXAMPLE_COUNT=${RA_TOPO_EXAMPLE_COUNT:-${EXAMPLE_COUNT:-1}}"; }
