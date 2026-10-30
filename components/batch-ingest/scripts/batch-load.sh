#!/bin/bash
# Load a delimited file into the HDB as a date-partitioned splayed table, then refresh every
# running HDB of this stack so the new partition is queryable without a restart.
#
# Usage: ./components/batch-ingest/scripts/batch-load.sh -f <file> -t <table> -d <date> [options]
#   -f  file path                      -t  target table (a catalog partitioned table)
#   -d  partition date (YYYY.MM.DD)    -D  delimiter (default: comma)
#   -s  constant sym when the source has no sym column
#   -y  derive sym from an already-mapped column (takes priority over -s)
#   -C  column mapping "SrcCol:tgtCol,SrcCol2:tgtCol2"
#   -m  append (default) | overwrite   -e  env file (same one used at startup)
#   -E  epoch unit for timestamp columns given as numbers: s|ms|us|ns (default: detect)
#   --skip-reload  skip the post-load HDB refresh (bulk loaders refresh once at the end)
#
# Examples:
#   ./components/batch-ingest/scripts/batch-load.sh -f samples/data/structured/KwhConsumptionBlower78_1.csv \
#       -t energy -d 2022.01.01 -C "TxnTime:timeWindow,Consumption:consumption" -s BLOWER78_1
#   ./components/batch-ingest/scripts/batch-load.sh -f readings.csv -t energy -d 2026.04.17 -m overwrite
#
# Components that own nested-list columns register loader cell parsers through RA_EXT_BATCH
# (their env hook does this when the stack was started with them attached).
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../core/scripts/lib/launch.sh"
ra_init

file=""; table=""; date=""; delimiter=","; sym_val=""; sym_col=""; col_map=""; mode="append"; epoch=""
ENV_FILE=""; skip_reload=0
args=()
for a in "$@"; do
  case "$a" in --skip-reload) skip_reload=1 ;; *) args+=("$a") ;; esac
done
set -- ${args[@]+"${args[@]}"}
while getopts 'f:t:d:D:s:y:C:e:m:E:h' flag; do
  case "${flag}" in
    f) file="${OPTARG}" ;; t) table="${OPTARG}" ;; d) date="${OPTARG}" ;; D) delimiter="${OPTARG}" ;;
    s) sym_val="${OPTARG}" ;; y) sym_col="${OPTARG}" ;; C) col_map="${OPTARG}" ;; e) ENV_FILE="${OPTARG}" ;;
    m) mode="${OPTARG}" ;; E) epoch="${OPTARG}" ;;
    h) sed -n '2,20p' "$0"; exit 0 ;;
    *) sed -n '2,20p' "$0"; exit 1 ;;
  esac
done

[ -n "$file" ] && [ -n "$table" ] && [ -n "$date" ] || { echo "ERROR: -f, -t and -d are required" >&2; sed -n '5,13p' "$0" >&2; exit 1; }
[ -f "$file" ] || { echo "ERROR: file not found: $file" >&2; exit 1; }
echo "$date" | grep -qE '^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$' || { echo "ERROR: invalid date '$date' — use YYYY.MM.DD" >&2; exit 1; }
[ "$mode" = append ] || [ "$mode" = overwrite ] || { echo "ERROR: -m must be append or overwrite" >&2; exit 1; }
file="$(cd "$(dirname "$file")" && pwd)/$(basename "$file")"

ra_env_compose "$ENV_FILE"
ra_read_topology || true
ra_env_compose "$ENV_FILE"
ra_source_hooks
for c in $RA_COMPONENTS; do ra_call "$c" env >/dev/null 2>&1; done
ra_ensure_dirs

q_args=(-file "$file" -table "$table" -date "$date" -delimiter "$delimiter" -hdbDir "$HDB_DIR" -schemaDir "$SCHEMA_DIR" -mode "$mode" -procName BATCH)
[ -n "$sym_val" ] && q_args+=(-sym "$sym_val")
[ -n "$sym_col" ] && q_args+=(-symCol "$sym_col")
[ -n "$col_map" ] && q_args+=(-colMap "$col_map")
[ -n "$epoch" ] && q_args+=(-epochUnit "$epoch")

echo "Batch load: table=$table date=$date mode=$mode file=$file"
q "$RA_HOME/components/batch-ingest/src/batch.q" "${q_args[@]}" < /dev/null 2>&1 | tee -a "$PROCESS_LOG_DIR/batch.log"
rc=${PIPESTATUS[0]}
if [ "$rc" -ne 0 ]; then echo "Batch load FAILED (exit $rc)" >&2; exit "$rc"; fi
if [ "$skip_reload" -eq 1 ]; then
  echo "Batch load succeeded. Skipping HDB refresh (--skip-reload)."
else
  echo "Batch load succeeded. Refreshing HDBs..."
  "$RA_HOME/components/batch-ingest/scripts/reload-hdb.sh" ${ENV_FILE:+-e "$ENV_FILE"}
fi
