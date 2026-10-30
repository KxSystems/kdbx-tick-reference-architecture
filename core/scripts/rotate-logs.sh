#!/usr/bin/env bash
# Delete old process logs and tickerplant logs.
#
# Usage: ./core/scripts/rotate-logs.sh [-e envfile] [--keep-days N] [--tp-keep-days N] [--clear-startup]
#   --keep-days N      days of proclog files to keep (default 7; by file mtime)
#   --tp-keep-days N   days of tplog files to keep (default 7; by the date in the file name)
#   --clear-startup    also truncate startup.log (skipped by default)
#
# Keep TP logs until the corresponding data is persisted and backed up. Works with BSD and GNU
# date.
set -euo pipefail
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/launch.sh"
ra_init

ENV_FILE=""
KEEP_DAYS=7
TP_KEEP_DAYS=7
CLEAR_STARTUP=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -e)              ENV_FILE="$2";     shift 2 ;;
    --keep-days)     KEEP_DAYS="$2";    shift 2 ;;
    --tp-keep-days)  TP_KEEP_DAYS="$2"; shift 2 ;;
    --clear-startup) CLEAR_STARTUP=1;   shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done
ra_env_compose "$ENV_FILE"

# Cutoff date as YYYY.MM.DD, portable across BSD and GNU date
days_ago() {
  if date -v-1d +%Y >/dev/null 2>&1; then date -v-"$1"d +%Y.%m.%d; else date -d "-$1 days" +%Y.%m.%d; fi
}

cleanup_proclogs() {
  local dir=$1 keep=$2 count=0 f
  [[ -d "$dir" ]] || { echo "Proclog dir not found: $dir"; return 0; }
  while IFS= read -r -d '' f; do rm "$f"; count=$((count+1)); done \
    < <(find "$dir" -maxdepth 1 -name "*.log" ! -name "startup.log" -mtime +"$keep" -print0)
  echo "Deleted $count proclog file(s) older than ${keep} days"
}

cleanup_tplogs() {
  local dir=$1 keep=$2 count=0 cutoff prefix f base date_part
  [[ -d "$dir" ]] || { echo "TPlog dir not found: $dir"; return 0; }
  cutoff=$(days_ago "$keep")
  prefix="${TPLOG_NAME:-tpLog}"
  for f in "$dir"/"$prefix"*; do
    [[ -f "$f" ]] || continue
    base="${f##*/}"; date_part="${base#$prefix}"
    [[ "$date_part" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$ ]] || continue
    if [[ "$date_part" < "$cutoff" ]]; then rm "$f"; count=$((count+1)); fi
  done
  echo "Deleted $count tplog file(s) older than ${keep} days (before $cutoff)"
}

cleanup_proclogs "$PROCESS_LOG_DIR" "$KEEP_DAYS"
cleanup_tplogs "$TPLOG_DIR" "$TP_KEEP_DAYS"
if (( CLEAR_STARTUP )) && [[ -f "$PROCESS_LOG_DIR/startup.log" ]]; then
  : > "$PROCESS_LOG_DIR/startup.log"; echo "Cleared $PROCESS_LOG_DIR/startup.log"
fi
