# tests/ci/setup.sh — prepare a CI job that needs KDB-X. SOURCED by before_script, from the
# repository root:
#
#   . tests/ci/setup.sh                        licence, q on PATH, the core's modules, a private
#                                              TMPDIR
#   CI_SETUP="python";     . tests/ci/setup.sh + a Python with the dual-mode requirements and pykx,
#                                              the embedding model cached, kx.ai present; exports
#                                              DM_PYTHON
#   CI_SETUP="python mcp"; . tests/ci/setup.sh + uv present and the MCP server venv synced
#
# The extras are named in the variable CI_SETUP (space separated), not in arguments: POSIX sh
# does not pass arguments to a sourced file (dash drops them without an error), so a variable is
# the only form that behaves the same under bash and sh. The file uses no bash-only syntax.
#
# Everything it creates is private to the job or lives in the runner's CI cache:
#   $CI_RESULTS/.tmpdir   names the job's TMPDIR (every harness puts its disposable stack there;
#                         tests/ci/cleanup.sh stops what is left in it and removes it)
#   $TMPDIR/lic/kc.lic    the licence, when KDB_LICENSE_B64 is set and QLIC is not
#   $TICKX_CI_CACHE       (default ~/.cache/tickx-ci) the Python venv, keyed by the requirements
#
# Variables read: CI_SETUP, KDB_LICENSE_B64 (base64 of kc.lic; a plain or a file-type CI variable), QLIC,
# DM_PYTHON (a ready interpreter: skips the venv build), TICKX_CI_CACHE, MCP_UV.
# A failure prints one line saying what the runner lacks and returns non-zero, which fails the job.

ci_say()  { printf 'ci-setup: %s\n' "$*"; }
ci_fail() { printf 'ci-setup: ERROR: %s\n' "$*" >&2; return 1; }

ci_setup_base() {
  CI_RESULTS="${CI_RESULTS:-${CI_PROJECT_DIR:-$PWD}/ci-results}"
  export CI_RESULTS
  mkdir -p "$CI_RESULTS" || return 1

  # A private temp directory: tempfile.mkdtemp and the suites' mktemp calls honour TMPDIR, so
  # every stack this job starts lives under it and cleanup.sh can find exactly those.
  ci_tmp=$(mktemp -d "${TMPDIR:-/tmp}/tickx-ci-XXXXXX") || return 1
  ci_tmp=$(cd "$ci_tmp" && pwd -P)
  printf '%s\n' "$ci_tmp" > "$CI_RESULTS/.tmpdir"
  export TMPDIR="$ci_tmp"

  # Licence. A runner with kc.lic installed (in $QHOME, ~/.kx or $QLIC) sets nothing. Otherwise
  # KDB_LICENSE_B64 is decoded into $QLIC when that is set, else into the job's temp directory,
  # so a licence already on the host is never overwritten.
  if [ -n "${KDB_LICENSE_B64:-}" ]; then
    if [ -z "${QLIC:-}" ]; then QLIC="$ci_tmp/lic"; export QLIC; fi
    mkdir -p "$QLIC" || return 1
    if [ -f "$KDB_LICENSE_B64" ]; then
      base64 -d < "$KDB_LICENSE_B64" > "$QLIC/kc.lic"
    else
      printf '%s' "$KDB_LICENSE_B64" | base64 -d > "$QLIC/kc.lic"
    fi || { ci_fail "KDB_LICENSE_B64 is not valid base64"; return 1; }
    ci_say "licence written to $QLIC/kc.lic"
  fi

  command -v q >/dev/null 2>&1 || { ci_fail "q is not on PATH of this runner"; return 1; }
  command -v python3 >/dev/null 2>&1 || { ci_fail "python3 is not on PATH of this runner"; return 1; }
  command -v curl >/dev/null 2>&1 || { ci_fail "curl is not on PATH of this runner"; return 1; }
  ci_probe_modules kx.log kx.printf kx.rest || return 1
}

