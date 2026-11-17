#!/bin/bash
# tests/live/utc-midnight-observe.sh — live check that UTC midnight is a non-event for the
# intraday writedown on a non-UTC host.
#
# The TP runs on LOCAL time (.z.D/.z.P), the feeds stamp .z.N and the writedown cutoff is
# .rdb.i.cutoff[.z.P]. Before the one-clock fix the cutoff used UTC, so on a host west of UTC
# it wrapped at UTC midnight (19:00 EST) while the TP day went on, flushing the wrong rows.
# This script starts core + intraday-writedown under the machine's own TZ, publishes steadily
# across the local time of the next UTC midnight and asserts that nothing happens there:
#   - no end of day (the TP date and the local date do not change; no EOD in the logs)
#   - the flush keeps its cadence through the event; every proclog cutoff is larger than the
#     last, and every sampled cutoff equals local time of day - FLUSH_INTV_MIN (within 3 s)
#   - IDB rows + writedown memory == the TP log of the day, exactly (no loss, no duplicate),
#     IDB rows < watermark <= memory rows, chained RDB == writedown memory
#   - rows published within a minute either side of the event reached the IDB
#   - GW `all row counts == TP log counts
# and prints PASS or FAIL (exit 0 / 1).
#
# Usage:
#   tests/live/utc-midnight-observe.sh                 # real run: start 18:50, end 19:10 local
#   tests/live/utc-midnight-observe.sh --start 18:50 --end 19:10
#   tests/live/utc-midnight-observe.sh --window 7      # dry run now: 7 min (>= 7), synthetic event at
#                                                      # the midpoint (proves the script only)
#   options: --port-base N (default 42100; uses N..N+9)  --flush-min M (default 1)
#            --work DIR (default /private/tmp/utc-midnight-<stamp>)  --keep (leave stack up)
# Run from the repository root (or anywhere: the root is found from this file). Needs q on PATH.
# The event is the local time of the next UTC midnight (computed from the real clock) unless
# --window is given. Waits (sleeps) until --start when that is in the future.
set -u
HERE=$(cd "$(dirname "$0")" && pwd -P)
ROOT=$(cd "$HERE/../.." && pwd -P)
if [ -z "${UTCM_CAFF:-}" ] && command -v caffeinate >/dev/null 2>&1; then
  UTCM_CAFF=1 exec caffeinate -i -s "$0" "$@"
fi

START=18:50; END=19:10; WINDOW=""; PB=42100; FLUSH=1; WORK=""; KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --start) START=$2; shift 2;;
    --end) END=$2; shift 2;;
    --window) WINDOW=$2; shift 2;;
    --port-base) PB=$2; shift 2;;
    --flush-min) FLUSH=$2; shift 2;;
    --work) WORK=$2; shift 2;;
    --keep) KEEP=1; shift;;
    *) echo "unknown option $1"; exit 2;;
  esac
done
WORK=${WORK:-/private/tmp/utc-midnight-$(date +%Y%m%dT%H%M%S)}
mkdir -p "$WORK/ev" || exit 2
log() { echo "[$(date '+%H:%M:%S %Z')] $*" | tee -a "$WORK/ev/run.log"; }

epoch_of() { date -j -f '%Y-%m-%d %H:%M:%S' "$(date +%Y-%m-%d) $1:00" +%s 2>/dev/null || date -d "$(date +%F) $1" +%s; }
NOW=$(date +%s)
if [ -n "$WINDOW" ]; then
  MODE=dry; T_START=$NOW; T_END=$((NOW + WINDOW*60)); T_EVENT=$((NOW + WINDOW*30))
else
  MODE=real; T_START=$(epoch_of "$START"); T_END=$(epoch_of "$END")
  T_EVENT=$(( (NOW/86400 + 1) * 86400 ))                     # next UTC midnight
  [ "$T_START" -lt "$NOW" ] && T_START=$NOW
  if [ "$T_EVENT" -le "$T_START" ] || [ "$T_EVENT" -ge "$T_END" ]; then
    log "FAIL next UTC midnight ($(date -r $T_EVENT '+%H:%M:%S %Z')) is not inside --start..--end"; exit 1
  fi
  if [ $((T_EVENT - T_START)) -lt $((2*FLUSH*60 + 60)) ] || [ $((T_END - T_EVENT)) -lt $((3*FLUSH*60)) ]; then
    log "FAIL window too tight around the event for FLUSH_INTV_MIN=$FLUSH"; exit 1
  fi
fi
if [ "$(date -r $T_START +%F)" != "$(date -r $T_END +%F)" ]; then
  log "FAIL the window crosses LOCAL midnight; this script observes UTC midnight only"; exit 1
fi
EVENT_TOD=$(date -r $T_EVENT +%H:%M:%S)
log "mode=$MODE TZ=${TZ:-(system $(date +%Z))} start=$(date -r $T_START +%T) event=$EVENT_TOD end=$(date -r $T_END +%T) work=$WORK ports=$PB..$((PB+9)) flush=${FLUSH}min"
for p in $(seq $PB $((PB+9))); do
  if nc -z 127.0.0.1 $p 2>/dev/null; then log "FAIL port $p already in use"; exit 1; fi
