#!/bin/bash
# components/deploy/docker/entrypoints/ensure-sym.sh — create the HDB sym file before a writer starts.
#
# Usage: ensure-sym.sh [HDB_DIR]        (default: $HDB_DIR, else /opt/ra/app/hdb)
#
# For container commands that start q directly instead of through run-proc.sh (the batch and
# enrich entrypoints, the Helm chart's inline `q ...` commands): run-proc.sh, startup.sh and the
# loader scripts get the same step from ra_ensure_dirs. It calls ra_ensure_sym from
# core/scripts/lib/launch.sh, which writes the 8-byte empty symbol list to a private temp file
# and hard-links it to <HDB_DIR>/sym, so any number of containers may run it at once and an
# existing non-empty sym is never touched. Without it two first writers of a fresh HDB can
# lose each other's symbols (see ra_ensure_sym in core/scripts/lib/launch.sh).
# Exit status: 0 when sym is in place or could not be created (a warning is printed and q
# creates it on first write, as before); 1 when sym is zero bytes in an HDB that holds data.
set -uo pipefail
RA_HOME="${RA_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd -P)}"
# shellcheck disable=SC1091
. "$RA_HOME/core/scripts/lib/launch.sh"
dir="${1:-${HDB_DIR:-/opt/ra/app/hdb}}"
[ -d "$dir" ] || { echo "ensure-sym: no such directory: $dir" >&2; exit 0; }
ra_ensure_sym "$dir"
