#!/bin/bash
# core/scripts/lib/launch.sh — shared library for every lifecycle script (core and components).
#
# Sourced, never executed. Bash 3.2 compatible (macOS /bin/bash): no associative arrays.
#
# Provides:
#   ra_init                       RA_HOME / RA_CORE from this file's location; cd to RA_HOME
#                                 (the caller's directory is kept in RA_CALLER_PWD: a relative
#                                 -e path is resolved against it, not against RA_HOME)
#   ra_env_compose FILE           source FILE (may be empty), then core.env, then component envs
#   ra_ensure_dirs [DIR...]       create the log, tplog and HDB directories (plus DIR...) and the
#                                 HDB sym file (ra_ensure_sym DIR: atomic, idempotent, race-safe)
#   ra_resolve_components LIST    comma list ("all" may appear in it) -> RA_COMPONENTS in
#                                 dependency order; refuses _* (templates), deploy (packaging
#                                 layer, not attachable) and a `requires` cycle (path printed)
#   ra_validate_scale VALUE       -m must be a positive integer
#   ra_scaling_components         the attached components that honour RA_SCALE (comp_<n>_scales)
#   ra_call COMP FN [args]        call comp_<name>_FN from the component's hooks.sh if defined
#   ra_add_ext PROC FILE          append an extension file to RA_EXT_<PROC>
#   core_args NAME / core_launch NAME / launch_q NAME q-args...
#   ra_port_of NAME, ra_proc_pids NAME, ra_kill NAME, ra_wait_port PORT [secs]
#   ra_wait_subscribed NAME [secs] [pid]   wait until the RDB named NAME is registered and
#                                 subscribed on the TP (lib/wait-sub.q); RA_LAUNCHED_PID is the
#                                 pid of the last launch_q, to pass as pid
#   ra_port_in_use PORT           something already listens on PORT
#   ra_expected_processes         core names + every component's processes
#   ra_alive_processes NAMES...   the subset of NAMES that is running (this user, checkout, port)
#   ra_verify_processes NAMES...  two-pass liveness check (appear, settle, re-check)
#   ra_record_topology / ra_read_topology   remember -c/-m/-s/-e in $PROCESS_LOG_DIR/.topology
#
# Scale and the topology record (one rule, every consumer): RA_SCALE is the single source of
# the worker count. startup.sh sets it from -m (an explicit -m always wins) or, with no -m,
# from the environment/default (1): a fresh start never reads the previous run's record.
# restart.sh, monitor.sh, shutdown.sh and the component scripts (scale.sh) act on a RUNNING
# stack, so they load RA_SCALE and the per-component counts from the record with
# ra_read_topology (scale.sh keeps the record current). Hooks therefore read RA_SCALE and
# RA_TOPO_<KEY> (every extra KEY=value line of the record, e.g. RA_TOPO_REST_GW_COUNT) and never
# open the record themselves.
#
# Component hooks (components/<name>/scripts/hooks.sh; <name> with dashes as underscores):
#   comp_<n>_env                 adjust launch variables (GW_RDB_PORT, RDB_HDB_PORTS, RA_EXT_*)
#   comp_<n>_pre_core            start processes the core needs first (e.g. IDB before RDB)
#   comp_<n>_post_tp             startup.sh only, right after the TP and before every other core
#                                process: a subscriber that must be registered before any publisher
#                                starts (the WDB when there is no TP log)
#                                A component whose own RDB must be on the TP before the feed starts
#                                launches it here and calls ra_wait_subscribed (see below)
#   comp_<n>_core_args PROC      echo extra q args for a core process
#   comp_<n>_core_env PROC       echo VAR=value words placed in front of that process's q only
#                                (values must not contain whitespace: the list is word-split)
#                                (env scoped to one launch: LD_LIBRARY_PATH, OMP_* for a GPU HDB)
#   comp_<n>_start               start the component's own processes (after the core)
#   comp_<n>_processes           echo the component's process names (for verify/monitor/shutdown)
#   comp_<n>_port PROC           echo the configured port of one of its processes
#   comp_<n>_owns PROC           return 0 if PROC is one of its processes
#   comp_<n>_restart PROC        kill and relaunch one of its processes
#   comp_<n>_verify              readiness wait after everything is up
#   comp_<n>_stop                stop anything that is not a -procName q process
#   comp_<n>_scales              return 0 if the component sizes itself from RA_SCALE (-m)
#   comp_<n>_topology            echo KEY=value lines to add to the topology record; each comes
#                                back as RA_TOPO_<KEY> from ra_read_topology (running stack only)

