// End-to-end test — core + intraday-writedown + query-scaling (-m 1): one saver, disjoint tiers
// on every query path, an end of day that reaches every HDB.
//
// The composition has ONE saver, the WDB (a standalone process of intraday-writedown, outside
// the RDB election), and two query RDBs on one TP: the core RDB (procName RDB, -role query:
// the GW's own rdb tier) and a replica (RDB_0, -role follower, given rdb-query.q through -ext
// by the intraday-writedown hooks: the worker's rdb peer). Both shed on the cuts the TP relays,
// so a worker's rdb tier is the un-flushed rows, never the rows the idb tier also holds. The
// TP is in saver mode (.u.eodOwner is `saver): query-scaling's election elects, promotes and
// demotes nobody; at end of day every RDB holds its tail until the WDB confirms; a day the WDB
// misses is rebuilt by it from the TP log when it returns.
//
// The oracle for "every row once" is the tickerplant log (the feed frozen while it is read).
//
//   Phase 1  — registry: two query RDBs, nobody leads, the WDB is the registered saver,
//              tp_leader_present is 1 because a saver is registered; the replica sheds on the
//              cuts: its rows equal the core RDB's, and `all through the router counts every
//              row once
//   Phase 2  — scale.sh up 1: the new HDB_1 is added to the WDB's reload list (.wdb.addHdb);
//              a forced end of day: the HDB, HDB_0 and the new HDB_1 all see the date, every
//              RDB releases its hold, nobody saved from an RDB
//   Phase 3  — the WDB down at an end of day: both RDBs hold their tails, nothing is written,
//              nobody is elected; the WDB returns, rebuilds the day from its TP log, every HDB
//              sees it, the holds are released
//   Phase 4  — restart.sh RDB_0: a reader again, sheds again, `all exact
//   Phase 5  — restart.sh TP: the WDB and both RDBs re-register, still nobody leads, the
//              flush carries on
//
// Usage: q components/query-scaling/tests/composition-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile /abs/path]
// Reads QR_PORT, PARALLEL_PORT_RANGE_START, RDB_PORT, HDB_PORT, IDB_PORT, WDB_PORT,
// IDB_DIR, HDB_DIR, PROCESS_LOG_DIR from the environment.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort]; TP_PORT:"I"$first CLI_ARGS[`tpPort]; FH_PORT:"I"$first CLI_ARGS[`fhPort];
BASE:"I"$getenv`PARALLEL_PORT_RANGE_START; RDB_PORT:"I"$getenv`RDB_PORT; HDB_PORT:"I"$getenv`HDB_PORT;
IDB_PORT:"I"$getenv`IDB_PORT; WDB_PORT:"I"$getenv`WDB_PORT; IDB_DIR:getenv`IDB_DIR; HDB_DIR:getenv`HDB_DIR;
LOGDIR:getenv`PROCESS_LOG_DIR;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
if[any null (BASE;RDB_PORT;IDB_PORT;WDB_PORT); -2 "PARALLEL_PORT_RANGE_START, RDB_PORT, IDB_PORT and WDB_PORT must be set"; exit 2];
R0_PORT:BASE; H0_PORT:BASE+1; H1_PORT:BASE+4;

