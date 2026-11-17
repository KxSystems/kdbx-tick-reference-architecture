// End-to-end test — core tick architecture (run against a disposable stack)
//
// Covers:
//   Phase 1  — raw/final and registered enrichment: energyRaw -> energy with a derived
//              timeWindow; weather -> weatherHeatIndex; the staging table never reaches the RDB
//   Phase 2  — FH ingest + RDB row counts (data-flow gate)
//   Phase 3  — q-IPC query tests (delegates to api-test.q)
//   Phase 4  — tickerplant registries: RDB leader registration, staging subscription
//   Phase 5  — EOD trigger, TP log rotation, exact HDB verification against the closing RDB,
//              no staging partition written, empty RDB afterwards
//   Phase 6  — REST endpoint tests post-EOD (delegates to rest-test.q)
//   Phase 7  — restart.sh GW (kills GW, expects restart) and GW reconnect after an RDB restart;
//              7c: restart.sh TP, RDB and RTE resubscribe within the fast cadence (B6) and the
//              RDB replays the restarted TP's log exactly; 7d: the restarted TP resumes the
//              post-EOD date and log rather than the calendar date (N1)
//   Phase 8  — monitor.sh relaunches a killed process
//
// Usage (from project root):
//   q core/tests/e2e-test.q -gwPort 5013 -tpPort 5010 -fhPort 5014 -rtePort 5016 -procName e2e [-envFile /abs/path]

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT: "I"$first CLI_ARGS[`gwPort];
TP_PORT: "I"$first CLI_ARGS[`tpPort];
FH_PORT: "I"$first CLI_ARGS[`fhPort];
RTE_PORT:"I"$first CLI_ARGS[`rtePort];
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];

// ── Harness ───────────────────────────────────────────────────────────────
.t.pass:0; .t.fail:0;

.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok;
        [.log.info["[PASS] ",name];  .t.pass+:1; -1 "PASS ",name];
        [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]
    ];
 };

.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};

// Prefix with env: q treats a shell command starting with q as asynchronous.
// Wait for child completion and propagate its nonzero exit status.
.t.runScript:{[cmd] @[{out:system "env ",x; {-1 x} each out; 1b}; cmd; {0b}]};

.t.q:{[target;query] gwh (`.kxgw.query; target; query)};
// poll pred every 0.5 s for up to secs seconds; 1b when it held
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
.t.counts:{[target] .t.q[target; "tables[]!count each value each tables[]"]};

// ── Connections ───────────────────────────────────────────────────────────
gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW on port ",string GW_PORT]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP on port ",string TP_PORT]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH on port ",string FH_PORT]; exit 1}];
rteh:@[hopen; `$"::",string RTE_PORT; {.log.error["Cannot connect to RTE on port ",string RTE_PORT]; exit 1}];
.log.info["Connected — GW[",string[GW_PORT],"] TP[",string[TP_PORT],"] FH[",string[FH_PORT],"] RTE[",string[RTE_PORT],"]"];
tiers:gwh ".kxgw.tiers[]";

// ── Phase 2: FH ingest + RDB row counts ──────────────────────────────────
.t.section "Phase 2: FH ingest + RDB row counts";

originalTimer:fhh "system\"t\"";
fhh "\\t 1000";
.log.info["FH timer set to 1000ms — polling for RDB data (max 15s)..."];

i:0;
while[i<15;
    counts:.t.counts`rdb;
    if[(99h=type counts) and all 0<counts`energy`weather`weatherHeatIndex; i:99];
    if[i<15; system "sleep 1"; i+:1]
 ];
.t.check["RDB has energy, weather and weatherHeatIndex rows within 15s"; {x~99}; i];

