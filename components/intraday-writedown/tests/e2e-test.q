// End-to-end test — core + intraday-writedown (run against a disposable stack with
// FLUSH_INTV_MIN=1 and a fast feed, as components/intraday-writedown/tests/run_e2e.py does)
//
// Covers:
//   Phase 1  — tiers: rdb, idb, hdb registered; `all keyed by all three; REST /…/idb
//   Phase 2  — registries: the writedown RDB is the TP leader, the chained RDB is registered
//              for watermark relay, the catalog places persisted tables on idb
//   Phase 3  — first flush: int-partition on disk, watermark file, IDB rows, tiers disjoint
//              (every idb row older than every rdb row), chained RDB shed to the watermark
//   Phase 4  — q-IPC suite (core api-test.q, tier-count independent)
//   Phase 5  — restarts: writedown RDB (rdb+idb total unchanged, idb never shrinks), IDB
//              (reloads every flushed int-partition), chained RDB (re-registers for relay)
//   Phase 6  — EOD: HDB equals closing rdb+idb exactly, both tiers empty, staging cleared,
//              watermark removed
//   Phase 7  — REST suite post-EOD with -tiers rdb,idb,hdb
//
// Usage (from project root):
//   q components/intraday-writedown/tests/e2e-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile /abs/path]
// Reads IDB_PORT, CHAINED_RDB_PORT, IDB_DIR from the environment.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT: "I"$first CLI_ARGS[`gwPort];
TP_PORT: "I"$first CLI_ARGS[`tpPort];
FH_PORT: "I"$first CLI_ARGS[`fhPort];
IDB_PORT:"I"$getenv`IDB_PORT;
CRDB_PORT:"I"$getenv`CHAINED_RDB_PORT;
IDB_DIR:getenv`IDB_DIR;
HDB_DIR:getenv`HDB_DIR;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
if[any null (IDB_PORT;CRDB_PORT); -2 "IDB_PORT and CHAINED_RDB_PORT must be set in the environment"; exit 2];