CORE_PROCESSES="TP RDB HDB FH RTE GW"

ra_init() {
  local lib_dir
  # Physical paths only (pwd -P): the processes show their resolved paths in their command lines
  # (macOS /tmp -> /private/tmp), and ra_proc_pids matches $RA_HOME/ textually.
  lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  RA_CORE="${RA_CORE:-$(dirname "$(dirname "$lib_dir")")}"
  RA_CORE="$(cd "$RA_CORE" && pwd -P)" || { echo "Cannot resolve RA_CORE=$RA_CORE" >&2; exit 1; }
  RA_HOME="${RA_HOME:-$(dirname "$RA_CORE")}"
  RA_HOME="$(cd "$RA_HOME" && pwd -P)" || { echo "Cannot resolve RA_HOME=$RA_HOME" >&2; exit 1; }
  export RA_CORE RA_HOME
  RA_CALLER_PWD="${RA_CALLER_PWD:-$(pwd -P)}"
  cd "$RA_HOME" || { echo "Cannot cd to RA_HOME=$RA_HOME" >&2; exit 1; }
  S_FLAG="${S_FLAG:-0}"
  RA_SCALE="${RA_SCALE:-1}"
  RA_SCALE_EXPLICIT="${RA_SCALE_EXPLICIT:-0}"
  RA_COMPONENTS="${RA_COMPONENTS:-}"
}

