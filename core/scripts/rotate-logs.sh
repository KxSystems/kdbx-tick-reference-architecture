#!/usr/bin/env bash
# Delete old process logs and tickerplant logs.
#
# Usage: ./core/scripts/rotate-logs.sh [-e envfile] [--keep-days N] [--tp-keep-days N] [--clear-startup] [--force]
#   --keep-days N      days of proclog files to keep (default 7; by file mtime)
#   --tp-keep-days N   days of tplog files to keep (default 7; by the date in the file name)
#   --clear-startup    also truncate startup.log (skipped by default)
#   --force            delete tplogs by date alone, without the closure-record guard below
#
# A tplog is the only source a day can be rebuilt from until that day is saved. Once the HDB
# carries closure records ($HDB_DIR/closed$/<date>, written by the saver as the last step of an
# end of day: core 1.5), a tplog older than the cutoff is deleted only when its date's record
# says complete=1; the others are kept and listed with a warning (a day that was never closed,
# or was closed partial, still needs its log). --force restores deletion by date alone. On an
# HDB without the closed$ directory (a stack that has not run 1.5 yet) the date alone decides,
# as before. Keep TP logs until the corresponding data is persisted and backed up. Works with
# BSD and GNU date.
set -euo pipefail
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/launch.sh"
ra_init

ENV_FILE=""
KEEP_DAYS=7
TP_KEEP_DAYS=7
CLEAR_STARTUP=0
FORCE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -e)              ENV_FILE="$2";     shift 2 ;;
    --keep-days)     KEEP_DAYS="$2";    shift 2 ;;
    --tp-keep-days)  TP_KEEP_DAYS="$2"; shift 2 ;;
    --clear-startup) CLEAR_STARTUP=1;   shift ;;
    --force)         FORCE=1;           shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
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

# Is the day saved complete? True when its closure record carries the line complete=1.
day_closed_complete() {
  local rec="$HDB_DIR/closed\$/$1"
  [[ -f "$rec" ]] && grep -q '^complete=1$' "$rec"
}

cleanup_tplogs() {
  local dir=$1 keep=$2 count=0 kept="" guard=0 cutoff prefix f base date_part
  [[ -d "$dir" ]] || { echo "TPlog dir not found: $dir"; return 0; }
  cutoff=$(days_ago "$keep")
  prefix="${TPLOG_NAME:-tpLog}"
  # the guard applies once the HDB carries closure records, unless --force
  if (( ! FORCE )) && [[ -n "${HDB_DIR:-}" && -d "$HDB_DIR/closed\$" ]]; then guard=1; fi
  for f in "$dir"/"$prefix"*; do
    [[ -f "$f" ]] || continue
    base="${f##*/}"; date_part="${base#$prefix}"
    [[ "$date_part" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$ ]] || continue
    if [[ "$date_part" < "$cutoff" ]]; then
      if (( guard )) && ! day_closed_complete "$date_part"; then kept="$kept $date_part"; continue; fi
      rm "$f"; count=$((count+1))
    fi
  done
  echo "Deleted $count tplog file(s) older than ${keep} days (before $cutoff)"
  if [[ -n "$kept" ]]; then
    echo "WARN: kept $(echo $kept | wc -w | tr -d ' ') tplog file(s) older than ${keep} days whose day has no complete closure record in $HDB_DIR/closed\$ (not saved, or saved partial):$kept" >&2
    echo "WARN: the saver closes such a day from its tplog when it recovers it; --force deletes them by date alone" >&2
  fi
}

cleanup_proclogs "$PROCESS_LOG_DIR" "$KEEP_DAYS"
cleanup_tplogs "$TPLOG_DIR" "$TP_KEEP_DAYS"
if (( CLEAR_STARTUP )) && [[ -f "$PROCESS_LOG_DIR/startup.log" ]]; then
  : > "$PROCESS_LOG_DIR/startup.log"; echo "Cleared $PROCESS_LOG_DIR/startup.log"
fi
