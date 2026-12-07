#!/bin/bash
# tests/live/utc-midnight-observe.sh — live check that UTC midnight is a non-event for the
# intraday writedown on a non-UTC host.
#
# The TP runs on LOCAL time (.z.D/.z.P) and so does every day boundary of the stack. Before the
# one-clock fix (core 1.3) the writedown's flush cutoff used UTC, so on a host west of UTC it
# wrapped at UTC midnight (19:00 EST) while the TP day went on, flushing the wrong rows. Since
# core 1.5 the saver is the standalone WDB and the boundary between the idb and rdb tiers is a
# MESSAGE INDEX issued by the TP, so there is no clock in the flush at all; this script keeps
# proving the property on the real design. It starts core + intraday-writedown under the
# machine's own TZ, publishes steadily across the local time of the next UTC midnight and
# asserts that nothing happens there:
#   - no end of day: the TP date, the WDB's date, the IDB's date and the local date do not
#     change; no end-of-day line in the WDB or RDB logs; one TP log file; no closure record
#     (<HDB_DIR>/closed$/<date>) and no sealed (_end) int-partition for the day
#   - the WDB stays registered and keeps flushing at its cadence through the event: the staged
#     int-partitions <seq>_<lo>_<hi> are contiguous from message 0 (seq 0,1,2..., each lo the
#     previous hi), the watermark never moves back, and commits keep arriving after the event
#   - the tiers split the day exactly at the watermark W (.wdb.status[]): IDB rows == the rows
#     of TP-log messages 0..W-1, RDB rows == the rows of messages W.., nothing lost, nothing
#     twice (IDB + RDB == the TP log of the day, exactly)
#   - rows published within a minute either side of the event reached the IDB
#   - GW `all row counts == TP log counts
# and prints PASS or FAIL (exit 0 / 1).
#
# Usage:
#   tests/live/utc-midnight-observe.sh                 # real run: start 18:50, end 19:10 local
#   tests/live/utc-midnight-observe.sh --start 18:50 --end 19:10
#   tests/live/utc-midnight-observe.sh --window 7      # dry run now: 7 min (>= 7), synthetic event at
#                                                      # the midpoint (proves the script only)
#   tests/live/utc-midnight-observe.sh --plan          # print the schedule it would use and exit
#                                                      # (no stack); UTCM_NOW=<epoch> pretends it is then
#   options: --port-base N (default 42100; uses N..N+9)  --flush-min M (default 1)
#            --plan (print the schedule and exit)  --work DIR (default /private/tmp/utc-midnight-<stamp>)  --keep (leave stack up)
# Run from the repository root (or anywhere: the root is found from this file). Needs q on PATH.
# The event is the local time of the next UTC midnight (computed from the real clock) unless
# --window is given. Waits (sleeps) until --start when that is in the future. When the default
# window of today has already passed or ends before the next UTC midnight (say it is 20:00 local),
# the window moves to the day of that next UTC midnight, so the script can be started at any
# time of day and observes the next event.
set -u
HERE=$(cd "$(dirname "$0")" && pwd -P)
ROOT=$(cd "$HERE/../.." && pwd -P)
if [ -z "${UTCM_CAFF:-}" ] && command -v caffeinate >/dev/null 2>&1; then
  UTCM_CAFF=1 exec caffeinate -i -s "$0" "$@"
fi

START=18:50; END=19:10; WINDOW=""; PB=42100; FLUSH=1; WORK=""; KEEP=0; PLAN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --start) START=$2; shift 2;;
    --end) END=$2; shift 2;;
    --window) WINDOW=$2; shift 2;;
    --port-base) PB=$2; shift 2;;
    --flush-min) FLUSH=$2; shift 2;;
    --work) WORK=$2; shift 2;;
    --keep) KEEP=1; shift;;
    --plan) PLAN=1; shift;;
    *) echo "unknown option $1"; exit 2;;
  esac
done
WORK=${WORK:-/private/tmp/utc-midnight-$(date +%Y%m%dT%H%M%S)}
mkdir -p "$WORK/ev" || exit 2
log() { echo "[$(date '+%H:%M:%S %Z')] $*" | tee -a "$WORK/ev/run.log"; }