rdbCounts:.t.counts`rdb;
.log.info["RDB counts: ",-3!rdbCounts];
.t.check["energy rows on RDB";  {0<x`energy};  rdbCounts];
.t.check["weather rows on RDB"; {0<x`weather}; rdbCounts];

// ── Phase 1: enrichment paths ────────────────────────────────────────────
.t.section "Phase 1: raw/final and registered enrichment";
.t.check["staging table energyRaw is not held by the RDB"; {not `energyRaw in key x}; rdbCounts];
.t.check["RTE paired energyRaw -> energy"; {x~(enlist `energyRaw)!enlist `energy}; rteh ".rte.rawPairs"];
.t.check["energy rows carry the derived 15-minute timeWindow";
    {all 0=(`int$x) mod 900000}; .t.q[`rdb; "exec timeWindow from energy"]];
.t.check["energy rows arrive in schema column order"; {x~`time`sym`timeWindow`consumption}; .t.q[`rdb; "cols energy"]];
.t.check["registered heat-index enrichment produced weatherHeatIndex rows"; {0<x}; .t.q[`rdb; "count weatherHeatIndex"]];
.t.check["heat index values are finite"; {all not null x}; .t.q[`rdb; "exec heatIndex from weatherHeatIndex"]];

// ── Phase 3: q-IPC query tests ────────────────────────────────────────────
.t.section "Phase 3: q-IPC query tests (api-test.q)";

apiCmd:"q ",.ra.core,"/tests/api-test.q -gwPort ",string[GW_PORT]," -procName api-test";
.log.info["Running: ",apiCmd];
.t.check["api-test.q passed"; {x}; .t.runScript[apiCmd]];

// ── Phase 4: tickerplant registries ──────────────────────────────────────
.t.section "Phase 4: tickerplant registries";
rdbReg:tph "select from 0!.u.RDB_CONNECTIONS where alive";
.t.check["RDB registered with the TP as leader"; {(1=count x) and first x`leader}; rdbReg];
.t.check["TP has a subscriber on the staging table (the RTE)"; {0<x}; tph "count .u.w`energyRaw"];
.t.check["TP has subscribers on energy (RDB)"; {0<x}; tph "count .u.w`energy"];

// ── Phase 5: EOD trigger + HDB verify ────────────────────────────────────
.t.section "Phase 5: EOD trigger + HDB verification";

// Freeze input and drain the FH->TP stream before capturing the closing day.
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\"";
system "sleep 0.3";
closingCounts:.t.counts`rdb;
closingTotal:.t.q[`rdb; "first exec consumption from select sum consumption from energy"];
// A partition another writer created with ONE table (a batch load, a document-ingest date). The
// HDB takes its table list from the latest partition, so after the EOD every date must carry
// every partitioned table or hdb queries on the missing ones fail with
// "./<date>/<table>. OS reports: No such file" (B1). The core RDB is the only writer before EOD,
// so creating the sym file through .Q.en here is safe.
HDB_DIR:getenv`HDB_DIR; FD:2021.06.01;
(` sv hsym[`$HDB_DIR],(`$string FD),`energy,`) set .Q.en[hsym `$HDB_DIR] .t.q[`rdb; "0#energy"];
.t.check["foreign one-table partition in place before EOD"; {not ()~x}; key ` sv hsym[`$HDB_DIR],(`$string FD),`energy];
oldLog:tph ".u.L"; closingDate:tph ".u.d";
.log.info["Triggering .u.endofday[] on TP..."];
tph ".u.endofday[]";
.t.check["TP rotated its daily log"; {not x~oldLog}; tph ".u.L"];
// Remembered for Phase 7d (N1): the day the TP is now on, its log, and the size of the log of
// the day just saved — a TP restart must come back to these, not to the calendar date.
eodDate:tph ".u.d"; eodLog:tph ".u.L"; oldLogSize:hcount oldLog;
.t.check["forced EOD advanced the TP's date by one day"; {x~closingDate+1}; eodDate];
.log.info["Waiting 3s for HDB write..."];
system "sleep 3";

hdbCounts:.t.counts`hdb;
.log.info["HDB counts post-EOD: ",-3!hdbCounts];
.t.check["HDB energy has rows after EOD";  {0<x`energy};  hdbCounts];
.t.check["HDB weather has rows after EOD"; {0<x`weather}; hdbCounts];
.t.check["HDB row counts exactly match closing RDB"; {x~closingCounts}; hdbCounts];
.t.check["HDB consumption sum matches closing RDB"; {1e-8>abs[x-closingTotal]%1f|abs closingTotal};
    .t.q[`hdb; "first exec consumption from select sum consumption from energy"]];
.t.check["HDB never shows the staging table"; {not `energyRaw in key x}; hdbCounts];
.t.check["HDB energy has exactly one date column"; {1=sum `date=x}; .t.q[`hdb; "cols energy"]];
.t.check["RDB is empty after EOD"; {0=x}; .t.q[`rdb; "count energy"]];
.t.check["EOD filled the foreign partition: count weather on hdb answers (B1: ./<date>/weather No such file)"; {-7h=type x}; .t.q[`hdb; "count weather"]];
.t.check["the foreign date answers for tables it never held (empty, no error)"; {all 0=x};
    {.t.q[`hdb; "count select from ",string[x]," where date=",string FD]} each `weather`weatherHeatIndex];