.t.pass:0; .t.fail:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok;
        [.log.info["[PASS] ",name]; .t.pass+:1; -1 "PASS ",name];
        [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]];
 };
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
.t.runScript:{[cmd] @[{out:system "env ",x; {-1 x} each out; 1b}; cmd; {0b}]};
.t.q:{[target;query] gwh (`.kxgw.query; target; query)};
.t.cnt:{[target] .t.q[target; "count energy"]};
.t.counts:{[target] .t.q[target; "tables[]!count each value each tables[]"]};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 1"]; ok};   / wall-clock deadline, not an iteration count

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP"]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH"]; exit 1}];
originalTimer:fhh "system\"t\"";
fhh "\\t 1000";
tiers:gwh ".kxgw.tiers[]";

// ── Phase 1: tiers ───────────────────────────────────────────────────────
.t.section "Phase 1: tiers";
.t.check["GW registered rdb, idb and hdb"; {x~`rdb`hdb`idb}; tiers];
.t.check["RDB has data within 15s"; {x}; .t.waitFor[{0<.t.cnt`rdb}; 15]];
.t.check["all is keyed by every tier"; {(99h=type x) and (key x)~tiers}; .t.q[`all; "count energy"]];
.t.check["idb tier answers (empty before the first flush is fine)"; {-7h=type x}; .t.cnt`idb];
.t.check["REST /energy/idb returns 200"; {x~enlist "200"}; system "curl -s -o /dev/null -w '%{http_code}' 'http://localhost:",string[GW_PORT],"/energy/idb'"];

// ── Phase 2: registries ──────────────────────────────────────────────────
.t.section "Phase 2: registries";
reg:tph "select from 0!.u.RDB_CONNECTIONS where alive";
.t.check["writedown RDB registered as leader, chained RDB as follower"; {((asc x`procName)~asc `RDB`CHAINED_RDB) and (exec first leader from x where procName=`RDB) and not exec first leader from x where procName=`CHAINED_RDB}; reg];
.t.check["roles and priorities recorded: writedown at 0, chained ineligible (null), both ready"; {((exec first role from x where procName=`RDB)=`writedown) and (0=exec first priority from x where procName=`RDB) and (null exec first priority from x where procName=`CHAINED_RDB) and all x`ready}; tph "select from 0!.u.RDB_CONNECTIONS where alive"];
.t.check["chained RDB registered for watermark relay"; {1=count x}; tph ".u.shedSubs"];
.t.check["catalog places energy on idb in every process"; {`idb in x}; gwh ".catalog.placement`energy"];
.t.check["staging table still excluded"; {not `energyRaw in key x}; .t.counts`rdb];

// ── Phase 3: first flush ─────────────────────────────────────────────────
.t.section "Phase 3: first flush (FLUSH_INTV_MIN=1)";
.t.check["IDB received flushed rows within 150s"; {x}; .t.waitFor[{0<.t.cnt`idb}; 150]];
.t.check["int-partition written under IDB_DIR/today"; {0<count x}; @[key; hsym `$IDB_DIR,"/today"; {()}]];
.t.check["watermark file written"; {-16h=type x}; @[get; hsym `$IDB_DIR,"/.watermark"; 0N]];
.t.check["staging stamped with the TP's day (<IDB_DIR>/.today-date)"; {x~tph ".u.d"}; @[get; hsym `$IDB_DIR,"/.today-date"; 0Nd]];
w:@[get; hsym `$IDB_DIR,"/.watermark"; 0Nn];
.t.check["every idb row is older than the watermark"; {all x<w}; .t.q[`idb; "exec time from energy"]];
.t.check["chained RDB shed everything below the watermark"; {all x>=w}; .t.q[`rdb; "exec time from energy"]];
.t.check["rdb and idb tiers are disjoint"; {x}; (.t.q[`idb; "exec max time from energy"]) < .t.q[`rdb; "exec min time from energy"]];
.t.check["weatherHeatIndex flushed too"; {0<x}; .t.q[`idb; "count weatherHeatIndex"]];

// ── Phase 4: api-test ────────────────────────────────────────────────────
.t.section "Phase 4: core api-test.q";
.t.check["api-test.q passed with three tiers"; {x}; .t.runScript["q ",.ra.core,"/tests/api-test.q -gwPort ",string[GW_PORT]," -procName api-test"]];

// ── Phase 5: restarts ────────────────────────────────────────────────────
.t.section "Phase 5: restarts";
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 0.5";
idbBefore:.t.cnt`idb; rdbBefore:.t.cnt`rdb;
system .ra.core,"/scripts/restart.sh RDB",envArg; system "sleep 3";
// the restarted writedown RDB may flush on its first tick; judge the total and require the IDB never shrinks
idbAfter:.t.cnt`idb; rdbAfter:.t.cnt`rdb;
.t.check["writedown RDB restart: rdb+idb total unchanged"; {x}; (rdbBefore+idbBefore)=rdbAfter+idbAfter];
.t.check["writedown RDB restart: IDB never shrinks"; {x}; idbAfter>=idbBefore];
.t.check["restarted writedown RDB re-registered as leader"; {1b~exec first leader from x where procName=`RDB}; tph "select from 0!.u.RDB_CONNECTIONS where alive"];

idbBefore:.t.cnt`idb; rdbBefore:.t.cnt`rdb;
system .ra.core,"/scripts/restart.sh IDB",envArg; system "sleep 3"; gwh ".kxgw.reconnect[]";
.t.check["IDB restart reloads every flushed int-partition"; {x~idbBefore}; .t.cnt`idb];

system .ra.core,"/scripts/restart.sh CHAINED_RDB",envArg; system "sleep 3"; gwh ".kxgw.reconnect[]";
.t.check["chained RDB restart: re-registered for watermark relay"; {1=count x}; tph ".u.shedSubs"];
.t.check["chained RDB restart: replayed and shed to the watermark"; {all x>=w}; .t.q[`rdb; "exec time from energy"]];
.t.check["chained RDB restart: rdb+idb total unchanged"; {x}; (rdbBefore+idbBefore)=(.t.cnt`rdb)+.t.cnt`idb];

// ── Phase 6: EOD ─────────────────────────────────────────────────────────
.t.section "Phase 6: EOD merges both tiers";
// A partition another writer created with ONE table (B1, merge path). The writedown RDB flushes
// every minute through .Q.en, so the sym file is not touched here: the empty sym column is
// enumerated against the domain already on disk and written as is.
FD:2021.06.01;
sym:get ` sv hsym[`$HDB_DIR],`sym;
(` sv hsym[`$HDB_DIR],(`$string FD),`energy,`) set update sym:`sym$sym from .t.q[`rdb; "0#energy"];
.t.check["foreign one-table partition in place before EOD"; {not ()~x}; key ` sv hsym[`$HDB_DIR],(`$string FD),`energy];
closingCounts:(.t.counts`rdb)+.t.counts`idb;
closingTotal:(.t.q[`rdb; "first exec consumption from select sum consumption from energy"])+.t.q[`idb; "first exec consumption from select sum consumption from energy"];
oldLog:tph ".u.L";
tph ".u.endofday[]"; system "sleep 4";
.t.check["TP rotated its daily log"; {not x~oldLog}; tph ".u.L"];
hdbCounts:.t.counts`hdb;
.t.check["HDB row counts exactly match closing rdb + idb"; {x~closingCounts}; hdbCounts];
.t.check["HDB consumption sum matches closing rdb + idb"; {1e-8>abs[x-closingTotal]%1f|abs closingTotal};
    .t.q[`hdb; "first exec consumption from select sum consumption from energy"]];
.t.check["rdb tier empty after EOD"; {0=x}; .t.cnt`rdb];
.t.check["idb tier empty after EOD"; {0=x}; .t.cnt`idb];
.t.check["staging dir cleared"; {0=count x}; @[key; hsym `$IDB_DIR,"/today"; {()}]];
.t.check["watermark removed"; {()~x}; key hsym `$IDB_DIR,"/.watermark"];
.t.check["staging stamp removed"; {()~x}; key hsym `$IDB_DIR,"/.today-date"];
.t.check["final-flush mark removed (set by the merge before it staged the tail)"; {()~x}; key hsym `$IDB_DIR,"/.final-flushed"];
.t.check["the chained RDB holds nothing after the end of day (a core TP sends plain .u.end: the follower clears, nothing is held)"; {x~0}; (hopen `$"::",string CRDB_PORT) "count .rdb.held"];
.t.check["the writedown RDB is the leader after the end of day, the chained RDB is not"; {x~10b}; ((hopen `$"::",getenv`RDB_PORT) "MAIN_FLAG"; (hopen `$"::",string CRDB_PORT) "MAIN_FLAG")];
.t.check["HDB energy has exactly one date column"; {1=sum `date=x}; .t.q[`hdb; "cols energy"]];
.t.check["EOD merge filled the foreign partition: count weather on hdb answers (B1)"; {-7h=type x}; .t.q[`hdb; "count weather"]];
.t.check["the foreign date answers for the tables the merge never wrote there (empty, no error)"; {all 0=x};
    {.t.q[`hdb; "count select from ",string[x]," where date=",string FD]} each `weather`weatherHeatIndex];
.t.check["empty stubs written on disk for the foreign date"; {all x}; {not ()~key ` sv hsym[`$HDB_DIR],(`$string FD),x} each `weather`weatherHeatIndex];

// ── Phase 7: REST suite ──────────────────────────────────────────────────
.t.section "Phase 7: rest-test.q with -tiers";
.t.check["rest-test.q passed"; {x}; .t.runScript["q ",.ra.core,"/tests/rest-test.q -gwPort ",string[GW_PORT]," -tiers rdb,idb,hdb 2>&1"]];

fhh (system;"t ",string originalTimer);
hclose each (gwh;tph;fhh);
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