NOW=${UTCM_NOW:-$(date +%s)}
fmt() { date -r "$1" "$2" 2>/dev/null || date -d "@$1" "$2"; }       # BSD date -r / GNU date -d @
epoch_of() {   # local HH:MM on the day of $NOW + $2 days
  local day; day=$(fmt "$NOW" +%Y-%m-%d)
  date -j -f '%Y-%m-%d %H:%M:%S' "$day $1:00" +%s 2>/dev/null || date -d "$day $1" +%s
}
if [ -n "$WINDOW" ]; then
  MODE=dry; T_START=$NOW; T_END=$((NOW + WINDOW*60)); T_EVENT=$((NOW + WINDOW*30))
else
  MODE=real; T_START=$(epoch_of "$START"); T_END=$(epoch_of "$END")
  T_EVENT=$(( (NOW/86400 + 1) * 86400 ))                     # next UTC midnight
  # the window is today's unless the event is not inside it: then it is the event's local day
  while [ "$T_END" -le "$T_EVENT" ]; do T_START=$((T_START + 86400)); T_END=$((T_END + 86400)); done
  [ "$T_START" -lt "$NOW" ] && T_START=$NOW
  if [ "$T_EVENT" -le "$T_START" ] || [ "$T_EVENT" -ge "$T_END" ]; then
    log "FAIL next UTC midnight ($(fmt $T_EVENT '+%H:%M:%S %Z')) is not inside --start..--end"; exit 1
  fi
  if [ $((T_EVENT - T_START)) -lt $((2*FLUSH*60 + 60)) ] || [ $((T_END - T_EVENT)) -lt $((3*FLUSH*60)) ]; then
    log "FAIL window too tight around the event for FLUSH_INTV_MIN=$FLUSH"; exit 1
  fi
fi
if [ "$(fmt $T_START +%F)" != "$(fmt $T_END +%F)" ]; then
  log "FAIL the window crosses LOCAL midnight; this script observes UTC midnight only"; exit 1