.t.pass:0; .t.fail:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok; [.log.info["[PASS] ",name]; .t.pass+:1; -1 "PASS ",name];
          [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]];
 };
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
.t.pidAt:{[p] h:@[hopen; (`$"::",string p; 2000); {0Ni}]; if[null h; :0N]; pid:@[h; ".z.i"; {0N}]; @[hclose; h; {}]; pid};
.t.killPids:{[pids] {system "kill -9 ",string x} each pids where not null pids};
.t.restart:{[n] system .ra.core,"/scripts/restart.sh ",n,envArg};
.t.run:{[cmd] @[{system x; 1b}; cmd; {0b}]};
// one-shot query of a process by port (0N when it is down)
.t.at:{[p;q] h:@[hopen; (`$"::",string p; 2000); {0Ni}]; if[null h; :0N]; r:@[h; q; {0N}]; @[hclose; h; {}]; r};
.t.cnt:{[p] .t.at[p; "count energy"]};
.t.reg:{[] select procName, leader, role, priority, ready from 0!tph ".u.RDB_CONNECTIONS" where alive};
.t.leader:{[] exec procName from .t.reg[] where leader};
// does any log matching glob contain pat? (grep -l exits 1 on no match -> 'os, trapped). Process
// logs are <procName>_<datetime>.log: "RDB_2*.log" is the core RDB's only, "RDB_0_*.log" the replica's.
.t.logHas:{[glob;pat] 0<count @[system; "grep -l ",pat," ",LOGDIR,"/",glob," 2>/dev/null"; {()}]};
.t.freeze:{[] fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 1.5"};
.t.feed:{[] fhh "system\"t 1000\""};
.t.day:{[] tph ".u.d"};
// energy rows in a TP log (the oracle)
.t.logCount:{[f] LC::0; upd::{[t;x] if[t=`energy; LC+:$[0>type first x; 1; count first x]]}; -11!f; LC};
.t.hdbDay:{[p;d] .t.at[p; "count select from energy where date=",string d]};
.t.closure:{[d] f:hsym `$HDB_DIR,"/closed$/",string d; $[()~key f; (); read0 f]};
.t.parts:{[d] @[key; hsym `$IDB_DIR,"/stage/",string d; {()}]};
.t.metric:{[nm] tph ({[nm] first exec mval from .metrics.collectors[`tpLeader][] where mname=nm}; nm)};
.t.all:{[] gwh (`.kxgw.query; `all; "count energy")};                   / through the router: QR -> QP_0 -> its rdb/idb/hdb peers
.t.allDict:{[] gwh (`.kxgw.query; `all; `rdb`idb`hdb!3#enlist "count energy")};   / the form .api.query sends (placed tiers)
// Ask the WDB for a cut now and wait until the TP has seen the flush reported at or past its index
.t.flush:{[]
    i:tph ".u.wdb.idx[]";
    .t.at[WDB_PORT; ".wdb.i.mark[]"];
    .t.waitFor[{[i;u] (tph ".u.wdb.flushedTo")[1]>=i}[i]; 15]
 };
.t.saverUp:{[] (not null tph ".u.wdb.h") and `idle~tph ".u.wdb.state"};

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP"]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH"]; exit 1}];
originalTimer:fhh "system\"t\"";
.t.feed[];