# ── Environment ───────────────────────────────────────────────────────────
# A relative path given on the command line is relative to where the operator ran the script
# (RA_CALLER_PWD), not to RA_HOME, which ra_init made the working directory.
ra_resolve_caller_path() {
  case $1 in /*) echo "$1" ;; *) echo "${RA_CALLER_PWD:-$PWD}/$1" ;; esac
}

ra_env_compose() {
  local user_env=$1 c
  if [ -n "$user_env" ]; then
    user_env=$(ra_resolve_caller_path "$user_env")
    [ -f "$user_env" ] || { echo "Config file not found: $1 (looked for $user_env)" >&2; exit 1; }
    # shellcheck disable=SC1090
    . "$user_env"
    export RA_ENV_FILE
    RA_ENV_FILE="$(cd "$(dirname "$user_env")" && pwd -P)/$(basename "$user_env")"
  fi
  # shellcheck disable=SC1091
  . "$RA_HOME/samples/env/core.env"
  for c in $RA_COMPONENTS; do
    # shellcheck disable=SC1090
    [ -f "$RA_HOME/components/$c/component.env" ] && . "$RA_HOME/components/$c/component.env"
  done
  TLS_FLAG=""
  if [ -n "${TLS_MODE:-}" ] && [ "$TLS_MODE" != "0" ]; then TLS_FLAG="-E $TLS_MODE"; fi
  PERSIST_FLAG=""
  if [ "${REALTIME_PERSIST:-1}" = "0" ]; then PERSIST_FLAG="-noPersist 1"; fi
  export RA_SCALE
}

ra_ensure_dirs() {
  local d
  for d in "$PROCESS_LOG_DIR" "$TPLOG_DIR" "$HDB_DIR" "$@"; do
    [ -n "$d" ] || continue
    if [ ! -d "$d" ]; then
      mkdir -p "$d" 2>/dev/null || { echo "ERROR: cannot create required directory: $d" >&2; exit 1; }
    fi
  done
  [ -w "$PROCESS_LOG_DIR" ] || { echo "ERROR: PROCESS_LOG_DIR is not writable: $PROCESS_LOG_DIR" >&2; exit 1; }
  ra_ensure_sym "$HDB_DIR"
}

# ── HDB sym file: created once, atomically, before any writer enumerates against it ──
# ra_ensure_sym DIR makes sure DIR/sym exists as a valid q symbol file. q creates a missing sym
# file through a temp name every process shares (`sym$`, then rename), so two first writers of a
# fresh HDB can wipe each other's symbols and leave columns decoding to the wrong values. Once
# the file exists q extends it under a whole-file lock and concurrent writers are safe
# (tests/unit/sym-init-test.q, tests/test_sym_init.py). This runs per process and per container, never
# "once before any writer", so it has to be idempotent and safe against itself:
#   * the content is the 8-byte empty symbol list (ff 01 0b 00 00 00 00 00). A zero-byte file
#     makes every .Q.en and every `\l` of the HDB fail with 'parse;
#   * it is written to a private temp file and hard-linked into place with ln. link(2) fails
#     when sym exists, so exactly one caller creates it and nobody replaces it. Not `mv -n`
#     (check-then-rename on macOS, lost symbols in 2 of 353 trials), not q `set` (the shared
#     `sym$` again), not `touch`;
#   * temp and lock names end in `$`: q's `\l <hdb>` parses every other entry of the root, a
#     leading dot included, and a file that vanishes mid-walk would fail an HDB reload.
# An existing non-empty sym is never opened, replaced or touched. A zero-byte sym is repaired in
# an HDB with no data yet (under an O_EXCL lock file, re-checked, so a second repairer cannot wipe
# what a writer added after the first repair) and refused when the HDB already holds data: symbol
# columns on disk were enumerated against the lost contents, and an empty sym would decode them
# to the wrong symbols silently. Where the file cannot be created (read-only mount, a filesystem
# without hard links) this warns and returns: q then creates it on first write, as before.
# Works with macOS, GNU and uutils userlands (ln, mv, cat, rm, printf, wc; no GNU-only flags).
ra_ensure_sym() {
  local dir=${1%/} sym tmp lock tok cur seen e i has_data=0 made=0
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  sym="$dir/sym"
  if [ -f "$sym" ] && [ -s "$sym" ]; then return 0; fi
  if [ -e "$sym" ] && [ ! -f "$sym" ]; then
    echo "WARN: $sym exists but is not a regular file; the HDB sym file was not created" >&2
    return 0
  fi
  [ -w "$dir" ] || return 0
  for e in "$dir"/*/; do
    [ -d "$e" ] || continue
    case $e in *'$/') continue ;; esac
    has_data=1; break
  done
  if [ -e "$sym" ] && [ "$has_data" = 1 ]; then
    echo "ERROR: $sym is empty (zero bytes) but $dir holds data." >&2
    echo "       Symbol columns on disk were enumerated against the lost contents, so the file is not" >&2
    echo "       recreated: restore sym from a backup, or move the data aside to start the HDB over." >&2
    exit 1
  fi
  # private temp file holding the header, created with O_EXCL (noclobber) so a name is never shared
  for i in 1 2 3 4 5; do
    tmp="$dir/sym.init.${HOSTNAME:-host}.$$.$RANDOM\$"
    if ( set -C; printf '\377\001\013\000\000\000\000\000' > "$tmp" ) 2>/dev/null; then made=1; break; fi
  done
  if [ "$made" != 1 ] || [ "$(wc -c < "$tmp" | tr -d '[:space:]')" != 8 ]; then
    [ "$made" = 1 ] && rm -f "$tmp"
    echo "WARN: could not write a temp file in $dir; the HDB sym file was not created" >&2
    return 0
  fi
  if [ ! -e "$sym" ]; then
    [ "$has_data" = 1 ] && echo "WARN: $dir holds data but has no sym file; creating an empty one (symbol columns already on disk will not decode: restore sym from a backup)" >&2
    ln "$tmp" "$sym" 2>/dev/null || true          # EEXIST: another process created it first
  fi
  if [ -f "$sym" ] && [ ! -s "$sym" ]; then
    # zero bytes, no data in the HDB: replace it, one repairer at a time
    # The lock is a file the shell itself creates with O_EXCL (noclobber), holding this caller's
    # token. Not `mkdir`: uutils coreutils (Ubuntu 25.10 and later) exits 0 when mkdir(2) fails
    # with EEXIST and the path is a directory, so two repairers both "took" a mkdir lock and the
    # second one's mv replaced a sym a writer had already extended.
    lock="$dir/sym.repair.lock\$"
    tok="${HOSTNAME:-host}.$$.$RANDOM.$RANDOM"
    seen=""; i=0
    until ( set -C; printf '%s\n' "$tok" > "$lock" ) 2>/dev/null; do
      cur=$(cat "$lock" 2>/dev/null) || cur=""    # unreadable: a directory, the lock of an earlier build
      if [ "$cur" != "$seen" ]; then seen=$cur; i=0; fi   # another holder took it: the wait starts over
      i=$((i+1))
      # held for a few milliseconds; the same one still there after 5 s was left by a killed process
      if [ "$i" -ge 50 ]; then rm -f "$lock" 2>/dev/null || rmdir "$lock" 2>/dev/null || true; seen=""; i=0; fi
      sleep 0.1
    done
    if [ -f "$sym" ] && [ ! -s "$sym" ]; then
      if mv -f "$tmp" "$sym"; then echo "WARN: $sym was empty (zero bytes); replaced with an empty symbol list" >&2; fi
    fi
    cur=$(cat "$lock" 2>/dev/null) || cur=""
    if [ "$cur" = "$tok" ]; then rm -f "$lock"; fi      # never another holder's (ours was taken over as stale)
  fi
  rm -f "$tmp"
  if [ ! -f "$sym" ] || [ ! -s "$sym" ]; then
    echo "WARN: could not create $sym (does the filesystem support hard links?); q will create it on first write, which is not safe with concurrent first writers" >&2
  fi
  return 0
}

