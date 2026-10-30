#!/bin/bash
# Embed one date's content and load the vectors: content CSV -> embed_text.py -> vectors CSV +
# association map -> enrich-load.q (vectors partition + content.vectorID backfill) -> HDB refresh.
#
# Usage: ./components/dual-mode/scripts/enrich.sh -i <content.csv> -d <YYYY.MM.DD> [options]
#   -o <vectors.csv>   output (default <parent of HDB_DIR>/embeddings/content-<date>.csv, beside aiu/;
#                      never inside the checkout's samples/)
#   -e <envfile>       same file used at startup
#   -m append|overwrite
#   --fake             deterministic synthetic vectors (plumbing tests; no model)
#   --reuse-embeddings reuse the cached vectors file, regenerate only the map
#   --rebuild          full index rebuild on refresh (re-enriching an existing date, deletions)
#   --skip-reload      do not refresh the HDBs
#   any other argument is passed to embed_text.py (e.g. --group-col, --max-tokens, --devices cpu)
#
# Prerequisites: the content partition for the date is already loaded (batch-load.sh -t content),
# and a Python with sentence-transformers (DM_PYTHON, else components/dual-mode/.venv, else python3)
# unless --fake. Model weights must be cached (prestage-models.sh) when HF_HUB_OFFLINE=1.
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../core/scripts/lib/launch.sh"
ra_init
set -o pipefail

input=""; date_str=""; output=""; ENV_FILE=""; mode="append"; fake=""; reuse=""; rebuild=""; skip_reload=0; extra=()
while [ $# -gt 0 ]; do
  case "$1" in
    -i|--input) input="$2"; shift 2 ;;
    -d|--date) date_str="$2"; shift 2 ;;
    -o|--output) output="$2"; shift 2 ;;
    -e|--env) ENV_FILE="$2"; shift 2 ;;
    -m|--mode) mode="$2"; shift 2 ;;
    --fake) fake="--fake"; shift ;;
    --reuse-embeddings) reuse="--reuse-embeddings"; shift ;;
    --rebuild) rebuild="--rebuild"; shift ;;
    --skip-reload) skip_reload=1; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) extra+=("$1"); shift ;;
  esac
done
[ -n "$input" ] && [ -n "$date_str" ] || { echo "ERROR: -i and -d are required" >&2; exit 1; }
[ -f "$input" ] || { echo "ERROR: input file not found: $input" >&2; exit 1; }
echo "$date_str" | grep -qE '^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$' || { echo "ERROR: invalid date '$date_str'" >&2; exit 1; }

ra_env_compose "$ENV_FILE"
ra_read_topology || true
ra_env_compose "$ENV_FILE"
ra_source_hooks
for c in $RA_COMPONENTS; do ra_call "$c" env >/dev/null 2>&1; done
ra_ensure_dirs

DM="$RA_HOME/components/dual-mode"
PY="${DM_PYTHON:-$DM/.venv/bin/python}"; [ -x "$PY" ] || PY=python3
[ -n "$output" ] || output="$(dirname "${HDB_DIR%/}")/embeddings/content-${date_str}.csv"
mkdir -p "$(dirname "$output")"

echo "Enrichment: input=$input date=$date_str output=$output python=$PY model=$EMBED_MODEL dims=$EMBED_DIMS ${fake:+(fake) }${reuse:+(reuse) }"
echo "── 1/3 embed_text.py"
# shellcheck disable=SC2086
"$PY" "$DM/scripts/embed_text.py" --input "$input" --output "$output" --date "$date_str" $fake $reuse ${extra[@]+"${extra[@]}"} || exit $?
echo "── 2/3 enrich-load.q"
q "$DM/src/enrich-load.q" -file "$output" -date "$date_str" -mode "$mode" -procName ENRICH_LOAD </dev/null 2>&1 | tee -a "$PROCESS_LOG_DIR/enrich.log"
rc=${PIPESTATUS[0]}; [ "$rc" -eq 0 ] || { echo "enrich-load FAILED (exit $rc)" >&2; exit "$rc"; }
echo "── 3/3 refresh HDBs"
if [ "$skip_reload" -eq 1 ]; then
  echo "(skipped — --skip-reload)"
else
  # shellcheck disable=SC2086
  "$RA_HOME/components/batch-ingest/scripts/reload-hdb.sh" ${ENV_FILE:+-e "$ENV_FILE"} $rebuild || echo "(reload-hdb returned non-zero — are the HDBs running?)"
fi
echo "Enrichment complete for $date_str"