.t.check["empty stubs written on disk for the foreign date"; {all x}; {not ()~key ` sv hsym[`$HDB_DIR],(`$string FD),x} each `weather`weatherHeatIndex];
.t.check["today's partition carries every partitioned table"; {all x}; {not ()~key ` sv hsym[`$HDB_DIR],(`$string closingDate),x} each `energy`weather`weatherHeatIndex];   / the TP's day, not UTC .z.d

all5:.t.q[`all; "select from energy"];
.t.check["all post-EOD returns a dict keyed by every tier"; {(99h=type x) and (key x)~tiers}; all5];
.t.check["all post-EOD: HDB side has rows"; {0<count x`hdb}; all5];

// ── Phase 6: REST endpoint tests (post-EOD) ───────────────────────────────
.t.section "Phase 6: REST endpoint tests post-EOD (rest-test.q)";

restCmd:"q ",.ra.core,"/tests/rest-test.q -gwPort ",string[GW_PORT]," -tiers ",("," sv string tiers)," 2>&1";
.log.info["Running: ",restCmd];
.t.check["rest-test.q passed"; {x}; .t.runScript[restCmd]];

// ── Phase 7: restart.sh GW, GW reconnect after RDB restart ───────────────
.t.section "Phase 7: restart.sh GW";

gwPidI:gwh ".z.i";
.t.check["GW process found before kill"; {not null x}; gwPidI];

if[not null gwPidI;
    hclose gwh;
    .log.info["Killing GW (pid ",string[gwPidI],")..."];
    system "kill -9 ",string gwPidI;
    system "sleep 0.5";
    system .ra.core,"/scripts/restart.sh GW",envArg;
    system "sleep 3";
    gwh:@[hopen; `$"::",string GW_PORT; {0Ni}];
    .t.check["restart.sh restarted GW"; {not null x}; gwh];
    if[not null gwh;
        .t.check["restarted GW responds to queries"; {98h=type x}; .t.q[`rdb; "select from energy"]];
    ];
 ];

.t.section "Phase 7b: RDB restart replays the log and the GW reconnects";
fhh "system\"t 1000\""; system "sleep 2.5";
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 0.3";
beforeRestart:.t.q[`rdb; "count energy"];
system .ra.core,"/scripts/restart.sh RDB",envArg;
system "sleep 3";
gwh ".kxgw.reconnect[]";
afterRestart:.t.q[`rdb; "count energy"];
.t.check["restarted RDB replayed today's TP log exactly"; {x~beforeRestart}; afterRestart];
.t.check["restarted RDB re-registered as leader with the TP"; {(1=count x) and first x`leader}; tph "select from 0!.u.RDB_CONNECTIONS where alive"];

// ── Phase 7e: HDB restart — the GW reconnects on its own within GW_RECONNECT_MS (N4) ──
// No .kxgw.reconnect[] here: the GW must notice the lost handle, drop its timer to the
// reconnect cadence (default 5 s) and serve the hdb tier again well inside a 60 s tick.
.t.section "Phase 7e: restart.sh HDB — the GW reconnects within the cadence, unasked";
hdbBefore:.t.q[`hdb; "count energy"];
.t.check["hdb tier answers before the restart"; {-7h=type x}; hdbBefore];
.t.check["GW is not in fast-reconnect mode before the restart"; {x~0b}; gwh ".kxgw.fastReconnect[]"];
t0:.z.p;
system .ra.core,"/scripts/restart.sh HDB",envArg;
.t.check["hdb tier served again within 20 s of restart.sh HDB (no manual reconnect)"; {x};
    .t.waitFor[{-7h=type .t.q[`hdb; "count energy"]}; 20]];
.t.check["reconnect took well under a 60 s timer tick"; {x<45}; (.z.p-t0)%1e9];
.t.check["restarted HDB serves the same partition count"; {x~hdbBefore}; .t.q[`hdb; "count energy"]];
.t.check["GW housekeeping period restored after the reconnect"; {x~60000i}; gwh "system\"t\""];
.t.check["GW no longer in fast-reconnect mode"; {x~0b}; gwh ".kxgw.fastReconnect[]"];
.t.check["GW log records the cadence and the restore"; {(any x like "*Tier down: reconnecting every*") and any x like "*Every tier back: housekeeping period restored*"};
    raze {read0 hsym `$x} each {(x,"/"),/:string f where (f:key hsym `$x) like "GW*.log"} getenv`PROCESS_LOG_DIR];

// ── Phase 7c: TP restart — RDB and RTE resubscribe within the fast cadence (B6) ──
.t.section "Phase 7c: restart.sh TP — RDB and RTE resubscribe within seconds";
rdbh:@[hopen; `$"::",getenv`RDB_PORT; {0Ni}];
beforeTp:.t.q[`rdb; "count energy"];
hclose tph;
system .ra.core,"/scripts/restart.sh TP",envArg;
t0:.z.p;
tph:0Ni;
.t.check["TP is back after restart.sh TP"; {x}; .t.waitFor[{tph::hopen `$"::",string TP_PORT; 1b}; 15]];
.t.check["RDB and RTE reconnected within 20s of the restart (fast cadence, not the 60s tick)"; {x};
    .t.waitFor[{(not null rdbh "TP_H") and not null rteh "TP_H"}; 20]];
