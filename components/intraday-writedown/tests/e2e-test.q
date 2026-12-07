// End-to-end test — core + intraday-writedown (run against a disposable stack with
// FLUSH_INTV_MIN=1 and a fast feed, as components/intraday-writedown/tests/run_e2e.py does)
//
// The oracle for "every row once" is the tickerplant log: with the feed frozen, the rows of a
// persisted table on the rdb tier plus the idb tier equal the rows of that table in the day's
// TP log, and after an end of day the HDB partition equals the closed day's log. Flushes are
// driven by asking the WDB for a mark (.wdb.i.mark[]) rather than by waiting a minute each.
//
// Covers:
//   Phase 1  — tiers: rdb, idb, hdb registered; `all keyed by all three; REST /…/idb
//   Phase 2  — processes and registries: the WDB is the registered saver, the core RDB is a
//              query RDB (reader of cuts, never leader, null priority), nobody is elected, the
//              catalog gives the persisted tables to role `wdb in every process
//   Phase 3  — flushes: int-partitions under <IDB_DIR>/stage/<date>/, no pre-1.5 side files,
//              rdb + idb counts every row once through several flushes, the tiers disjoint
//   Phase 4  — q-IPC suite (core api-test.q, tier-count independent)
//   Phase 5  — restarts mid-day: the WDB (killed with rows arriving, restarted by restart.sh:
//              replay from the watermark, a higher epoch, nothing lost or doubled), the IDB
//              (cold start reloads the day), the query RDB (counting replay from W)
//   Phase 6  — a forced end of day: the HDB partition equals the day's log, the closure record
//              says complete=1, the idb and rdb tiers are empty, the staging is gone, the hold
//              is released; another writer's one-table partition is filled with stubs
//   Phase 7  — the WDB down across a forced end of day: nothing is written, the RDB holds its
//              tail, the IDB stops serving the closed day (D6); core/scripts/monitor.sh
//              relaunches the WDB, which rebuilds the day from its TP log, closes it and the
//              hold is released
//   Phase 8  — REST suite post-EOD with -tiers rdb,idb,hdb
//
// Usage (from project root):
//   q components/intraday-writedown/tests/e2e-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile /abs/path]
// Reads IDB_PORT, WDB_PORT, RDB_PORT, IDB_DIR, HDB_DIR from the environment.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT: "I"$first CLI_ARGS[`gwPort];
TP_PORT: "I"$first CLI_ARGS[`tpPort];
FH_PORT: "I"$first CLI_ARGS[`fhPort];
IDB_PORT:"I"$getenv`IDB_PORT;
WDB_PORT:"I"$getenv`WDB_PORT;
RDB_PORT:"I"$getenv`RDB_PORT;
IDB_DIR:getenv`IDB_DIR;
HDB_DIR:getenv`HDB_DIR;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
if[any null (IDB_PORT;WDB_PORT;RDB_PORT); -2 "IDB_PORT, WDB_PORT and RDB_PORT must be set in the environment"; exit 2];
T:`energy`weather`weatherHeatIndex;                 / the persisted tables of the sample catalog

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
.t.counts:{[target] T#(T!count[T]#0),.t.q[target; "tables[]!count each value each tables[]"]};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
// one-shot query of a process by port (0N when it is down)
.t.at:{[p;q] h:@[hopen; (`$"::",string p; 2000); {0Ni}]; if[null h; :0N]; r:@[h; q; {0N}]; @[hclose; h; {}]; r};
.t.pidAt:{[p] .t.at[p; ".z.i"]};
.t.freeze:{[] fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 1.5"};        / stop the feed and let the RTE's derived rows land
.t.feed:{[] fhh "system\"t 1000\""};
// Rows per persisted table in a TP log (the oracle)
.t.logCounts:{[f]
    LC::T!count[T]#0;
    upd::{[t;x] if[t in T; LC[t]+:$[0>type first x; 1; count first x]]};
    -11!f;
    LC
 };
.t.day:{[] tph ".u.d"};
.t.log:{[] tph ".u.L"};
.t.today:{[] (.t.counts`rdb)+.t.counts`idb};                                          / the whole day: un-flushed + flushed
.t.parts:{[d] @[key; hsym `$IDB_DIR,"/stage/",string d; {()}]};
// the saver lease under the HDB root: (the generation files; the text of the highest one)
.t.lease:{[] e:@[key; hsym `$HDB_DIR,"/lease$"; {()}]; e:$[11h=type e; asc e where (string e) like "wdb.[0-9]*"; `symbol$()]; (e; $[count e; @[read0; hsym `$HDB_DIR,"/lease$/",string last e; ()]; ()])};
.t.closure:{[d] f:hsym `$HDB_DIR,"/closed$/",string d; $[()~key f; (); read0 f]};
.t.hdbDay:{[d] T!{[d;t] .t.q[`hdb; "count select from ",string[t]," where date=",string d]}[d] each T};
// Ask the WDB for a cut now and wait until the TP has seen the flush reported at or past `i`
.t.flush:{[]
    i:tph ".u.wdb.idx[]";
    .t.at[WDB_PORT; ".wdb.i.mark[]"];
    .t.waitFor[{[i;u] (tph ".u.wdb.flushedTo")[1]>=i}[i]; 15]
 };

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP"]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH"]; exit 1}];
originalTimer:fhh "system\"t\"";
.t.feed[];
tiers:gwh ".kxgw.tiers[]";

// ── Phase 1: tiers ───────────────────────────────────────────────────────
.t.section "Phase 1: tiers";
.t.check["GW registered rdb, idb and hdb"; {x~`rdb`hdb`idb}; tiers];
.t.check["rows reach the rdb or the idb tier within 20s"; {x}; .t.waitFor[{0<sum .t.today[]}; 20]];
.t.check["all is keyed by every tier"; {(99h=type x) and (key x)~tiers}; .t.q[`all; "count energy"]];
.t.check["idb tier answers"; {-7h=type x}; .t.cnt`idb];
.t.check["REST /energy/idb returns 200"; {x~enlist "200"}; system "curl -s -o /dev/null -w '%{http_code}' 'http://localhost:",string[GW_PORT],"/energy/idb'"];

// ── Phase 2: processes and registries ────────────────────────────────────
.t.section "Phase 2: the WDB is the saver, the RDB a query RDB";
.t.check["the WDB registered with the TP as the saver, idle"; {x}; .t.waitFor[{(not null tph ".u.wdb.h") and `idle~tph ".u.wdb.state"}; 20]];
.t.check["the TP's end-of-day owner is the saver, not an RDB"; {x~`saver}; tph ".u.eodOwner"];
.t.check["the saver on record is the WDB process"; {x~`WDB}; tph ".u.wdb.saver`procName"];
.t.check["the WDB reports itself registered at that epoch"; {(x`registered) and (x[`epoch]=tph ".u.wdb.epoch") and x[`date]=.t.day[]}; .t.at[WDB_PORT; ".wdb.status[]"]];
reg:tph "select from 0!.u.RDB_CONNECTIONS where alive";
.t.check["one RDB is registered: the core RDB in the query role, never leader, priority null"; {(1=count x) and ((first x`procName)=`RDB) and ((first x`role)=`query) and (not first x`leader) and null first x`priority}; reg];
.t.check["the RDB is a reader of cuts"; {1=count x}; tph ".u.wdb.readers"];
.t.check["the RDB holds no leader flag"; {x~0b}; .t.at[RDB_PORT; "MAIN_FLAG"]];
.t.check["the catalog gives every persisted table to role wdb in every process (GW, RDB, WDB)"; {all x~\:T!count[T]#`wdb}; {.t.at[x; "T!.catalog.owner each T:`energy`weather`weatherHeatIndex"]} each (GW_PORT; RDB_PORT; WDB_PORT)];
.t.check["role rdb owns nothing"; {0=count x}; .t.at[RDB_PORT; ".catalog.owned`rdb"]];
.t.check["catalog places energy on idb in every process"; {`idb in x}; gwh ".catalog.placement`energy"];
.t.check["staging table still excluded"; {not `energyRaw in key x}; .t.q[`rdb; "tables[]!count each value each tables[]"]];
.t.check["the saver fence names the running WDB"; {any x like "pid=",string .t.pidAt WDB_PORT}; @[read0; hsym `$IDB_DIR,"/.saver"; ()]];
.t.check["the saver lease under the HDB root is one generation, the WDB's: its pid, the epoch of its claim"; {(1=count x 0) and (any x[1] like "pid=",string .t.pidAt WDB_PORT) and (string[first x 0]~"wdb.",-10#"0000000000",string tph ".u.wdb.epoch") and (tph ".u.wdb.epoch")~.t.at[WDB_PORT; ".wdb.leaseGen"]}; .t.lease[]];

// ── Phase 3: flushes ─────────────────────────────────────────────────────
.t.section "Phase 3: flushes (rdb + idb counts every row once)";
D:.t.day[];
.t.check["a flush lands on the IDB within 150s (FLUSH_INTV_MIN=1; the WDB also marks at once on start)"; {x}; .t.waitFor[{0<.t.cnt`idb}; 150]];
.t.check["int-partitions are committed under IDB_DIR/stage/<date>, named <seq>_<lo>_<hi>"; {(0<count x) and all {p:"_" vs x; (3=count p) and (10=count first p) and not any null "J"$p} each string x}; .t.parts D];
.t.check["no pre-1.5 staging files (today/, .watermark, .today-date, .final-flushed)"; {not any x in `today`.watermark,`$(".today-date";".final-flushed")}; key hsym `$IDB_DIR];
.t.check["nothing is left under wip/ between flushes"; {x}; .t.waitFor[{0=count @[key; hsym `$IDB_DIR,"/wip"; {()}]}; 5]];
.t.check["weatherHeatIndex flushed too"; {0<x}; .t.q[`idb; "count weatherHeatIndex"]];
{[k]
    .t.feed[]; system "sleep 3"; .t.freeze[];
    lc:.t.logCounts .t.log[];
    .t.check["flush ",string[k],": before it, rdb + idb equals the TP log, table by table"; {x~y}[lc]; .t.today[]];
    ib:.t.counts`idb;
    .t.check["flush ",string[k],": the WDB flushed up to the TP's index"; {x}; .t.flush[]];
    .t.check["flush ",string[k],": after it, the rdb tier holds nothing and the idb tier the whole day"; {x}; .t.waitFor[{[lc;u] (all 0=.t.counts`rdb) and lc~.t.counts`idb}[lc]; 10]];
    .t.check["flush ",string[k],": the idb tier never shrinks"; {all x>=y}[.t.counts`idb]; ib];
 } each 1 2 3;
.t.check["the partitions of the day are contiguous from 0 to the TP's index"; {x~1b}; .t.at[WDB_PORT; ".wdb.contiguous[.wdb.date] and (.wdb.wmark .wdb.date)=.wdb.W"]];
.t.check["the WDB holds nothing in memory after a flush with the feed frozen"; {x~0}; .t.at[WDB_PORT; ".wdb.i.rowsInMemory[]"]];

// ── Phase 4: api-test ────────────────────────────────────────────────────
.t.section "Phase 4: core api-test.q";
.t.feed[];
.t.check["api-test.q passed with three tiers"; {x}; .t.runScript["q ",.ra.core,"/tests/api-test.q -gwPort ",string[GW_PORT]," -procName api-test"]];

// ── Phase 5: restarts mid-day ────────────────────────────────────────────
.t.section "Phase 5: restarts mid-day";
epoch0:tph ".u.wdb.epoch";
wpid:.t.pidAt WDB_PORT;
system "kill -9 ",string wpid;                                  / the WDB dies with rows still arriving
.t.check["the TP notices the saver is gone and keeps its epoch"; {x}; .t.waitFor[{(null tph ".u.wdb.h") and epoch0=tph ".u.wdb.epoch"}; 10]];
system "sleep 3";
.t.check["while the WDB is down the RDB keeps every un-flushed row (nothing is shed)"; {x>0}; .t.cnt`rdb];
system .ra.core,"/scripts/restart.sh WDB",envArg;
.t.check["the restarted WDB registers again, above the old epoch"; {x}; .t.waitFor[{(not null tph ".u.wdb.h") and epoch0<tph ".u.wdb.epoch"}; 30]];
.t.check["... and holds a new lease generation (its new epoch); the dead WDB's is gone"; {(1=count x 0) and (any x[1] like "pid=",string .t.pidAt WDB_PORT) and string[first x 0]~"wdb.",-10#"0000000000",string tph ".u.wdb.epoch"}; .t.lease[]];
.t.freeze[];
lc:.t.logCounts .t.log[];
.t.check["WDB restart: the WDB flushed up to the TP's index again"; {x}; .t.flush[]];
.t.check["WDB restart: rdb + idb still equals the TP log (no loss, no duplicate), all of it on the idb tier"; {x}; .t.waitFor[{[lc;u] (all 0=.t.counts`rdb) and lc~.t.counts`idb}[lc]; 15]];
.t.check["WDB restart: the staging is still contiguous"; {x~1b}; .t.at[WDB_PORT; ".wdb.contiguous .wdb.date"]];

idbBefore:.t.counts`idb;
system .ra.core,"/scripts/restart.sh IDB",envArg; system "sleep 3"; gwh ".kxgw.reconnect[]";
.t.check["IDB restart: the cold start reloads every flushed int-partition of the day"; {x~idbBefore}; .t.counts`idb];
.t.check["IDB restart: it serves the TP's day"; {x~D}; .t.at[IDB_PORT; ".idb.date"]];

.t.feed[]; system "sleep 3"; .t.freeze[];
lc:.t.logCounts .t.log[];
system .ra.core,"/scripts/restart.sh RDB",envArg; system "sleep 3"; gwh ".kxgw.reconnect[]";
.t.check["query RDB restart: it re-registered as a reader"; {x}; .t.waitFor[{1=count tph ".u.wdb.readers"}; 15]];
.t.check["query RDB restart: the counting replay kept only the un-flushed rows: rdb + idb equals the TP log"; {x}; .t.waitFor[{[lc;u] lc~.t.today[]}[lc]; 15]];
.t.check["query RDB restart: it holds rows (the tail since the last flush), not the whole day"; {(x>0) and x<lc`energy}; .t.cnt`rdb];
.t.check["query RDB restart: the load it asked of the IDB after its replay (asynchronously) was confirmed: nothing waits, nothing to tell again"; {x}; .t.waitFor[{(();0b;0)~.t.at[RDB_PORT; "(.rdb.q.idbWait; .rdb.q.idbStale; .rdb.q.idbLate)"]}; 10]];

// ── Phase 6: a forced end of day ─────────────────────────────────────────
.t.section "Phase 6: forced end of day";
// A partition another writer created with ONE table (B1). The sym file is not touched: the
// empty sym column is enumerated against the domain already on disk.
FD:2021.06.01;
sym:get ` sv hsym[`$HDB_DIR],`sym;
(` sv hsym[`$HDB_DIR],(`$string FD),`energy,`) set update sym:`sym$sym from .t.q[`rdb; "0#energy"];
.t.check["foreign one-table partition in place before EOD"; {not ()~x}; key ` sv hsym[`$HDB_DIR],(`$string FD),`energy];
closing:.t.logCounts oldLog:.t.log[];
closingTotal:(.t.q[`rdb; "first exec consumption from select sum consumption from energy"])+.t.q[`idb; "first exec consumption from select sum consumption from energy"];
tph ".u.endofday[]";
.t.check["TP rotated its daily log"; {not x~oldLog}; tph ".u.L"];
.t.check["the WDB closed the day: closure record written, complete=1, by wdb"; {x}; .t.waitFor[{c:.t.closure D; (any c like "complete=1") and any c like "by=wdb"}; 30]];
.t.check["HDB row counts equal the closed day's TP log, table by table"; {x}; .t.waitFor[{closing~.t.hdbDay D}; 15]];
.t.check["HDB consumption sum matches closing rdb + idb"; {1e-8>abs[x-closingTotal]%1f|abs closingTotal};
    .t.q[`hdb; "first exec consumption from select sum consumption from energy where date=",string D]];
.t.check["the closure record carries the day's message count and rows"; {(any x like "msgs=[0-9]*") and ("energy:",string closing`energy) in "," vs 5_first x where x like "rows=*"}; .t.closure D];
.t.check["each table of the day carries the WDB's .owner marker, complete"; {(any x like "role=wdb") and any x like "complete=1"}; @[read0; hsym `$HDB_DIR,"/",string[D],"/energy/.owner"; ()]];
.t.check["rdb tier empty after EOD"; {0=x}; .t.cnt`rdb];
.t.check["idb tier empty after EOD, serving the new day"; {(0=x 0) and (D+1)~x 1}; (.t.cnt`idb; .t.at[IDB_PORT; ".idb.date"])];
.t.check["the closed day's staging is deleted"; {0=count x}; .t.parts D];
.t.check["the TP has no unacknowledged day and reports the date closed"; {x}; .t.waitFor[{(0=count tph ".u.wdb.unacked") and D in tph ".u.wdb.closed"}; 10]];
.t.check["the RDB released its hold"; {x}; .t.waitFor[{0=.t.at[RDB_PORT; "count .rdb.held"]}; 10]];
.t.check["the WDB is idle on the new day"; {(x[`state]=`idle) and (x[`date]=D+1) and 0=count x`unclosed}; .t.at[WDB_PORT; ".wdb.status[]"]];
.t.check["HDB energy has exactly one date column"; {1=sum `date=x}; .t.q[`hdb; "cols energy"]];
.t.check["the merge filled the foreign partition: count weather on hdb answers (B1)"; {-7h=type x}; .t.q[`hdb; "count weather"]];
.t.check["the foreign date answers for the tables the merge never wrote there (empty, no error)"; {all 0=x};
    {.t.q[`hdb; "count select from ",string[x]," where date=",string FD]} each `weather`weatherHeatIndex];
.t.check["empty stubs written on disk for the foreign date"; {all x}; {not ()~key ` sv hsym[`$HDB_DIR],(`$string FD),x} each `weather`weatherHeatIndex];
.t.check["the HDB did not load the build area or the closure records as data"; {x~0b}; .t.q[`hdb; "any (string key `.) like \"*closed*\""]];

// ── Phase 7: the WDB down across a forced end of day ─────────────────────
.t.section "Phase 7: WDB down across a forced end of day";
D2:.t.day[];
.t.feed[]; system "sleep 3"; .t.freeze[];
.t.check["a flush on the new day"; {x}; .t.flush[]];
.t.feed[]; system "sleep 3"; .t.freeze[];                        / an un-flushed tail on top of the flushed rows
closing2:.t.logCounts .t.log[];
tail:.t.counts`rdb;
.t.check["the day has flushed rows and an un-flushed tail"; {(0<x 0) and 0<x 1}; (.t.cnt`idb; .t.cnt`rdb)];
system "kill -9 ",string .t.pidAt WDB_PORT;
.t.check["the saver is gone"; {x}; .t.waitFor[{null tph ".u.wdb.h"}; 10]];
tph ".u.endofday[]"; system "sleep 2";
.t.check["nobody saved the day: no closure record, no HDB rows for it"; {(()~x 0) and all 0=x 1}; (.t.closure D2; .t.hdbDay D2)];
.t.check["the RDB holds its un-flushed tail for the closed day"; {x~1}; .t.at[RDB_PORT; "count .rdb.held"]];
.t.check["the held tail is the un-flushed rows, not the whole day"; {x~tail`energy}; .t.at[RDB_PORT; "count .rdb.held[",string[D2],"]`energy"]];
.t.check["the TP records the day as unacknowledged"; {D2 in x}; tph "key .u.wdb.unacked"];
.t.check["the IDB stopped serving the closed day at once (told by the RDB): D6"; {(0=x 0) and (D2+1)~x 1}; (.t.cnt`idb; .t.at[IDB_PORT; ".idb.date"])];
.t.check["the staging of the closed day is still there, unsealed"; {(0<count x) and not any (string x) like "*_end"}; .t.parts D2];
// the supervision path: monitor.sh (when run) relaunches the dead WDB through the component hooks
.t.check["core/scripts/monitor.sh reports the WDB dead and relaunches it"; {x}; .t.runScript[.ra.core,"/scripts/monitor.sh",envArg," > ",getenv[`PROCESS_LOG_DIR],"/monitor.out 2>&1; grep -q 'DEAD.*WDB' ",getenv[`PROCESS_LOG_DIR],"/monitor.out && grep -q 'Restarted 1 process' ",getenv[`PROCESS_LOG_DIR],"/monitor.out"]];
.t.check["the WDB recovered the day from its TP log: closure record complete=1"; {x}; .t.waitFor[{any (.t.closure D2) like "complete=1"}; 60]];
.t.check["HDB row counts equal that day's TP log, table by table (staged rows + the replayed tail, each once)"; {x}; .t.waitFor[{closing2~.t.hdbDay D2}; 15]];
.t.check["it registered and the TP relayed the confirmation: the RDB released its hold"; {x}; .t.waitFor[{(not null tph ".u.wdb.h") and (0=.t.at[RDB_PORT; "count .rdb.held"]) and 0=count tph ".u.wdb.unacked"}; 30]];
.t.check["the closed day's staging is deleted"; {0=count x}; .t.parts D2];
.t.check["the WDB is on the TP's day with nothing unclosed"; {(x[`date]=.t.day[]) and (x`registered) and 0=count x`unclosed}; .t.at[WDB_PORT; ".wdb.status[]"]];
.t.feed[]; system "sleep 3"; .t.freeze[];
lc:.t.logCounts .t.log[];
.t.check["the new day flows: flush, then rdb + idb equals the TP log"; {x}; .t.flush[] and .t.waitFor[{[lc;u] lc~.t.today[]}[lc]; 15]];

// ── Phase 8: REST suite ──────────────────────────────────────────────────
.t.section "Phase 8: rest-test.q with -tiers";
.t.feed[];
.t.check["rest-test.q passed"; {x}; .t.runScript["q ",.ra.core,"/tests/rest-test.q -gwPort ",string[GW_PORT]," -tiers rdb,idb,hdb 2>&1"]];

fhh (system;"t ",string originalTimer);
hclose each (gwh;tph;fhh);
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
