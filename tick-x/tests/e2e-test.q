// End-to-end test — Track 1 Tick Reference Architecture
//
// Covers:
//   Phase 2  — FH ingest + RDB row counts (data-flow gate)
//   Phase 3  — q-IPC query tests (delegates to api-test.q)
//   Phase 5  — EOD trigger, TP log rotation, exact HDB verification against the closing day
//               (RDB + IDB), and empty RDB/IDB tiers afterwards
//   Phase 6  — REST endpoint tests post-EOD (delegates to rest-test.q)
//   Phase 7  — restart.sh GW (kills GW, expects restart)
//
// Usage (from project root):
//   q tick-x/tests/e2e-test.q -gwPort 5013 -tpPort 5010 -fhPort 5014 -procName e2e

system "l tick-x/utils/main.q";

GW_PORT: "I"$first CLI_ARGS[`gwPort];
TP_PORT: "I"$first CLI_ARGS[`tpPort];
FH_PORT: "I"$first CLI_ARGS[`fhPort];

// ── Harness ───────────────────────────────────────────────────────────────
.t.pass:0; .t.fail:0;

.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok;
        [.log.info["[PASS] ",name];  .t.pass+:1];
        [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1]
    ];
 };

.t.section:{.log.info["=== ",x," ==="]};

// Prefix with env: q treats a shell command starting with q as asynchronous.
// Wait for child completion and propagate its nonzero exit status.
.t.runScript:{[cmd] @[{out:system "env ",x; {-1 x} each out; 1b}; cmd; {0b}]};

// ── Connections ───────────────────────────────────────────────────────────
gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW on port ",string GW_PORT]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP on port ",string TP_PORT]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH on port ",string FH_PORT]; exit 1}];
.log.info["Connected — GW[",string[GW_PORT],"] TP[",string[TP_PORT],"] FH[",string[FH_PORT],"]"];

// ── Phase 2: FH ingest + RDB row counts ──────────────────────────────────
.t.section "Phase 2: FH ingest + RDB row counts";

originalTimer:fhh "system\"t\"";
fhh "\\t 1000";
.log.info["FH timer set to 1000ms — polling for RDB data (max 15s)..."];

i:0;
while[i<15;
    counts:gwh(`.kxgw.query; `rdb; "tables[]!count each value each tables[]");
    if[(99h=type counts) and any 0<value counts; i:99];
    if[i<15; system "sleep 1"; i+:1]
 ];
.t.check["RDB has data within 15s"; {x~99}; i];

rdbCounts:gwh(`.kxgw.query; `rdb; "tables[]!count each value each tables[]");
.log.info["RDB counts: ",-3!rdbCounts];
.t.check["energy rows on RDB";  {0<x`energy};  rdbCounts];
.t.check["weather rows on RDB"; {0<x`weather}; rdbCounts];

// ── Phase 3: q-IPC query tests ────────────────────────────────────────────
// Delegates to api-test.q which covers: string queries, parse-tree queries,
// sym filters, HDB (empty-safe), all target, and error handling.
.t.section "Phase 3: q-IPC query tests (api-test.q)";

apiCmd:"q tick-x/tests/api-test.q -gwPort ",string[GW_PORT]," -procName api-test";
.log.info["Running: ",apiCmd];
.t.check["api-test.q passed"; {x}; .t.runScript[apiCmd]];

// ── Phase 5: EOD trigger + HDB verify ────────────────────────────────────
.t.section "Phase 5: EOD trigger + HDB verification";

// Freeze input and drain the FH->TP stream before capturing the closing day.
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\"";
system "sleep 0.3";
// On tick-x the closing day spans two tiers: rows older than FLUSH_INTV_MIN are already in IDB
// int-partitions, the rest are in RDB memory. EOD merges both into the HDB date partition, so the
// exact-match baseline is their sum. Reading both through the gateway also proves the tiers are
// disjoint — a row in both would make the HDB count fall short of the baseline.
tierCounts:{[t] gwh(`.kxgw.query; t; "tables[]!count each value each tables[]")};
tierTotal:{[t] gwh(`.kxgw.query; t; "first exec consumption from select sum consumption from energy")};
idbCounts:tierCounts`idb;
.log.info["Closing day split — RDB: ",(-3!tierCounts`rdb),"  IDB (flushed): ",-3!idbCounts];
closingCounts:(tierCounts`rdb)+idbCounts;
closingTotal:(tierTotal`rdb)+tierTotal`idb;
oldLog:tph ".u.L";
.log.info["Triggering .u.endofday[] on TP..."];
tph ".u.endofday[]";
.t.check["TP rotated its daily log"; {not x~oldLog}; tph ".u.L"];
.log.info["Waiting 3s for HDB write..."];
system "sleep 3";

hdbCounts:gwh(`.kxgw.query; `hdb; "tables[]!count each value each tables[]");
.log.info["HDB counts post-EOD: ",-3!hdbCounts];
.t.check["HDB energy has rows after EOD";  {0<x`energy};  hdbCounts];
.t.check["HDB weather has rows after EOD"; {0<x`weather}; hdbCounts];
.t.check["HDB row counts exactly match closing RDB + IDB"; {x~closingCounts}; hdbCounts];
.t.check["HDB consumption sum matches closing RDB + IDB"; {1e-8>abs[x-closingTotal]%1f|abs closingTotal};
    gwh(`.kxgw.query; `hdb; "first exec consumption from select sum consumption from energy")];
.t.check["RDB is empty after EOD"; {0=x}; gwh(`.kxgw.query; `rdb; "count energy")];
.t.check["IDB is empty after EOD (int-partitions merged and staging cleared)"; {0=x};
    gwh(`.kxgw.query; `idb; "count energy")];

all5:gwh(`.kxgw.query; `all; "select from energy");
.t.check["all post-EOD returns dict";        {(99h=type x) and `rdb`idb`hdb~key x}; all5];
.t.check["all post-EOD: HDB side has rows";  {0<count x`hdb};                       all5];

// ── Phase 6: REST endpoint tests (post-EOD) ───────────────────────────────
// rest-test.q checks HTTP status AND response body shape. Running post-EOD
// ensures HDB-targeted endpoints (/energy/hdb, /weather/hdb) have real data
// and return JSON arrays rather than error bodies with HTTP 200.
.t.section "Phase 6: REST endpoint tests post-EOD (rest-test.q)";

restCmd:"q tick-x/tests/rest-test.q -gwPort ",string[GW_PORT]," 2>&1";
.log.info["Running: q tick-x/tests/rest-test.q -gwPort ",string GW_PORT];
.t.check["rest-test.q passed"; {x}; .t.runScript[restCmd]];

// ── Phase 7: restart.sh GW ───────────────────────────────────────────────
.t.section "Phase 7: restart.sh GW";

gwPidI:gwh ".z.i";
gwPid:string gwPidI;
.t.check["GW process found before kill"; {not null x}; gwPidI];

if[not null gwPidI;
    hclose gwh;
    .log.info["Killing GW (pid ",gwPid,")..."];
    system "kill -9 ",gwPid;
    system "sleep 0.5";
    envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
    system "./tick-x/scripts/restart.sh GW",envArg;
    system "sleep 3";
    newGwh:@[hopen; `$"::",string GW_PORT; {0Ni}];
    .t.check["restart.sh restarted GW"; {not null x}; newGwh];
    if[not null newGwh;
        testQuery:newGwh(`.kxgw.query; `rdb; "select from energy");
        .t.check["restarted GW responds to queries"; {98h=type x}; testQuery];
        hclose newGwh;
    ];
 ];

// Reset FH timer — reconnect if Phase 8a restarted it
@[hclose; fhh; {[x] .log.info["FH handle was stale, reconnecting"]}];
fhh:@[hopen; `$"::",string FH_PORT; {0Ni}];
if[not null fhh; fhh (system;"t ",string originalTimer); .log.info["FH timer restored"]; hclose fhh];
hclose tph;

// ── Summary ───────────────────────────────────────────────────────────────
.t.section "Summary";
.log.info["Passed: ",string .t.pass];
$[.t.fail>0; .log.error["Failed: ",string .t.fail]; .log.info["Failed: 0"]];

exit $[.t.fail>0; 1; 0];