done

while [ "$(date +%s)" -lt "$T_START" ]; do sleep 20; done

cat > "$WORK/env" <<EOF
export TICK_PORT=$((PB+1))
export RDB_PORT=$((PB+2))
export HDB_PORT=$((PB+3))
export GW_PORT=$((PB+4))
export FH_PORT=$((PB+5))
export RTE_PORT=$((PB+6))
export IDB_PORT=$((PB+7))
export CHAINED_RDB_PORT=$((PB+8))
export TPLOG_DIR=$WORK/tplogs
export HDB_DIR=$WORK/hdb
export IDB_DIR=$WORK/idb
export PROCESS_LOG_DIR=$WORK/proclogs
export FH_TIMER=1000
export FLUSH_INTV_MIN=$FLUSH
export LOG_LEVEL=info
EOF

cat > "$WORK/obs.q" <<'EOF'
// observer: samples every 5 s (local clock), saves to $EV/samples
EV:getenv`EV; P:{"J"$getenv x};
tp:hopen P`TICK_PORT; wd:hopen P`RDB_PORT; idb:hopen P`IDB_PORT; cr:hopen P`CHAINED_RDB_PORT;
q3:"{x!count each value each x} `energy`weather`weatherHeatIndex";
S:();
poll:{[] r:`at`utc`tpD`cut`wm`parts`wd`idb`cr!(.z.P;.z.p;tp".u.d";@[wd;".rdb.i.cutoff .z.P";0Nn];@[wd;".rdb.readWatermark[]";0Nn];
          @[wd;"count key .rdb.tmp";0N];@[wd;q3;{(::)}];@[idb;q3;{(::)}];@[cr;q3;{(::)}]);
  S,::enlist r; (hsym `$EV,"/samples") set S;
  -1 " " sv (string r`at;"utc=",string r`utc;"tpD=",string r`tpD;"cut=",string r`cut;"wm=",string r`wm;"parts=",string r`parts;"wd=",-3!r`wd;"idb=",-3!r`idb);
 };
.z.ts:{@[poll;::;{-1 "poll error ",x}]};
system"t 5000";
EOF

