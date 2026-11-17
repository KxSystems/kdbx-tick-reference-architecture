// core/tests/fixtures/sub-fixture-test.q — the shared subscriber helper against a live stack
//
// Starts the fixture subscriber (sub-fixture.q) beside a running core stack and proves, with
// the RDB as the reference, that a process on core/utils/sub.q never loses or doubles a row:
//   - after the first connect it holds the RDB's exact per-sym counts (the day's log was
//     replayed up to the message count captured at subscribe time, then live rows followed);
//   - killed mid-stream and restarted, it holds them again (replayed = the RDB's total);
//   - after restart.sh TP it reconnects within the fast cadence, replays and matches again;
//   - a forced .u.endofday[] runs its onEnd, and the next replay uses the new log;
//   - on a -noPersist stack (REALTIME_PERSIST=0) the status says replay=skipped, no tplog,
//     and the subscriber is live-only through the same restarts.
// Run through the core harness, which allocates SUB_PORT:
//   python3 core/tests/run_e2e.py --suite core/tests/fixtures/sub-fixture-test.q --port SUB_PORT
//   python3 core/tests/run_e2e.py --suite core/tests/fixtures/sub-fixture-test.q --port SUB_PORT --env REALTIME_PERSIST=0
//   both:  python3 core/tests/run_sub_e2e.py
//
// Usage (the harness supplies these): q core/tests/fixtures/sub-fixture-test.q -gwPort N -tpPort N -fhPort N -procName e2e -envFile F

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort];
TP_PORT:"I"$first CLI_ARGS[`tpPort];
FH_PORT:"I"$first CLI_ARGS[`fhPort];
SUB_PORT:"I"$getenv`SUB_PORT;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
if[null SUB_PORT; -2 "SUB_PORT is not set: run through the harness with --port SUB_PORT"; exit 1];

.t.pass:0; .t.fail:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok;
        [.log.info["[PASS] ",name];  .t.pass+:1; -1 "PASS ",name];
        [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]
    ];
 };
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};
.t.q:{[target;query] gwh (`.kxgw.query; target; query)};
.t.freeze:{[] fhh "system\"t 0\";if[not null TP_H;neg[TP_H][];TP_H \"::\"]"; system "sleep 1.5"};   / drain FH -> TP -> RTE -> TP -> subscribers
.t.flow:{[] fhh "system\"t 1000\""};
TABLES:`energy`weather`weatherHeatIndex;
// per-sym counts on the RDB, keyed by table, keys sorted so two dictionaries compare with ~
.t.sorted:{[d] (asc key d)#d};
.t.rdbCounts:{[] TABLES!{.t.sorted .t.q[`rdb; "exec count i by sym from ",string x]} each TABLES};
.t.fixCounts:{[] .t.sorted each sh ".fix.counts[]"};
.t.rdbTotal:{[] sum {.t.q[`rdb; "count ",string x]} each TABLES};

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW on port ",string GW_PORT]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP on port ",string TP_PORT]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH on port ",string FH_PORT]; exit 1}];
noPersist:1b~tph "NO_PERSIST";
.log.info["Connected — GW[",string[GW_PORT],"] TP[",string[TP_PORT],"] FH[",string[FH_PORT],"] fixture port [",string[SUB_PORT],"]",$[noPersist;" (-noPersist stack)";""]];

// ── the fixture process: started, killed and restarted by this test, by its own pid ─────
FIXPID:0N; sh:0Ni;
fixture:.ra.home,"/core/tests/fixtures/sub-fixture.q";
.t.startFixture:{[]
    cmd:"env RA_HOME=",.ra.home," q ",fixture," -p ",string[SUB_PORT]," -tpPort ",string[TP_PORT],
        " -schemaDir ",.ra.home,"/samples/schemas -procName SUBFIX < /dev/null > /dev/null 2>&1 & echo $!";
    FIXPID::"J"$first system cmd;
    ok:.t.waitFor[{sh::@[hopen; `$"::",string SUB_PORT; {0Ni}]; not null sh}; 20];
    if[ok; ok:.t.waitFor[{`live=sh ".sub.subs[`tp;`state]"}; 20]];
    ok
 };
.t.killFixture:{[] if[not null sh; @[hclose; sh; ::]; sh::0Ni]; if[not null FIXPID; system "kill -9 ",string[FIXPID]," 2>/dev/null"; FIXPID::0N]; system "sleep 0.5"};
.z.exit:{[x] if[not null FIXPID; system "kill -9 ",string[FIXPID]," 2>/dev/null"]};
status:{[] sh ".sub.status[]`tp"};

// ── Phase 1: first connect replays the day, then live rows follow ────────
.t.section "Phase 1: the fixture connects after the stack has data",$[noPersist;" (-noPersist: live only)";""];
.t.flow[];
.t.check["the RDB has rows in every streaming table (the feed runs)"; {x}; .t.waitFor[{all 0<value TABLES!{.t.q[`rdb; "count ",string x]} each TABLES}; 30]];
.t.check["the fixture subscriber starts and goes live within 20 s"; {x}; .t.startFixture[]];
.t.freeze[];
st:status[];
.t.check["status: state live, replay mode log"; {(x[`state]~`live) and x[`replayMode]~`log}; st];
$[noPersist;
    [.t.check["-noPersist: replay skipped with the reason no tplog"; {(x[`replayStatus]~`skipped) and x[`replayReason]~"no tplog"}; st];
     .t.check["-noPersist: no log name recorded, nothing replayed"; {(x[`tplog]~`) and 0=x`replayed}; st];
     .t.check["-noPersist: live rows reach the fixture after the connect"; {x}; .t.waitFor[{.t.flow[]; 0<sh "count energy"}; 20]];
     .t.freeze[];
     .t.check["-noPersist: the fixture never holds more than the RDB (no phantom rows)"; {all x}; {(sh "count ",string x)<=.t.q[`rdb; "count ",string x]} each TABLES]];
    [.t.check["status: the day's log was replayed (rows > 0, status done)"; {(x[`replayStatus]~`done) and 0<x`replayed}; st];
     .t.check["status records the TP's current log"; {x~tph ".u.L"}; st`tplog];
     .t.check["per-sym counts equal the RDB's for every table (replay + live, no gap, no duplicate)"; {x~.t.rdbCounts[]}; .t.fixCounts[]];
     .t.check[".sub.h gives the live handle"; {not null x}; sh ".sub.h`tp"]]];
.t.check["msgs counted, lastMsg stamped"; {(0<x`msgs) and not null x`lastMsg}; status[]];
.t.check["the TP has the fixture on every table it asked for"; {all x}; {0<tph "count .u.w`",string x} each TABLES];

// ── Phase 2: kill the subscriber mid-stream and restart it ───────────────
.t.section "Phase 2: kill the subscriber mid-stream, restart: nothing missed, nothing doubled";
.t.flow[]; system "sleep 2.5";
.t.killFixture[];
system "sleep 2";                                         / rows published while it is down
.t.check["the restarted fixture goes live"; {x}; .t.startFixture[]];
.t.freeze[];
st:status[];
$[noPersist;
    .t.check["-noPersist: the restart is live-only again (replay skipped, no tplog)"; {(x[`replayStatus]~`skipped) and x[`replayReason]~"no tplog"}; st];
    [.t.check["the restart replayed the whole log: replayed rows = the RDB's total"; {x~.t.rdbTotal[]}; st`replayed];
     .t.check["per-sym counts equal the RDB's again"; {x~.t.rdbCounts[]}; .t.fixCounts[]]]];
.t.check["a fresh process: reconnects 0, one connect"; {(0=x`reconnects) and 1=sh ".fix.connects"}; st];

// ── Phase 3: kill the TP and restart it ──────────────────────────────────
.t.section "Phase 3: restart.sh TP: the fixture reconnects within the cadence and matches";
.t.flow[]; system "sleep 1.5";
hclose tph;
system .ra.core,"/scripts/restart.sh TP",envArg;
t0:.z.p; tph:0Ni;
.t.check["TP is back after restart.sh TP"; {x}; .t.waitFor[{tph::hopen `$"::",string TP_PORT; 1b}; 15]];
.t.check["the fixture noticed the loss and reconnected within 20 s (fast cadence, not the 60 s tick)"; {x};
    .t.waitFor[{st:status[]; (st[`state]~`live) and 1=st`reconnects}; 20]];
.t.check["reconnect took well under a 60 s timer tick"; {x<45}; (.z.p-t0)%1e9];
.t.check["the fixture's housekeeping period is restored"; {x~60000i}; sh "system\"t\""];
.t.check["the TP holds the fixture's new handle on its tables"; {all x}; {0<tph "count .u.w`",string x} each TABLES];
system "sleep 2"; .t.freeze[];
st:status[];
$[noPersist;
    .t.check["-noPersist: still live-only after the TP restart"; {x[`replayStatus]~`skipped}; st];
    [.t.check["the reconnect replayed the restarted TP's log (status done, the TP's log name)"; {(x[`replayStatus]~`done) and x[`tplog]~tph ".u.L"}; st];
     .t.check["per-sym counts equal the RDB's after the TP restart"; {x~.t.rdbCounts[]}; .t.fixCounts[]]]];
.t.check["onDisconnect/onConnect bookkeeping: two connects in this process"; {x~2}; sh ".fix.connects"];

// ── Phase 4: a forced end of day ─────────────────────────────────────────
.t.section "Phase 4: forced .u.endofday[] calls onEnd; the next replay uses the new log";
closingDate:tph ".u.d"; oldLog:tph "$[`L in key `.u; .u.L; `]";      / a -noPersist TP has no .u.L
tph ".u.endofday[]";
.t.check["onEnd ran with the closing date"; {x}; .t.waitFor[{(sh ".fix.ends")~enlist closingDate}; 10]];
.t.check["the fixture's onEnd cleared its tables"; {all 0=x}; {sh "count ",string x} each TABLES];
.t.check["the TP moved to the next day"; {x~closingDate+1}; tph ".u.d"];
.t.flow[]; system "sleep 2.5"; .t.freeze[];
$[noPersist;
    .t.check["-noPersist: live rows of the new day reach the fixture"; {0<x}; sh "count energy"];
    [.t.check["per-sym counts equal the RDB's on the new day"; {x~.t.rdbCounts[]}; .t.fixCounts[]];
     .t.check["the TP rolled its log"; {not x~oldLog}; tph ".u.L"]]];
.t.killFixture[];
.t.check["a restart after the end of day goes live"; {x}; .t.startFixture[]];
.t.freeze[];
st:status[];
$[noPersist;
    .t.check["-noPersist: replay skipped after the end of day too"; {x[`replayStatus]~`skipped}; st];
    [.t.check["the replay used the NEW log, not the closed day's"; {(x[`tplog]~tph ".u.L") and not x[`tplog]~oldLog}; st];
     .t.check["and holds exactly the new day's rows: counts equal the RDB's"; {x~.t.rdbCounts[]}; .t.fixCounts[]]]];
.t.check["the fixture's metrics collector reports the subscription"; {(`sub_connected in x`mname) and 1b~first exec mval from x where mname=`sub_connected}; sh ".metrics.collectors[`sub][]"];

// ── Done ─────────────────────────────────────────────────────────────────
.t.flow[];
.t.killFixture[];
hclose tph; hclose fhh;
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
