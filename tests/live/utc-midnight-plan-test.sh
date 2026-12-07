#!/bin/bash
# tests/live/utc-midnight-plan-test.sh: checks the SCHEDULE logic of utc-midnight-observe.sh without
# starting a stack (it runs the script with --plan and a pretended clock, UTCM_NOW). In particular
# it proves the script no longer refuses when it is started after the default 18:50-19:10 window of
# the day (the window moves to the day of the next UTC midnight). Needs python3 for the epochs.
# Usage: tests/live/utc-midnight-plan-test.sh   (exit 0 = all pass)
HERE=$(cd "$(dirname "$0")" && pwd -P)
S="$HERE/utc-midnight-observe.sh"
WK=$(mktemp -d "${TMPDIR:-/tmp}/utcm-plan.XXXXXX") || exit 2
export TZ=America/New_York UTCM_CAFF=1      # December: EST, UTC midnight is 19:00 local
FAIL=0
ep() { python3 -c "import datetime as d,sys;print(int(d.datetime.fromisoformat(sys.argv[1]).timestamp()))" "$1"; }
check() {   # name, local clock, expected exit, expected substring, extra args...
  local name=$1 at=$2 rc=$3 want=$4; shift 4
  local out got
  out=$(UTCM_NOW=$(ep "$at-05:00") bash "$S" --plan --work "$WK/w" "$@" 2>&1); got=$?
  if [ "$got" = "$rc" ] && printf '%s' "$out" | grep -qF -- "$want"; then echo "PASS $name"
  else echo "FAIL $name: exit $got (want $rc), want '$want' in:"; printf '%s\n' "$out" | sed 's/^/    /'; FAIL=1; fi
}
check "16:30 -> window today"                "2026-12-03T16:30:00" 0 "event=2026-12-03 19:00:00 end=2026-12-03 19:10:00"
check "10:00 -> window today"                "2026-12-03T10:00:00" 0 "event=2026-12-03 19:00:00 end=2026-12-03 19:10:00"
check "19:05 (window half over) -> tomorrow" "2026-12-03T19:05:00" 0 "event=2026-12-04 19:00:00 end=2026-12-04 19:10:00"
check "20:00 (after the window) -> tomorrow" "2026-12-03T20:00:00" 0 "event=2026-12-04 19:00:00 end=2026-12-04 19:10:00"
check "23:50 -> tomorrow"                    "2026-12-03T23:50:00" 0 "event=2026-12-04 19:00:00 end=2026-12-04 19:10:00"
check "18:59 -> too tight, refused"          "2026-12-03T18:59:00" 1 "window too tight"
check "event outside a custom window"        "2026-12-03T16:30:00" 1 "not inside" --start 12:00 --end 13:00
check "dry run"                              "2026-12-03T16:30:00" 0 "PLAN mode=dry" --window 7
rm -rf "$WK"
[ $FAIL = 0 ] && echo "ALL PASS" || echo "FAILED"
exit $FAIL