fi
EVENT_TOD=$(fmt $T_EVENT +%H:%M:%S)
log "mode=$MODE TZ=${TZ:-(system $(date +%Z))} start=$(fmt $T_START +%T) event=$EVENT_TOD end=$(fmt $T_END +%T) work=$WORK ports=$PB..$((PB+9)) flush=${FLUSH}min"
[ "$PLAN" = 1 ] && { echo "PLAN mode=$MODE start=$(fmt $T_START +%F\ %T) event=$(fmt $T_EVENT +%F\ %T) end=$(fmt $T_END +%F\ %T)"; exit 0; }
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
export WDB_PORT=$((PB+8))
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
tp:hopen P`TICK_PORT; rdb:hopen P`RDB_PORT; idb:hopen P`IDB_PORT; wdb:hopen P`WDB_PORT;
q3:"{x!count each value each x} `energy`weather`weatherHeatIndex";
S:();
poll:{[] st:@[wdb;".wdb.status[]";{()!()}];
  r:`at`utc`tpD`wdbD`idbD`reg`state`wm`parts`sealed`shed`rdb`idb!(.z.P;.z.p;tp".u.d";
          $[count st;st`date;0Nd];@[idb;".idb.date";0Nd];$[count st;st`registered;0b];$[count st;st`state;`];$[count st;st`watermark;0N];
          @[wdb;"count .wdb.parts .wdb.date";0N];@[wdb;".wdb.sealed .wdb.date";0b];@[rdb;".rdb.q.shed";0N];
          @[rdb;q3;{(::)}];@[idb;q3;{(::)}]);
  S,::enlist r; (hsym `$EV,"/samples") set S;
  -1 " " sv (string r`at;"utc=",string r`utc;"tpD=",string r`tpD;"wdbD=",string r`wdbD;"idbD=",string r`idbD;"reg=",string r`reg;
             "wm=",string r`wm;"parts=",string r`parts;"shed=",string r`shed;"rdb=",(-3!r`rdb);"idb=",-3!r`idb);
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
tp:hopen P`TICK_PORT; rdb:hopen P`RDB_PORT; idb:hopen P`IDB_PORT; wdb:hopen P`WDB_PORT; gw:hopen P`GW_PORT;
// quiesce: the feed is paused; wait until no cut is in flight (the RDB's shed point is the WDB's watermark)
quiet:{[] st:wdb".wdb.status[]"; (st[`watermark]=rdb".rdb.q.shed") and (0=rdb"count .rdb.q.cuts") and (st[`state]=`idle) and null st`markSent};
k:0; while[(k<40) and not @[quiet;::;0b]; system"sleep 0.5"; k+:1];
chk["no cut in flight after the feed is paused (RDB shed point == WDB watermark)"; @[quiet;::;0b]; (wdb".wdb.status[]"; rdb".rdb.q.shed"; rdb".rdb.q.cuts")];
ST:wdb".wdb.status[]"; W:ST`watermark;
// the day's TP log by MESSAGE INDEX: every logged message counts, whatever its table
C:T!{[t] tp({cols x};t)} each T;
acc:T!{()} each T; ix:T!{`long$()} each T; N:0;
upd:{[t;x] k:N; N+:1; if[not t in T; :()];
  x:$[98h=type x; x; 0>type first x; enlist C[t]!x; flip C[t]!x];
  acc[t]:$[count acc t; acc[t],x; x]; ix[t],:count[x]#k};
-11!hsym `$getenv[`TPLOG_DIR],"/",getenv[`TPLOG_NAME],string D0;
L:acc;
norm:{[x] `time`sym xasc @[0!x;`sym;{`$string x}]};
-1 "TP log: ",string[N]," message(s), rows ",(-3!count each L),"; WDB watermark ",string W;
logs:{raze read0 each hsym each `$(getenv[`PROCESS_LOG_DIR],"/"),/:string f where (f:key hsym `$getenv`PROCESS_LOG_DIR) like x};
rdblog:logs "RDB_*"; wdblog:logs "WDB_*";
// no end of day
chk["TP date unchanged (no end of day at UTC midnight)"; D0=tp".u.d"; tp".u.d"];
chk["local date unchanged"; D0=.z.D; .z.D];
chk["WDB still on the same day, registered and idle"; (D0=ST`date) and ST[`registered] and ST[`state]=`idle; ST`date`registered`state];
chk["IDB still serving the same day"; D0=idb".idb.date"; idb".idb.date"];
eodPat:{[l] l where (l like "*End of day*") or (l like "*Running .u.end*") or l like "*EOD *"};
chk["no end of day in the WDB log"; 0=count eodPat wdblog; eodPat wdblog];
chk["no end of day in the RDB log"; 0=count eodPat rdblog; eodPat rdblog];
tpf:f where (f:key hsym `$getenv`TPLOG_DIR) like getenv[`TPLOG_NAME],"*";
chk["one TP log file only (the TP never rotated)"; tpf~enlist `$getenv[`TPLOG_NAME],string D0; tpf];
chk["no closure record for the day"; ()~key hsym `$getenv[`HDB_DIR],"/closed$/",string D0; key hsym `$getenv[`HDB_DIR],"/closed$"];
chk["no unclosed past day, nothing ahead, no failed end of day"; (0=count ST`unclosed) and (not ST`ahead) and null ST`eodFailed; ST`unclosed`ahead`eodFailed];
$[MODE~"real"; chk["UTC date changed during the window (UTC midnight really crossed)"; not (getenv`UTC0)~string .z.d; (getenv`UTC0;.z.d)];
               -1 "NOTE dry run: UTC midnight not crossed; the event is synthetic (",string[EV0],")"];