# Start q once: proves the licence, prints the version, and loads each named module.
ci_probe_modules() {
  ci_mods=""
  for m in "$@"; do ci_mods="$ci_mods\`$m"; done
  [ $# -eq 1 ] && ci_mods="enlist $ci_mods"
  printf '%s\n' \
    '-1 "ci-setup: q ",string[.z.K]," ",string[.z.k]," ",string .z.o;' \
    "{@[{use x};x;{[m;e] -2 \"ci-setup: ERROR: module \",string[m],\" does not load: \",e; exit 3}[x]]} each $ci_mods;" \
    'exit 0' | q -q \
    || { ci_fail "q did not start or a module is missing (licence? modules under \$QHOME/mod/kx?)"; return 1; }
  ci_say "modules ok: $*"
}

# A Python with sentence-transformers, transformers, pypdf and pykx, plus the cached model.
ci_py_ok() { "$1" -c 'import sentence_transformers, transformers, pypdf, pykx' >/dev/null 2>&1; }

ci_setup_python() {
  ci_probe_modules kx.ai || return 1
  ci_model="sentence-transformers/all-MiniLM-L6-v2"   # the model every harness pins (EMBED_MODEL)
  ci_req="components/dual-mode/requirements.txt"
  if [ -n "${DM_PYTHON:-}" ]; then
    ci_py_ok "$DM_PYTHON" || { ci_fail "DM_PYTHON=$DM_PYTHON lacks sentence-transformers, transformers, pypdf or pykx"; return 1; }
    ci_say "using DM_PYTHON=$DM_PYTHON"
  else
    # Built once per requirements file and Python version, outside the checkout so the
    # runner's git clean does not remove it. Stack jobs share a resource_group, so two jobs
    # never build it at the same time.
    ci_cache="${TICKX_CI_CACHE:-$HOME/.cache/tickx-ci}"
    ci_key=$( { cat "$ci_req"; python3 -V; } | cksum | cut -d' ' -f1)
    ci_venv="$ci_cache/dual-mode-venv-$ci_key"
    if ! { [ -x "$ci_venv/bin/python" ] && ci_py_ok "$ci_venv/bin/python"; }; then
      ci_say "building the Python venv $ci_venv (first run on this runner; needs the package index)"
      mkdir -p "$ci_cache" && python3 -m venv "$ci_venv" \
        && "$ci_venv/bin/pip" install --quiet --upgrade pip \
        && "$ci_venv/bin/pip" install --quiet -r "$ci_req" pykx \
        || { ci_fail "could not build the Python venv"; return 1; }
      ci_py_ok "$ci_venv/bin/python" || { ci_fail "the venv built but its imports fail"; return 1; }
    fi
    DM_PYTHON="$ci_venv/bin/python"; export DM_PYTHON
    ci_say "using venv $ci_venv"
  fi
  # The harnesses run offline (HF_HUB_OFFLINE=1), so the model must already be in the cache.
  if HF_HUB_OFFLINE=1 "$DM_PYTHON" -c 'import sys; from huggingface_hub import snapshot_download; snapshot_download(sys.argv[1])' "$ci_model" >/dev/null 2>&1; then
    ci_say "embedding model cached: $ci_model"
  else
    ci_say "pre-staging $ci_model (first run on this runner; needs the model hub)"
    ./components/dual-mode/scripts/prestage-models.sh "$ci_model" || { ci_fail "could not cache the embedding model"; return 1; }
  fi
}

# The MCP server venv. mcp.sh would create it at first start, but a cold `uv sync` can outlast
# the harness's startup budget, so it is synced here; uv's own cache makes later jobs quick.
ci_setup_mcp() {
  ci_uv="${MCP_UV:-uv}"
  command -v "$ci_uv" >/dev/null 2>&1 || { ci_fail "uv is not on PATH of this runner (or set MCP_UV)"; return 1; }
  ( cd components/mcp/kdb-x-mcp-server && "$ci_uv" sync --frozen --no-dev --quiet ) \
    || { ci_fail "uv sync failed in components/mcp/kdb-x-mcp-server"; return 1; }
  ci_say "MCP server venv synced"
}

ci_setup_base || return 1
# $(...) rather than a bare $CI_SETUP so the list is split in every shell (zsh does not split a
# plain parameter expansion).
for ci_arg in $(printf '%s\n' "${CI_SETUP:-}"); do
  case "$ci_arg" in
    python) ci_setup_python || return 1 ;;
    mcp)    ci_setup_mcp || return 1 ;;
    *)      ci_fail "unknown CI_SETUP entry: $ci_arg (known: python, mcp)"; return 1 ;;
  esac
done
ci_say "setup complete: base${CI_SETUP:+ $CI_SETUP}"