# ── Components ────────────────────────────────────────────────────────────
# Read a field from components/<c>/component.q: lines like `.comp.requires:`a`b;`
ra_manifest_field() {
  local file="$RA_HOME/components/$1/component.q" field=$2 raw
  [ -f "$file" ] || return 1
  raw=$(sed -n "s/^\.comp\.${field}:\(.*\);[[:space:]]*\(\/.*\)*$/\1/p" "$file" | head -1)
  raw=${raw//enlist/}
  raw=${raw//\`symbol\$()/}
  raw=${raw//\`\$()/}
  echo "$raw" | tr '`' ' ' | tr -s ' '
}

# ── Component contract (ARCHITECTURE.md §5.1): core version and KDB-X module checks ──
ra_core_version() {
  [ -f "$RA_CORE/VERSION" ] || { echo "core/VERSION missing under $RA_CORE" >&2; exit 1; }
  tr -d '[:space:]' < "$RA_CORE/VERSION"
}

ra_semver_major() { echo "${1%%.*}"; }

ra_is_semver() { case $1 in [0-9]*.[0-9]*.[0-9]*) return 0 ;; *) return 1 ;; esac; }

# Module roots in the order q's `use` resolves them: every $QPATH entry, $QHOME/mod, the
# install next to the q binary (~/.kx/bin/q -> ~/.kx/mod), then the KDB-X default ~/.kx/mod
# and the legacy ~/q/mod. Each printed as <root>/kx (KX-shipped modules live under kx/).
ra_module_roots_raw() {
  local p qbin
  if [ -n "${QPATH:-}" ]; then
    echo "$QPATH" | tr ':' '\n' | while read -r p; do [ -n "$p" ] && echo "$p/kx"; done
  fi
  [ -n "${QHOME:-}" ] && echo "$QHOME/mod/kx"
  qbin=$(command -v q 2>/dev/null) && echo "$(dirname "$(dirname "$qbin")")/mod/kx"
  echo "$HOME/.kx/mod/kx"
  echo "$HOME/q/mod/kx"
}
ra_module_roots() { ra_module_roots_raw | awk '!seen[$0]++'; }

# A module is installed when its root has <name>/ (kx.ai -> ai/, kx.cuvs -> cuvs/) or a bare
# <name>.<ext> file (kx.gpu -> gpu.li64.so, a single-file module -> name.q_ / name.q).
ra_module_present() {
  local name=${1#kx.} root f
  for root in $(ra_module_roots); do
    [ -d "$root/$name" ] && return 0
    for f in "$root/$name".*; do [ -e "$f" ] && return 0; done
  done
  return 1
}

ra_check_component_contract() {
  local c=$1 core comp_core m
  core=$(ra_core_version)
  comp_core=$(ra_manifest_field "$c" core | tr -d '" ')
  if [ -z "$comp_core" ] || ! ra_is_semver "$comp_core"; then
    echo "Component $c: component.q lacks a semver .comp.core:\"x.y.z\"; (the minimum core version it needs)" >&2; exit 1
  fi
  if [ "$(ra_semver_major "$comp_core")" != "$(ra_semver_major "$core")" ]; then
    echo "Component $c requires core $comp_core (major $(ra_semver_major "$comp_core")) but this core is $core (major $(ra_semver_major "$core")): contract mismatch, refusing to start" >&2; exit 1
  fi
  [ "${RA_SKIP_MODULE_CHECK:-0}" = "1" ] && return 0
  for m in $(ra_manifest_field "$c" modules); do
    case $m in kx.*) ;; *) echo "Component $c declares module $m: only KDB-X-shipped kx.* modules may be declared in .comp.modules" >&2; exit 1 ;; esac
    if ! ra_module_present "$m"; then
      echo "Component $c needs KDB-X module $m but no ${m#kx.}/ directory or ${m#kx.}.* file exists under: $(ra_module_roots | tr '\n' ' ')" >&2
      echo "Install it under \$QHOME/mod/kx (or set RA_SKIP_MODULE_CHECK=1 on a host that will not run it)" >&2
      exit 1
    fi
  done
}