// ── Phase 1: registry and roles; the replica sheds; `all is exact ────────
.t.section "Phase 1: one saver, two query RDBs, nobody leads; the replica sheds; `all through the router";
.t.check["the WDB registered as the saver"; {x}; .t.waitFor[.t.saverUp; 30]];
.t.check["both RDBs are registered and ready: RDB and RDB_0"; {x}; .t.waitFor[{r:.t.reg[]; ((asc r`procName)~`RDB`RDB_0) and all r`ready}; 20]];
reg:.t.reg[];
.t.check["roles recorded: query and follower; neither has a priority (the replica loaded rdb-query.q through -ext)"; {((exec role from `procName xasc x)~`query`follower) and all null x`priority}; reg];
.t.check["nobody leads: saver mode elects nobody"; {0=count x}; .t.leader[]];
.t.check["MAIN_FLAG is 0b on both RDBs"; {x~00b}; {.t.at[x; "MAIN_FLAG"]} each (RDB_PORT; R0_PORT)];
.t.check["the TP never looked for a leader (no 'No eligible RDB' line)"; {not x}; .t.logHas["TP*.log"; "'No eligible RDB'"]];
.t.check["both RDBs are readers of cuts"; {2=count x}; tph ".u.wdb.readers"];
.t.check["tp_leader_present is 1 because a saver is registered; tp_eod_pending and tp_eod_unconfirmed are 0"; {x~(1b;0b;0b)}; .t.metric each `tp_leader_present`tp_eod_pending`tp_eod_unconfirmed];
.t.check["the WDB's reload list is the base HDB and the worker HDB (RDB_HDB_PORTS)"; {x~string (HDB_PORT; H0_PORT)}; .t.at[WDB_PORT; ".wdb.hdbs`port"]];
.t.check["the replica has data within 20s"; {x}; .t.waitFor[{0<.t.cnt[R0_PORT]+.t.cnt IDB_PORT}; 20]];
.t.feed[]; system "sleep 3"; .t.freeze[];
lc:.t.logCount tph ".u.L";
.t.check["before a flush the replica and the core RDB hold the same rows"; {x}; .t.waitFor[{.t.cnt[RDB_PORT]=.t.cnt R0_PORT}; 10]];
.t.check["rdb + idb equals the TP log on the worker path"; {x=lc}; .t.cnt[R0_PORT]+.t.cnt IDB_PORT];
.t.check["a flush"; {x}; .t.flush[]];
.t.check["the replica shed on the cut like the core RDB: both empty, the idb tier holds the day"; {x}; .t.waitFor[{[lc;u] (0=.t.cnt RDB_PORT) and (0=.t.cnt R0_PORT) and lc=.t.cnt IDB_PORT}[lc]; 10]];
.t.check["`all through the router is keyed by every tier"; {(99h=type x) and (asc key x)~`hdb`idb`rdb}; .t.all[]];
.t.check["... and counts every row of today exactly once (rdb + idb = the TP log)"; {x}; .t.waitFor[{[lc;u] a:.t.all[]; lc=a[`rdb]+a`idb}[lc]; 10]];
.t.check["... the per-tier dictionary form (.api.query's placed tiers) agrees"; {x}; .t.waitFor[{(sum value .t.allDict[])=sum value .t.all[]}; 10]];
.t.feed[]; system "sleep 3"; .t.freeze[];
lc:.t.logCount tph ".u.L";
.t.check["with an un-flushed tail the worker path is still exact: replica tail + idb = the TP log"; {x}; .t.waitFor[{[lc;u] (0<.t.cnt R0_PORT) and lc=.t.cnt[R0_PORT]+.t.cnt IDB_PORT}[lc]; 10]];

// ── Phase 2: scale up, then an end of day that reaches every HDB ─────────
.t.section "Phase 2: scale.sh up 1, forced end of day: every HDB sees the date";
scaleOut:@[system; .ra.home,"/components/query-scaling/scripts/scale.sh up 1",envArg," 2>&1"; {enlist "FAILED: ",x}];
.t.check["scale.sh up 1 succeeds"; {any x like "Scaling workers 1 -> 2"}; scaleOut];
.t.check["scale.sh registered HDB_1 with the saver (the WDB), not with an RDB"; {any x like "*Registered HDB_1 with the saver (WDB)*"}; scaleOut];
.t.check["the WDB's reload list now carries HDB_1"; {x}; .t.waitFor[{(string H1_PORT) in .t.at[WDB_PORT; ".wdb.hdbs`port"]}; 10]];
.t.check["HDB_1 is up"; {x}; .t.waitFor[{not null .t.pidAt H1_PORT}; 15]];
.t.check["the new replica RDB_1 registered as a reader"; {x}; .t.waitFor[{3=count tph ".u.wdb.readers"}; 20]];
d:.t.day[]; closing:.t.logCount tph ".u.L";
tph ".u.endofday[]";
.t.check["the WDB closed the day: closure record complete=1"; {x}; .t.waitFor[{any (.t.closure d) like "complete=1"}; 30]];
.t.check["the HDB holds the day exactly as the TP logged it"; {x}; .t.waitFor[{closing=.t.hdbDay[HDB_PORT; d]}; 15]];
.t.check["HDB_0 reloaded too"; {x}; .t.waitFor[{closing=.t.hdbDay[H0_PORT; d]}; 10]];
.t.check["and so did HDB_1, added at runtime"; {x}; .t.waitFor[{closing=.t.hdbDay[H1_PORT; d]}; 10]];
.t.check["every RDB released its hold and is empty"; {x}; .t.waitFor[{all 0={.t.at[x; "(count .rdb.held)+count energy"]} each (RDB_PORT; R0_PORT)}; 10]];
.t.check["the IDB is empty and on the new day"; {(0=x 0) and (d+1)~x 1}; (.t.cnt IDB_PORT; .t.at[IDB_PORT; ".idb.date"])];
.t.check["no RDB saved, or was asked to: no leader save line in any RDB log"; {not x}; .t.logHas["*RDB*.log"; "'as leader'"]];
.t.check["no RDB recorded a failed save"; {all null x}; {.t.at[x; ".rdb.eodFailed"]} each (RDB_PORT; R0_PORT)];
.t.check["the TP has nothing unacknowledged; nobody was elected"; {(0=count tph ".u.wdb.unacked") and 0=count .t.leader[]}; ::];
.t.check["`all through the router after the end of day: rdb and idb empty"; {x}; .t.waitFor[{a:.t.all[]; (0=a`rdb) and 0=a`idb}; 10]];

// ── Phase 3: the WDB is down at end of day ───────────────────────────────
.t.section "Phase 3: WDB down at end of day: held by every RDB; on return it closes the day from the TP log";
d2:.t.day[];
.t.feed[]; system "sleep 3"; .t.freeze[];
.t.check["a flush on the new day"; {x}; .t.flush[]];
.t.feed[]; system "sleep 3"; .t.freeze[];
closing2:.t.logCount tph ".u.L"; tail:.t.cnt RDB_PORT;
.t.check["the tail is real and so is the staging; the replica holds the same tail"; {(0<tail) and (0<count .t.parts d2) and tail=.t.cnt R0_PORT}; ::];
.t.killPids enlist .t.pidAt WDB_PORT;
.t.check["the saver is gone; tp_leader_present drops to 0; nobody is promoted in its place"; {x}; .t.waitFor[{(null tph ".u.wdb.h") and (0b~.t.metric`tp_leader_present) and 0=count .t.leader[]}; 10]];
tph ".u.endofday[]"; system "sleep 2";
.t.check["both RDBs hold their tails, nothing is written"; {(x~1 1) and (()~.t.closure d2) and 0=.t.hdbDay[HDB_PORT; d2]}; {.t.at[x; "count .rdb.held"]} each (RDB_PORT; R0_PORT)];
.t.check["the TP logged the end of day with no saver and keeps the day unacknowledged"; {x}; .t.logHas["TP*.log"; "'with NO saver registered'"] and d2 in tph "key .u.wdb.unacked"];
.t.check["still nobody leads and no RDB was told to save"; {(0=count .t.leader[]) and x~00b}; {.t.at[x; "MAIN_FLAG"]} each (RDB_PORT; R0_PORT)];
.t.check["the IDB stopped serving the closed day"; {0=x}; .t.cnt IDB_PORT];
.t.restart "WDB";
.t.check["the WDB returns, rebuilds the day from its TP log and closes it complete"; {x}; .t.waitFor[{any (.t.closure d2) like "complete=1"}; 60]];
.t.check["that day reached the HDB COMPLETE: the staged int-partitions plus the tail replayed from the log"; {x}; .t.waitFor[{closing2=.t.hdbDay[HDB_PORT; d2]}; 15]];
.t.check["HDB_0 has the day too (the restarted WDB got RDB_HDB_PORTS)"; {x}; .t.waitFor[{closing2=.t.hdbDay[H0_PORT; d2]}; 10]];
.t.check["the WDB registered and the TP relayed the confirmation: both RDBs released their holds"; {x}; .t.waitFor[{.t.saverUp[] and all 0={.t.at[x; "count .rdb.held"]} each (RDB_PORT; R0_PORT)}; 30]];
.t.check["the recovery was logged by the WDB"; {x}; .t.logHas["WDB_*.log"; "'Recovering ",string[d2]," from its TP log'"]];
.t.check["tp_leader_present is 1 again"; {1b~x}; .t.metric`tp_leader_present];

// ── Phase 4: a replica restart ───────────────────────────────────────────
.t.section "Phase 4: restart.sh RDB_0 — a reader again, sheds again, `all exact on the new day";
.t.feed[]; system "sleep 3"; .t.freeze[];
.t.check["a flush on the new day"; {x}; .t.flush[]];
.t.feed[]; system "sleep 3"; .t.freeze[];
lc:.t.logCount tph ".u.L";
.t.restart "RDB_0";
.t.check["the replica is back: ready, a follower with no priority and no flag"; {x}; .t.waitFor[{r:.t.reg[]; (`RDB_0 in r`procName) and (exec first ready from r where procName=`RDB_0) and (null exec first priority from r where procName=`RDB_0) and not exec first leader from r where procName=`RDB_0}; 20]];
.t.check["its counting replay kept only the un-flushed rows: replica tail + idb = the TP log"; {x}; .t.waitFor[{[lc;u] lc=.t.cnt[R0_PORT]+.t.cnt IDB_PORT}[lc]; 15]];
.t.check["the restarted replica holds what the core RDB holds"; {x}; .t.waitFor[{.t.cnt[RDB_PORT]=.t.cnt R0_PORT}; 10]];
.t.check["`all through the router counts the new day once"; {x}; .t.waitFor[{[lc;u] a:.t.all[]; lc=a[`rdb]+a`idb}[lc]; 15]];

// ── Phase 5: a TP restart ────────────────────────────────────────────────
.t.section "Phase 5: restart.sh TP";
epoch:tph ".u.wdb.epoch";
hclose tph;
.t.restart "TP";
.t.check["TP is back"; {x}; .t.waitFor[{tph::hopen `$"::",string TP_PORT; 1b}; 15]];
.t.check["every RDB re-registered and is ready"; {x}; .t.waitFor[{r:.t.reg[]; (all `RDB`RDB_0 in r`procName) and all r`ready}; 25]];
.t.check["the WDB re-registered above its old epoch (the TP forgot it; the WDB's fence did not)"; {x}; .t.waitFor[{.t.saverUp[] and epoch<tph ".u.wdb.epoch"}; 25]];
.t.check["still nobody leads"; {(0=count .t.leader[]) and x~00b}; {.t.at[x; "MAIN_FLAG"]} each (RDB_PORT; R0_PORT)];
.t.check["after the TP restart the day is still counted once: rdb + idb = the TP log"; {x}; .t.waitFor[{lc:.t.logCount tph ".u.L"; lc=.t.cnt[RDB_PORT]+.t.cnt IDB_PORT}; 20]];
.t.feed[]; system "sleep 3"; .t.freeze[];
.t.check["the flush carries on after the TP restart"; {x}; .t.flush[]];
.t.check["... and both RDBs shed on it"; {x}; .t.waitFor[{(0=.t.cnt RDB_PORT) and 0=.t.cnt R0_PORT}; 10]];

fhh (system;"t ",string originalTimer);
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