// the staged int-partitions: <seq>_<lo>_<hi>, contiguous from message 0, none sealed
PT:wdb".wdb.parts .wdb.date";
-1 "int-partitions: ",-3!PT`name;
chk["int-partitions: seq runs 0,1,2,..."; (PT`seq)~til count PT; PT`seq];
chk["int-partitions: contiguous from message 0 (each lo is the previous hi)"; (0<count PT) and (0=first PT`lo) and (1_PT`lo)~-1_PT`hi; PT`lo`hi];
chk["int-partitions: none sealed (_end), the day is open"; not any PT`end; PT`name];
chk["watermark == the largest hi, and at or below the TP log's message count"; (W=max PT`hi) and W<=N; (W;max PT`hi;N)];
chk["the names on disk are the ones the WDB reports"; (asc PT`name)~asc key hsym `$getenv[`IDB_DIR],"/stage/",string D0; key hsym `$getenv[`IDB_DIR],"/stage/",string D0];
// rows exact, split at the watermark by message index
I:T!{[t] idb({select from x};t)} each T; M:T!{[t] rdb({select from x};t)} each T;
{[t] i:norm (cols L t)#I t; m:norm (cols L t)#M t; l:norm L t;
   lo:norm L[t] where ix[t]<W; hi:norm L[t] where ix[t]>=W;
   chk[string[t],": IDB + RDB memory == TP log (exact)"; (norm i,m)~l; (count i;count m;count l)];
   chk[string[t],": IDB == the rows of messages below the watermark"; i~lo; (count i;count lo)];
   chk[string[t],": RDB == the rows of messages from the watermark on"; m~hi; (count m;count hi)];
   chk[string[t],": IDB has no duplicate (time,sym)"; (count i)=count distinct select time,sym from i; ::];
   eb:l where (l[`time]>=EV0-0D00:01) and l[`time]<EV0; ea:l where (l[`time]>=EV0) and l[`time]<EV0+0D00:01;
   chk[string[t],": rows within 1 min before the event reached the IDB"; (0<count eb) and all eb in i; (count eb;sum eb in i)];
   chk[string[t],": rows within 1 min after the event reached the IDB"; (0<count ea) and all ea in i; (count ea;sum ea in i)];
 } each T;
ga:gw(`.kxgw.query;`all;"{x!count each value each x} `energy`weather`weatherHeatIndex");
chk["GW `all counts == TP log counts"; (sum value ga)~count each L; (sum value ga;count each L)];
// flush cadence and continuity, from the samples (5 s apart)
S:get hsym `$EV,"/samples";
at:"n"$S@\:`at; pc:S@\:`parts; wm:S@\:`wm;
ok:where not null pc;
ft:(at ok) where 0<0,1_deltas pc ok;                     / sample times at which a new int-partition had appeared
-1 "flush times (sampled): ",-3!ft;
chk["a new int-partition about every FLUSH_INTV_MIN (within 15 s), no flush skipped"; (1<count ft) and all (abs (1_deltas ft)-FL*0D00:01)<0D00:00:15; 1_deltas ft];
chk["at least two flushes after the event"; 2<=sum ft>=EV0; ft];
chk["a flush landed within FLUSH_INTV_MIN after the event"; any (ft>=EV0) and ft<EV0+(FL*0D00:01)+0D00:00:15; ft];
chk["the int-partition count never dropped (the staging was never rolled or reset)"; all 0<=1_deltas pc ok; pc ok];
chk["the watermark never moved back across the event"; all 0<=1_deltas wm where not null wm; ::];
chk["sampled: never sealed"; not any S@\:`sealed; ::];
chk["sampled TP date constant"; (enlist D0)~distinct S@\:`tpD; distinct S@\:`tpD];
chk["sampled WDB date constant"; (enlist D0)~distinct S@\:`wdbD; distinct S@\:`wdbD];
chk["sampled IDB date constant"; (enlist D0)~distinct S@\:`idbD; distinct S@\:`idbD];
chk["sampled: the WDB registered at every sample"; all S@\:`reg; sum not S@\:`reg];
-1 "\n-- per-minute counts (TP log vs IDB vs RDB memory) --";
pm:{[x] select n:count i by minute:`minute$time from x};
{[t] -1 "table ",string t; show (pm L t) lj (`minute xkey select minute, idb:n from pm I t) lj `minute xkey select minute, mem:n from pm M t} each T;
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
log "observer pid $OBS; publishing until $(fmt $T_END +%T)"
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
