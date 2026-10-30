#!/usr/bin/env bash
# components/gpu/scripts/cuvs-env.sh — run ONE command with cuVS's libraries on LD_LIBRARY_PATH.
#
# Sourced, not executed:  source components/gpu/scripts/cuvs-env.sh
#
# WHY THIS EXISTS
#   `kx.cuvs` links against libcuvs from the Miniforge/conda environment the cuVS module's own
#   install script creates, so q must have that directory on LD_LIBRARY_PATH or `use`kx.cuvs`
#   fails with "notfound: kx.cuvs".
#
#   But EXPORTING LD_LIBRARY_PATH from an env file poisons every process in the shell: conda
#   ships its own libtinfo/libncurses, which shadow the system ones, so `clear`, `top` and
#   anything else ncurses-linked break the moment the env is sourced. That is not a cuVS problem
#   to work around — it is a reason never to export the variable in the first place.
#
# THE RULE
#   The env sets CUVS_LIB_PATH — a plain DIRECTORY. It never sets LD_LIBRARY_PATH.
#   LD_LIBRARY_PATH is then injected into the environment of a SINGLE child process: by
#   cuvs_run for a one-off command, or by the launcher's per-process hook (comp_gpu_core_env,
#   via cuvs_ld_assign) for the designated HDB(s) only.
#
# USE
#   source components/gpu/scripts/cuvs-env.sh
#   cuvs_run q components/gpu/tests/vbench/bench-cagra.q -fixture ...
#   cuvs_have  -> 0 if a usable libcuvs.so was located, 1 otherwise (quiet)

# Resolve the directory holding libcuvs.so. CUVS_LIB_PATH wins; otherwise probe the usual
# Miniforge/conda locations so a standard module install needs no config.
cuvs_lib_dir() {
  local c
  if [[ -n "${CUVS_LIB_PATH:-}" ]]; then
    printf '%s\n' "$CUVS_LIB_PATH"
    return 0
  fi
  for c in "$HOME/miniforge3/lib" \
           /opt/conda/lib \
           /opt/miniforge3/lib \
           /opt/kx/cuvs-libs \
           "$HOME/.kx/mod/kx/cuvs/lib"; do
    if [[ -f "$c/libcuvs.so" ]]; then
      printf '%s\n' "$c"
      return 0
    fi
  done
  return 1
}

cuvs_have() {
  local d
  d="$(cuvs_lib_dir 2>/dev/null)" || return 1
  [[ -f "$d/libcuvs.so" ]]
}

# Run "$@" with LD_LIBRARY_PATH extended for that child only.
cuvs_run() {
  local d
  if ! d="$(cuvs_lib_dir)"; then
    cat >&2 <<'EOF'
cuvs-env: cannot locate libcuvs.so.
cuvs-env: set CUVS_LIB_PATH in your env file to the directory containing it, e.g.
cuvs-env:     export CUVS_LIB_PATH=/opt/conda/lib
cuvs-env: NOTE: set CUVS_LIB_PATH (a directory), NOT LD_LIBRARY_PATH — exporting
cuvs-env: LD_LIBRARY_PATH puts conda's libtinfo/libncurses ahead of the system
cuvs-env: ones and breaks clear/top for the whole shell.
EOF
    return 1
  fi
  if [[ ! -f "$d/libcuvs.so" ]]; then
    echo "cuvs-env: warning — no libcuvs.so under $d; loading kx.cuvs will likely fail" >&2
  fi
  env LD_LIBRARY_PATH="$d${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$@"
}

# Print a `LD_LIBRARY_PATH=...` assignment for embedding in an `env` prefix (what the launcher's
# comp_gpu_core_env hook returns). Prints nothing and still returns 0 when no libcuvs.so is
# found, so it can never abort a launch; the HDB then logs a clear q-side error and keeps
# serving hnsw0/bm25.
cuvs_ld_assign() {
  local d
  if ! d="$(cuvs_lib_dir)"; then
    echo "cuvs-env: libcuvs.so not found; set CUVS_LIB_PATH (see components/gpu/scripts/cuvs-env.sh)." >&2
    return 0
  fi
  if [ ! -f "$d/libcuvs.so" ]; then
    echo "cuvs-env: warning — no libcuvs.so under $d; the cuVS HDB will fail to load kx.cuvs" >&2
  fi
  printf 'LD_LIBRARY_PATH=%s\n' "$d${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
}