# Not every directory under components/ is a runtime component: _* are templates to copy,
# deploy is the packaging layer (Dockerfiles, Compose, Helm, Terraform). Neither can be attached.
ra_attachable_or_die() {
  case $1 in
    _*)     echo "Component $1 is not attachable: components/_* are templates to copy (CONTRIBUTING.md §2.1), not components" >&2; exit 1 ;;
    deploy) echo "Component deploy is not attachable — it is the packaging layer, not a runtime component; see components/deploy/README.md" >&2; exit 1 ;;
  esac
}

# RA_RESOLVING holds the `requires` chain being walked (space-separated, root first) so a cycle
# (a -> b -> a, or a component that requires itself) is reported instead of recursing forever.
RA_RESOLVING=""
ra_add_component() {
  local c=$1 r
  case " $RA_COMPONENTS " in *" $c "*) return 0 ;; esac
  case " $RA_RESOLVING " in
    *" $c "*) echo "Component requires cycle: $(echo "$RA_RESOLVING $c" | sed 's/ / -> /g') (fix .comp.requires in components/<name>/component.q)" >&2; exit 1 ;;
  esac
  ra_attachable_or_die "$c"
  [ -d "$RA_HOME/components/$c" ] || { echo "Unknown component: $c (no components/$c)" >&2; exit 1; }
  [ -f "$RA_HOME/components/$c/component.q" ] || { echo "Component $c has no component.q manifest" >&2; exit 1; }
  ra_check_component_contract "$c"
  RA_RESOLVING="${RA_RESOLVING:+$RA_RESOLVING }$c"
  for r in $(ra_manifest_field "$c" requires); do ra_add_component "$r"; done
  RA_RESOLVING="${RA_RESOLVING% $c}"; [ "$RA_RESOLVING" = "$c" ] && RA_RESOLVING=""
  RA_COMPONENTS="${RA_COMPONENTS:+$RA_COMPONENTS }$c"
}