.t.check["reconnect took well under a 60s timer tick"; {x<45}; (.z.p-t0)%1e9];
.t.check["TP has the RDB back on energy and the RTE back on energyRaw"; {all 0<x}; tph "(count .u.w`energy; count .u.w`energyRaw)"];
.t.check["RDB re-registered with the restarted TP as leader"; {(1=count x) and first x`leader}; tph "select from 0!.u.RDB_CONNECTIONS where alive"];
// The B6 claim is "the RDB replays whatever log the restarted TP hands it, once": compare with
// a replay of that log here, so this check holds whichever day the TP came back on (which
// log it should come back on is Phase 7d's business).
.t.logRows:{[L;tbl] .t.n:0; upd::{[tbl;t;x] if[t~tbl; .t.n+:$[98h=type x; count x; 0>type first x; 1; count first x]]}[tbl]; -11!L; .t.n};
afterTpLog:tph ".u.L"; afterTp:.t.q[`rdb; "count energy"];
.t.check["RDB replayed the restarted TP's current log exactly: no loss, no duplicates"; {x~.t.logRows[afterTpLog; `energy]}; afterTp];
.t.check["RDB housekeeping period restored after the reconnect"; {x~60000i}; rdbh "system\"t\""];
.t.check["RTE housekeeping period restored after the reconnect"; {x~60000i}; rteh "system\"t\""];
.t.check["RDB no longer in fast-reconnect mode"; {x~0b}; rdbh ".rdb.tpFastReconnect[]"];
hclose rdbh;

// ── Phase 7d: a TP restarted after a forced end of day resumes the post-EOD day (N1) ──
// Phase 5 forced `.u.endofday[]`, so the TP was on closingDate+1 with a fresh log and the RDB
// had saved closingDate to the HDB. A restart that takes the calendar date reopens the saved
// day's log, the RDB replays a day already on disk, and the post-EOD rows fall out of its
// memory. The TP must take its date and log on boot from the newest log for its prefix.
.t.section "Phase 7d: TP restart after a forced EOD keeps the post-EOD date and log (N1)";
.t.check["TP came back on the post-EOD date, not the calendar date"; {x~eodDate}; tph ".u.d"];
.t.check["TP reopened the post-EOD log, not the log of the day already saved"; {x~eodLog}; afterTpLog];
.t.check["the saved day's log was left closed: its size is unchanged"; {x~oldLogSize}; hcount oldLog];
.t.check["RDB holds exactly the post-EOD rows after the TP restart (the saved day was not replayed)"; {x~beforeTp}; afterTp];
.t.check["the TP's message count is the post-EOD log's, not the saved day's"; {x~-11!(-2;eodLog)}; tph ".u.i"];

// ── Phase 8: monitor.sh relaunches a killed process ──────────────────────
.t.section "Phase 8: monitor.sh";
rtePid:rteh ".z.i";
hclose rteh;
system "kill -9 ",string rtePid;
system "sleep 0.5";
monOut:system "env ",.ra.core,"/scripts/monitor.sh",envArg," 2>&1 | cat";
.t.check["monitor.sh reported RTE dead and restarted it"; {any (x like "*DEAD*") & x like "*restarting*"}; monOut];
system "sleep 2";
rteh:@[hopen; `$"::",string RTE_PORT; {0Ni}];
.t.check["RTE is back after monitor.sh"; {not null x}; rteh];
statusOut:system "env ",.ra.core,"/scripts/monitor.sh status",envArg," 2>&1 | cat";
.t.check["monitor.sh status reports all healthy"; {any x like "*All processes healthy*"}; statusOut];

// Restore the FH timer
fhh:@[hopen; `$"::",string FH_PORT; {0Ni}];
if[not null fhh; fhh (system;"t ",string originalTimer); .log.info["FH timer restored"]; hclose fhh];
hclose tph;

// ── Summary ───────────────────────────────────────────────────────────────
.t.section "Summary";
.log.info["Passed: ",string .t.pass];
$[.t.fail>0; .log.error["Failed: ",string .t.fail]; .log.info["Failed: 0"]];
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;

exit $[.t.fail>0; 1; 0];