cat > "$WORK/assert.q" <<'EOF'
// assertions after the feed is paused
EV:getenv`EV; P:{"J"$getenv x}; FL:"J"$getenv`FLUSH_INTV_MIN; EV0:"N"$getenv`EVENT_TOD; MODE:getenv`MODE;
D0:"D"$getenv`D0; T:`energy`weather`weatherHeatIndex;
R:([] name:(); ok:`boolean$(); detail:());
chk:{[n;ok;d] R,::enlist `name`ok`detail!(n;ok;-3!d); -1 ($[ok;"PASS ";"FAIL "]),n,$[ok;"";"  -> ",-3!d]};
tp:hopen P`TICK_PORT; wd:hopen P`RDB_PORT; idb:hopen P`IDB_PORT; cr:hopen P`CHAINED_RDB_PORT; gw:hopen P`GW_PORT;
acc:T!{()} each T;
upd:{[t;x] if[not t in T; :()]; x:$[98h=type x; x; flip (tp({cols x};t))!x]; acc[t]:$[count acc t; acc[t],x; x]};
-11!hsym `$getenv[`TPLOG_DIR],"/",getenv[`TPLOG_NAME],string D0;
L:acc;
norm:{[x] `time`sym xasc @[0!x;`sym;{`$string x}]};
-1 "TP log counts: ",-3!count each L;
logs:{raze read0 each hsym each `$(getenv[`PROCESS_LOG_DIR],"/"),/:string f where (f:key hsym `$getenv`PROCESS_LOG_DIR) like x};
rdblog:logs "RDB_*"; tplog:logs "TP_*";
// no end of day
chk["TP date unchanged (no end of day at UTC midnight)"; D0=tp".u.d"; tp".u.d"];
chk["local date unchanged"; D0=.z.D; .z.D];
chk["no EOD in the writedown RDB log"; not any rdblog like "*EOD*"; rdblog where rdblog like "*EOD*"];
tpf:f where (f:key hsym `$getenv`TPLOG_DIR) like getenv[`TPLOG_NAME],"*";
chk["one TP log file only (the TP never rotated)"; tpf~enlist `$getenv[`TPLOG_NAME],string D0; tpf];
$[MODE~"real"; chk["UTC date changed during the window (UTC midnight really crossed)"; not (getenv`UTC0)~string .z.d; (getenv`UTC0;.z.d)];
               -1 "NOTE dry run: UTC midnight not crossed; the event is synthetic (",string[EV0],")"];
// rows exact
I:T!{[t] idb({select from x};t)} each T; W:T!{[t] wd({select from x};t)} each T; C:T!{[t] cr({select from x};t)} each T;
wm:wd".rdb.readWatermark[]";
{[t] i:norm (cols L t)#I t; w:norm W t; l:norm L t;
   chk[string[t],": IDB + writedown memory == TP log (exact)"; (norm i,w)~l; (count i;count w;count l)];
   chk[string[t],": IDB has no duplicate (time,sym)"; (count i)=count distinct select time,sym from i; ::];
   chk[string[t],": IDB and memory disjoint"; 0=count (i`time) inter w`time; ::];
   chk[string[t],": IDB rows < watermark <= memory rows"; (all i[`time]<wm) and all w[`time]>=wm; (max i`time;wm;min w`time)];
   chk[string[t],": chained RDB == writedown memory"; (norm C t)~w; (count C t;count w)];
   eb:l where (l[`time]>=EV0-0D00:01) and l[`time]<EV0; ea:l where (l[`time]>=EV0) and l[`time]<EV0+0D00:01;
   chk[string[t],": rows within 1 min before the event reached the IDB"; (0<count eb) and all eb in i; (count eb;sum eb in i)];
   chk[string[t],": rows within 1 min after the event reached the IDB"; (0<count ea) and all ea in i; (count ea;sum ea in i)];
 } each T;
ga:gw(`.kxgw.query;`all;"{x!count each value each x} `energy`weather`weatherHeatIndex");
chk["GW `all counts == TP log counts"; (sum value ga)~count each L; (sum value ga;count each L)];
// flush cadence and cutoff continuity
fl:rdblog where rdblog like "*Intraday flush complete*";
cuts:"N"$last each "cutoff=" vs/: fl;
-1 "flush cutoffs: ",-3!cuts;
chk["proclog cutoffs strictly increasing (no wrap)"; all 0<1_deltas cuts; cuts];
chk["proclog cutoffs step by about FLUSH_INTV_MIN"; all (abs (1_deltas cuts)-FL*0D00:01)<0D00:00:05; 1_deltas cuts];
chk["at least two flushes after the event"; 2<=sum cuts>=EV0; cuts];
chk["a flush cutoff fell within FLUSH_INTV_MIN after the event"; any (cuts>=EV0) and cuts<EV0+FL*0D00:01+0D00:00:05; cuts];
S:get hsym `$EV,"/samples";
at:S@\:`at; sc:S@\:`cut; ok:where not null sc;
d:(("n"$at ok)-FL*0D00:01)-sc ok;
chk["sampled cutoff == local time of day - flush interval (3 s)"; all (abs d)<0D00:00:03; (min;max)@\:d];
chk["sampled cutoffs strictly increasing across the event"; all 0<1_deltas sc ok; ::];
chk["sampled TP date constant"; 1=count distinct S@\:`tpD; distinct S@\:`tpD];
-1 "\n-- per-minute counts (TP log vs IDB vs memory) --";
pm:{[x] select n:count i by minute:`minute$time from x};
{[t] -1 "table ",string t; show (pm L t) lj (`minute xkey select minute, idb:n from pm I t) lj `minute xkey select minute, mem:n from pm W t} each T;
-1 "RESULT pass=",string[sum R`ok]," fail=",string sum not R`ok;
(hsym `$EV,"/assert-results") set R;
exit $[all R`ok; 0; 1]
EOF

cd "$ROOT" || exit 2
set -a; . "$WORK/env"; set +a
export EV="$WORK/ev" TPLOG_NAME=${TPLOG_NAME:-tpLog} EVENT_TOD MODE
log "starting core + intraday-writedown"
./core/scripts/startup.sh -e "$WORK/env" -c intraday-writedown > "$WORK/ev/startup.out" 2>&1
RC=$?
if [ $RC -ne 0 ] || grep -q DEAD "$WORK/ev/startup.out"; then cat "$WORK/ev/startup.out"; log "FAIL startup"; ./core/scripts/shutdown.sh -e "$WORK/env" >/dev/null 2>&1; exit 1; fi
export D0=$(date +%Y.%m.%d) UTC0=$(date -u +%Y.%m.%d)
q "$WORK/obs.q" -p $((PB+9)) > "$WORK/ev/obs.out" 2>&1 < /dev/null &
OBS=$!
echo $OBS > "$WORK/obs.pid"
log "observer pid $OBS; publishing until $(date -r $T_END +%T)"
while [ "$(date +%s)" -lt "$T_END" ]; do sleep 15; done
log "pausing the feed"
printf 'h:hopen %s; h"system \\"t 0\\""; -1 "FH timer ",string h"system \\"t\\""; exit 0\n' "$FH_PORT" > "$WORK/pause.q"
q "$WORK/pause.q" -q < /dev/null
sleep 5
log "running assertions"
q "$WORK/assert.q" -q < /dev/null 2>&1 | tee "$WORK/ev/assert.out"
ARC=${PIPESTATUS[0]}
grep -q "^RESULT pass=" "$WORK/ev/assert.out" || { log "assertion script did not complete"; ARC=1; }
kill "$OBS" 2>/dev/null
cp -R "$PROCESS_LOG_DIR" "$WORK/ev/proclogs" 2>/dev/null
if [ $KEEP -eq 0 ]; then ./core/scripts/shutdown.sh -e "$WORK/env" > "$WORK/ev/shutdown.out" 2>&1; fi
if [ "$ARC" = 0 ]; then log "PASS ($MODE) evidence in $WORK/ev"; exit 0; fi
log "FAIL ($MODE) evidence in $WORK/ev"; exit 1