# Every attachable component: a directory with a component.q manifest, skipping the template
# (_*) and the packaging layer (deploy). Plain files (README.md) are not components.
ra_all_components() {
  local c
  for c in "$RA_HOME"/components/*/; do
    c=$(basename "$c")
    case $c in _*|deploy) continue ;; esac
    [ -f "$RA_HOME/components/$c/component.q" ] && echo "$c"
  done
}

ra_resolve_components() {
  local req="${1//,/ }" c expanded=""
  RA_COMPONENTS=""
  RA_RESOLVING=""
  # "all" may stand alone or sit in the list (-c all,mcp adds nothing: mcp is already in all)
  for c in $req; do
    if [ "$c" = "all" ]; then expanded="$expanded $(ra_all_components | tr '\n' ' ')"; else expanded="$expanded $c"; fi
  done
  for c in $expanded; do ra_add_component "$c"; done
  export RA_COMPONENTS
}

# -m: a positive integer (the worker count handed to components that scale)
ra_validate_scale() {
  case $1 in
    ''|*[!0-9]*|0*) echo "Invalid -m '$1': the scale must be a positive integer (1, 2, 3 ...)" >&2; exit 1 ;;
  esac
}

# The attached components that size themselves from RA_SCALE (define comp_<n>_scales)
ra_scaling_components() {
  local c
  for c in $RA_COMPONENTS; do ra_call "$c" scales 2>/dev/null && echo "$c"; done
  return 0
}

ra_source_hooks() {
  local c
  for c in $RA_COMPONENTS; do
    # shellcheck disable=SC1090
    [ -f "$RA_HOME/components/$c/scripts/hooks.sh" ] && . "$RA_HOME/components/$c/scripts/hooks.sh"
  done
}

ra_call() {
  local c=$1 fn=$2; shift 2
  local name="comp_${c//-/_}_${fn}"
  if declare -f "$name" >/dev/null 2>&1; then "$name" "$@"; else return 1; fi
}

ra_add_ext() {
  local var="RA_EXT_$1" file=$2 cur
  eval "cur=\${$var:-}"
  export "$var=${cur:+$cur }$file"
}

# ── Launching ─────────────────────────────────────────────────────────────
core_port_of() {
  case $1 in
    TP) echo "$TICK_PORT" ;; RDB) echo "$RDB_PORT" ;; HDB) echo "$HDB_PORT" ;;
    FH) echo "$FH_PORT" ;; RTE) echo "$RTE_PORT" ;; GW) echo "$GW_PORT" ;;
    *) return 1 ;;
  esac
}

ra_port_of() {
  local c p
  core_port_of "$1" 2>/dev/null && return 0
  for c in $RA_COMPONENTS; do
    p=$(ra_call "$c" port "$1" 2>/dev/null) && [ -n "$p" ] && { echo "$p"; return 0; }
  done
  return 1
}

# Launch variables a component may override from comp_<n>_env:
#   GW_RDB_PORT, GW_HDB_PORT   the ports the GW's rdb/hdb tiers point at
#   GW_NO_REST=1               disable the GW's in-process REST listener
#   RDB_HDB_PORTS              the leader RDB's -hdbPort list (base HDB + peers)
#   RDB_ROLE                   the core RDB's -role
core_args() {
  case $1 in
    TP)  echo "$RA_CORE/src/tick.q -p $TICK_PORT -schemaDir $SCHEMA_DIR -tplogDir $TPLOG_DIR $PERSIST_FLAG" ;;
    RDB) echo "$RA_CORE/src/rdb.q -p $RDB_PORT -T $QUERY_TIMEOUT -tplogDir $TPLOG_DIR -hdbDir $HDB_DIR -schemaDir $SCHEMA_DIR -tpPort $TICK_PORT -hdbPort ${RDB_HDB_PORTS:-$HDB_PORT} -role ${RDB_ROLE:-leader} $PERSIST_FLAG" ;;
    HDB) echo "$RA_CORE/src/hdb.q -p $HDB_PORT -T $QUERY_TIMEOUT -hdbDir $HDB_DIR -schemaDir $SCHEMA_DIR" ;;
    FH)  echo "$RA_CORE/src/fh.q -p $FH_PORT -tpPort $TICK_PORT -fhDir $FH_ANALYTIC_DIR -fhTimer $FH_TIMER" ;;
    RTE) echo "$RA_CORE/src/rte.q -p $RTE_PORT -tpPort $TICK_PORT -schemaDir $SCHEMA_DIR${RTE_ENRICH_FILE:+ -enrichFile $RTE_ENRICH_FILE}" ;;
    GW)  echo "$RA_CORE/src/gw.q -p $GW_PORT -rdbPort ${GW_RDB_PORT:-$RDB_PORT} -hdbPort ${GW_HDB_PORT:-$HDB_PORT} -analyticsDir $ANALYTIC_DIR${GW_NO_REST:+ -noRest 1}" ;;
    *) return 1 ;;
  esac
}

# launch_q NAME <q script and args>: adds -s, TLS, component args and -procName; logs to startup.log
launch_q() {
  local name=$1; shift
  local c extra="" penv=""
  for c in $RA_COMPONENTS; do
    extra="$extra $(ra_call "$c" core_args "$name" 2>/dev/null)"
    penv="$penv $(ra_call "$c" core_env "$name" 2>/dev/null)"
  done
  # Per-process environment (comp_<n>_core_env): applied to this q only, never exported here
  # shellcheck disable=SC2086
  env $penv q "$@" -s "$S_FLAG" $TLS_FLAG $extra -procName "$name" < /dev/null >> "$PROCESS_LOG_DIR/startup.log" 2>&1 &
  RA_LAUNCHED_PID=$!     # the process just started, for a readiness wait that must notice its death
}

core_launch() {
  local name=$1 args
  args=$(core_args "$name") || { echo "Unknown core process: $name" >&2; return 1; }
  # shellcheck disable=SC2086
  launch_q "$name" $args
  printf '  Started %-12s [%s]\n' "$name" "$(core_port_of "$name")"
}

# ── Process discovery (scoped to this user, this checkout, this configured port) ──
ra_is_q() {
  local comm
  comm=$(ps -o comm= -p "$1" 2>/dev/null) || return 1
  [ "$(basename "$comm")" = "q" ]
}

ra_proc_pids() {
  local name=$1 port pid cmd
  port=$(ra_port_of "$name" 2>/dev/null) || port=""
  for pid in $(pgrep -u "$(id -un)" -f -- "-procName $name" 2>/dev/null); do
    ra_is_q "$pid" || continue
    cmd=$(ps -o args= -p "$pid" 2>/dev/null) || continue
    case " $cmd " in *" -procName $name "*) ;; *) continue ;; esac
    case " $cmd " in *" $RA_HOME/"*) ;; *) continue ;; esac
    if [ -n "$port" ]; then
      case " $cmd " in *" -p $port "*|*" -p rp,$port "*) ;; *) continue ;; esac
    fi
    echo "$pid"
  done
}

ra_proc_alive() { [ -n "$(ra_proc_pids "$1")" ]; }

ra_kill() {
  local name=$1 pids
  pids=$(ra_proc_pids "$name")
  if [ -n "$pids" ]; then
    # shellcheck disable=SC2086
    kill -9 $pids 2>/dev/null
    printf '  Killed %-12s [%s]\n' "$name" "$(echo $pids | tr ' ' ',')"
    sleep 0.3
    return 0
  fi
  return 1
}

# Every q process of this checkout owned by this user: "pid name" lines
ra_all_stack_pids() {
  local pid cmd name
  for pid in $(pgrep -u "$(id -un)" -f -- "-procName " 2>/dev/null); do
    ra_is_q "$pid" || continue
    cmd=$(ps -o args= -p "$pid" 2>/dev/null) || continue
    case " $cmd " in *" $RA_HOME/"*) ;; *) continue ;; esac
    name=$(printf '%s\n' "$cmd" | sed -n 's/.*-procName \([^ ]*\).*/\1/p')
    echo "$pid $name"
  done
}

ra_wait_port() {
  local port=$1 secs=${2:-30} i=0
  while [ "$i" -lt "$((secs*10))" ]; do
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then exec 3>&-; return 0; fi
    sleep 0.1; i=$((i+1))
  done
  return 1
}

# ra_wait_subscribed NAME [secs] [pid]: wait until the RDB with process name NAME is registered
# and subscribed on the tickerplant ($TICK_PORT). The RDB's connect handshake does both in one
# synchronous call on the TP, so its live row in the TP's registry (.u.RDB_CONNECTIONS) is the
# signal: from then on every message the TP publishes reaches that RDB. lib/wait-sub.q polls the
# TP for it (every 100 ms, one connection); nothing here sleeps for a guessed interval.
# Why it exists: "Started" means the fork succeeded, and an RDB subscribes some hundreds of
# milliseconds later. With a TP log that gap is replayed. Without one (REALTIME_PERSIST=0) a
# message published in the gap never reaches that RDB, so startup.sh calls this for the core RDB
# before it starts the feed, and a component that starts an RDB of its own before the feed
# (post_tp) does the same.
# Returns 0 once subscribed. Returns 1 with a warning after secs (default 30), or as soon as the
# process with the given pid is gone (pass RA_LAUNCHED_PID, read right after the launch); the
# caller carries on either way, as with every other readiness wait of the launcher.
ra_wait_subscribed() {
  local name=$1 secs=${2:-30} pid=${3:-} probe rc
  q "$RA_CORE/scripts/lib/wait-sub.q" -port "$TICK_PORT" -name "$name" -timeout "$secs" </dev/null >/dev/null 2>&1 &
  probe=$!
  while kill -0 "$probe" 2>/dev/null; do
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      kill "$probe" 2>/dev/null; wait "$probe" 2>/dev/null
      echo "  WARN: $name exited before it subscribed to the TP; see $PROCESS_LOG_DIR/startup.log" >&2
      return 1
    fi
    sleep 0.1
  done
  wait "$probe"; rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "  $name is subscribed to the TP"
    return 0
  fi
  echo "  WARN: $name did not subscribe to the TP within ${secs}s; what is published before it does never reaches it when there is no TP log" >&2
  return 1
}

# Something (ours or not) already accepts connections on PORT
ra_port_in_use() {
  if (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; then exec 3>&-; return 0; fi
  return 1
}

ra_expected_processes() {
  local c
  echo "$CORE_PROCESSES"
  for c in $RA_COMPONENTS; do ra_call "$c" processes 2>/dev/null; done
}

# The subset of NAMES that is running now (one line each: "NAME port")
ra_alive_processes() {
  local n
  for n in "$@"; do ra_proc_alive "$n" && echo "$n $(ra_port_of "$n" 2>/dev/null)"; done
  return 0
}

# Two-pass verification: wait for each to appear (slow starters bind late), settle, re-check.
# A process that dies DURING init still exists for a moment after the fork, so the first
# sighting alone is not enough.
ra_verify_processes() {
  local n i down=0
  for n in "$@"; do
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      ra_proc_alive "$n" && break
      sleep 0.5
    done
  done
  sleep 2
  for n in "$@"; do
    if ra_proc_alive "$n"; then
      printf '  [OK]   %s\n' "$n"
    else
      printf '  [DEAD] %s — check %s/startup.log\n' "$n" "$PROCESS_LOG_DIR" >&2
      down=$((down+1))
    fi
  done
  return $down
}

# ── Topology record ───────────────────────────────────────────────────────
ra_topology_file() { echo "${RA_TOPOLOGY_FILE:-$PROCESS_LOG_DIR/.topology}"; }

# Written by startup.sh only (a fresh start describes itself; it never inherits the previous
# run's counts). Components append their own KEY=value lines through comp_<n>_topology
# (query-scaling: REST_GW_COUNT); scale.sh rewrites SCALE and REST_GW_COUNT at runtime.
ra_record_topology() {
  local c
  {
    echo "COMPONENTS=$RA_COMPONENTS"
    echo "SCALE=$RA_SCALE"
    echo "SECONDARIES=$S_FLAG"
    echo "ENV_FILE=${RA_ENV_FILE:-}"
    for c in $RA_COMPONENTS; do ra_call "$c" topology 2>/dev/null; done
  } > "$(ra_topology_file)"
}

# For the scripts that act on a running stack (restart, monitor, shutdown, scale): the attached
# set, RA_SCALE and S_FLAG, plus every other KEY=value line exported as RA_TOPO_<KEY>.
ra_read_topology() {
  local f k v; f=$(ra_topology_file)
  [ -f "$f" ] || return 1
  RA_COMPONENTS=$(sed -n 's/^COMPONENTS=//p' "$f")
  RA_SCALE=$(sed -n 's/^SCALE=//p' "$f"); RA_SCALE=${RA_SCALE:-1}
  S_FLAG=$(sed -n 's/^SECONDARIES=//p' "$f"); S_FLAG=${S_FLAG:-0}
  while IFS='=' read -r k v; do
    case $k in COMPONENTS|SCALE|SECONDARIES|ENV_FILE|''|\#*|*[!A-Za-z0-9_]*) continue ;; esac
    export "RA_TOPO_$k=$v"
  done < "$f"
  export RA_COMPONENTS RA_SCALE
}

# Watchdog pause flag shared by shutdown.sh (sets), startup.sh (clears), monitor.sh (honours)
ra_pause_file() { echo "${MONITOR_PAUSE_FILE:-${MONITOR_STATE_DIR:-$PROCESS_LOG_DIR}/.monitor-paused}"; }
