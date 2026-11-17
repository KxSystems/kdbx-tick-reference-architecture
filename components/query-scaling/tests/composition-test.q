// End-to-end test — core + intraday-writedown + query-scaling (-m 1): one saver, disjoint tiers
// on every path, and who saves a day in every order of failure and return. Run against a
// disposable stack with FLUSH_INTV_MIN=1 and a 1-second feed, as tests/run_composition_e2e.py does.
//
// The composition has three RDB roles on one TP: the writedown RDB (procName RDB, -role
// writedown, end-of-day priority 0: flushes to the IDB and merges at end of day), the chained
// RDB (CHAINED_RDB, priority null: serves the GW's rdb tier, holds the un-flushed tail, never
// saves) and a replica (RDB_0, -role follower, given rdb-chained.q through -ext by the
// intraday-writedown hooks: it sheds on the watermark like the chained RDB, so a worker's rdb
// tier is the same un-flushed tail and `all through the router never counts a flushed row on
// both rdb and idb; it registers ineligible, priority null). Exactly one process ever saves a
// date — the writedown RDB — and a day it misses waits for it: the TP holds it on every RDB,
// re-issues it when the writedown RDB returns, and the writedown RDB merges that day's staged
// int-partitions with the un-flushed tail it recovers from the day's TP log (.rdb.eodPast).
//
// Covers:
//   Phase 1  — registry: roles, priorities, readiness, the writedown RDB leads, the chained RDB
//              and the replica are ineligible; a flush stamps the staging with the TP's day;
//              the replica sheds to the watermark; `all through the router counts every row
//              once (atom and dictionary forms)
//   Phase 2  — kill the writedown RDB, return it: nobody is promoted meanwhile, the returned
//              writedown RDB is elected and keeps flushing; the end of day is saved once (by
//              it), confirmed, every holder released, staging cleared; `all after the day
//   Phase 3  — kill the writedown RDB and close the day without it: the chained RDB and the
//              replica hold their tails, nothing is written; the returning writedown RDB moves
//              the stale staging aside, is told to save the pending day and writes it COMPLETE
//              (staged int-partitions + the tail recovered from the TP log)
//   Phase 4  — a replica restart re-registers ineligible and sheds; `all stays exact on the new day
//   Phase 5  — a TP restart in the middle re-derives the same leader (the writedown RDB)
//
// Usage (from project root, env from the harness):
//   q components/query-scaling/tests/composition-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile /abs/path]
// Reads QR_PORT, PARALLEL_PORT_RANGE_START, RDB_PORT, HDB_PORT, IDB_PORT, CHAINED_RDB_PORT,
// IDB_DIR, HDB_DIR, PROCESS_LOG_DIR from the environment.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort]; TP_PORT:"I"$first CLI_ARGS[`tpPort]; FH_PORT:"I"$first CLI_ARGS[`fhPort];
BASE:"I"$getenv`PARALLEL_PORT_RANGE_START; RDB_PORT:"I"$getenv`RDB_PORT; HDB_PORT:"I"$getenv`HDB_PORT;
IDB_PORT:"I"$getenv`IDB_PORT; CRDB_PORT:"I"$getenv`CHAINED_RDB_PORT; IDB_DIR:getenv`IDB_DIR; HDB_DIR:getenv`HDB_DIR;
LOGDIR:getenv`PROCESS_LOG_DIR;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
if[any null (BASE;RDB_PORT;IDB_PORT;CRDB_PORT); -2 "PARALLEL_PORT_RANGE_START, RDB_PORT, IDB_PORT and CHAINED_RDB_PORT must be set"; exit 2];
R0_PORT:BASE; H0_PORT:BASE+1;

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
// one-shot query of a process by port (0N / () when it is down)
.t.at:{[p;q] h:@[hopen; (`$"::",string p; 2000); {0Ni}]; if[null h; :0N]; r:@[h; q; {0N}]; @[hclose; h; {}]; r};
.t.cnt:{[p] .t.at[p; "count energy"]};
.t.reg:{[] select procName, leader, role, priority, ready from 0!tph ".u.RDB_CONNECTIONS" where alive};
.t.leader:{[] exec procName from .t.reg[] where leader};
// does any log matching glob contain pat? (grep -l exits 1 on no match -> 'os, trapped; q's system
// does not capture the output of a compound "cmd; true", so no shell-level fallback). Process
// logs are <procName>_<datetime>.log: "RDB_2*.log" is the writedown RDB's only, "RDB_0_*.log" the replica's.
.t.logHas:{[glob;pat] 0<count @[system; "grep -l ",pat," ",LOGDIR,"/",glob," 2>/dev/null"; {()}]};
.t.freeze:{[] fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 1"};
.t.feed:{[] fhh "system\"t 1000\""};
.t.hdb:{[] .t.cnt HDB_PORT};
.t.staged:{[] @[key; hsym `$IDB_DIR,"/today"; {()}]};
.t.stamp:{[] @[get; hsym `$IDB_DIR,"/.today-date"; 0Nd]};
.t.all:{[] gwh (`.kxgw.query; `all; "count energy")};                   / through the router: QR -> QP_0 -> its rdb/idb/hdb peers
.t.allDict:{[] gwh (`.kxgw.query; `all; `rdb`idb`hdb!3#enlist "count energy")};   / the form .api.query sends (placed tiers)
.t.today:{[] .t.cnt[CRDB_PORT]+.t.cnt IDB_PORT};                      / the whole day: un-flushed tail + flushed rows
// `all counts every row once: rdb + idb is the day, hdb is the HDB (the feed must be frozen)
.t.allExact:{[] a:.t.all[]; ((a[`rdb]+a[`idb])=.t.today[]) and a[`hdb]=.t.hdb[]};

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP"]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH"]; exit 1}];
originalTimer:fhh "system\"t\"";
.t.feed[];

// ── Phase 1: registry and roles; the replica sheds; `all is exact ────────
.t.section "Phase 1: registry, roles, priorities; the replica sheds; `all through the router";
.t.check["the replica has data within 20s"; {x}; .t.waitFor[{0<.t.cnt R0_PORT}; 20]];
.t.check["every RDB is ready: writedown RDB, CHAINED_RDB, RDB_0"; {x}; .t.waitFor[{r:.t.reg[]; (3=count r) and all r`ready}; 15]];
reg:.t.reg[];
.t.check["the writedown RDB leads at priority 0"; {((exec procName from x where leader)~enlist `RDB) and (exec first priority from x where procName=`RDB)=0}; reg];
.t.check["the chained RDB and the replica are ineligible (null priority): the replica loaded rdb-chained.q through -ext"; {all null exec priority from x where procName in `CHAINED_RDB`RDB_0}; reg];
.t.check["roles recorded: writedown, chained, follower"; {(exec role from x where procName in `RDB`CHAINED_RDB`RDB_0)~`chained`writedown`follower}; `procName xasc reg];
.t.check["MAIN_FLAG: writedown 1b, chained 0b, replica 0b"; {x~100b}; {.t.at[x; "MAIN_FLAG"]} each (RDB_PORT; CRDB_PORT; R0_PORT)];
.t.check["the replica registered for the watermark relay like the chained RDB (two shed subscribers on the TP)"; {x=2}; tph "count .u.shedSubs"];
.t.check["the replica's log says so (query role follower, never a saver)"; {x}; .t.logHas["RDB_0_*.log"; "'Query role \\[follower\\]'"]];
.t.check["the first flush landed in the IDB within 150s and stamped the staging with the TP's day"; {x}; .t.waitFor[{(0<.t.cnt IDB_PORT) and (.t.stamp[])=tph ".u.d"}; 150]];
.t.check["the replica shed to the watermark: no replica row is older than it"; {x}; .t.waitFor[{w:.t.at[RDB_PORT; ".rdb.readWatermark[]"]; (-16h=type w) and all w<=.t.at[R0_PORT; "exec time from energy"]}; 10]];
.t.check["rdb and idb are disjoint on the worker path too: the replica holds the chained RDB's tail"; {x}; .t.waitFor[{.t.cnt[CRDB_PORT]=.t.cnt R0_PORT}; 10]];
.t.freeze[];
.t.check["`all through the router is keyed by every tier"; {(99h=type x) and (asc key x)~`hdb`idb`rdb}; .t.all[]];
.t.check["... and counts every row of today exactly once: rdb + idb = the un-flushed tail + the IDB, hdb = the HDB (no double count), idb non-empty"; {x}; .t.waitFor[{.t.allExact[] and 0<(.t.all[])`idb}; 10]];
.t.check["... the per-tier dictionary form (.api.query's placed tiers) agrees"; {x}; .t.waitFor[{(sum value .t.allDict[])=sum value .t.all[]}; 10]];
.t.feed[];

// ── Phase 2: kill the writedown RDB, return it, end of day ───────────────
.t.section "Phase 2: writedown RDB killed and returned; nobody else is promoted; it reclaims and saves";
.t.killPids enlist .t.pidAt RDB_PORT; system "sleep 0.5";
.t.check["nobody is promoted: the chained RDB and the shedding replica are ineligible, the TP says so"; {x}; .t.waitFor[{(0=count .t.leader[]) and .t.logHas["TP*.log"; "'No eligible RDB'"]}; 5]];
.t.check["CHAINED_RDB and RDB_0 have no MAIN_FLAG"; {x~00b}; {.t.at[x; "MAIN_FLAG"]} each (CRDB_PORT; R0_PORT)];
.t.restart "RDB";
.t.check["the returned writedown RDB is elected once replayed"; {x}; .t.waitFor[{(enlist `RDB)~.t.leader[]}; 20]];
.t.check["the writedown RDB keeps flushing on return: staging stamped with the TP's day, watermark present"; {x}; .t.waitFor[{((.t.stamp[])=tph ".u.d") and -16h=type .t.at[RDB_PORT; ".rdb.readWatermark[]"]}; 150]];
.t.freeze[];
hdbBefore:.t.hdb[];
closing:.t.today[];
.t.check["before the end of day the replica holds the same tail as the chained RDB"; {x=.t.cnt R0_PORT}; .t.cnt CRDB_PORT];
d:tph ".u.d";
tph ".u.endofday[]";
.t.check["the HDB holds the closing day exactly, saved once"; {x}; .t.waitFor[{(hdbBefore+closing)=.t.hdb[]}; 15]];
.t.check["HDB_0 reloaded too (the writedown RDB's -hdbPort list carries the worker HDB)"; {x}; .t.waitFor[{(hdbBefore+closing)=.t.cnt H0_PORT}; 10]];
.t.check["the TP has no end of day pending (the writedown RDB confirmed)"; {x}; .t.waitFor[{null tph ".u.qs.eod`date"}; 10]];
.t.check["the holders (chained RDB, replica) released the day"; {x}; .t.waitFor[{all 0={.t.at[x; "count .rdb.held"]} each (CRDB_PORT; R0_PORT)}; 10]];
.t.check["every RDB and the IDB are empty after the end of day"; {all 0=x}; .t.cnt each (RDB_PORT; CRDB_PORT; R0_PORT; IDB_PORT)];
.t.check["staging, stamp, watermark and the final-flush mark are gone"; {(0=count .t.staged[]) and null[.t.stamp[]] and (()~key hsym `$IDB_DIR,"/.watermark") and ()~key hsym `$IDB_DIR,"/.final-flushed"}; ::];
.t.check["exactly one RDB ran that day's save as leader"; {x~enlist "1"}; {trim first system "grep -h 'Running .u.end for ",string[x]," as leader' ",LOGDIR,"/*RDB*.log 2>/dev/null | wc -l"} d];
.t.check["the replica never ran a save, nor was it asked to"; {not x}; .t.logHas["RDB_0_*.log"; "'Running EOD'"] or .t.logHas["RDB_0_*.log"; "'cannot save it'"]];
.t.check["no RDB recorded a failed save"; {all null x}; {.t.at[x; ".rdb.eodFailed"]} each (RDB_PORT; CRDB_PORT; R0_PORT)];
.t.check["`all through the router after the end of day: rdb and idb empty, hdb the saved day"; {x}; .t.waitFor[{a:.t.all[]; (0=a`rdb) and (0=a`idb) and a[`hdb]=hdbBefore+closing}; 10]];

// ── Phase 3: the writedown RDB is down at end of day: nobody saves until it returns ──
.t.section "Phase 3: writedown RDB down at end of day: held by everyone; on return it saves the day complete";
.t.feed[];
.t.check["the next day's first flush happened (staging stamped with the new day)"; {x}; .t.waitFor[{(0<.t.cnt IDB_PORT) and (.t.stamp[])=tph ".u.d"}; 150]];
staleDay:tph ".u.d";
.t.killPids enlist .t.pidAt RDB_PORT; system "sleep 0.5";
.t.check["nobody leads while the writedown RDB is down"; {x}; .t.waitFor[{0=count .t.leader[]}; 5]];
.t.freeze[];
hdbBefore:.t.hdb[];
tail:.t.cnt CRDB_PORT; flushed:.t.cnt IDB_PORT; closing:tail+flushed;
stagedBefore:count .t.staged[];
.t.check["the replica holds the same tail as the chained RDB (both shed to the last watermark)"; {x=tail}; .t.cnt R0_PORT];
.t.check["the tail is real (rows arrived after the last flush) and so is the staging"; {(0<tail) and 0<flushed}; ::];
tph ".u.endofday[]"; system "sleep 2";
.t.check["the end of day has no leader: the chained RDB and the replica hold their tails, nothing is written"; {(x~1 1) and hdbBefore=.t.hdb[]}; {.t.at[x; "count .rdb.held"]} each (CRDB_PORT; R0_PORT)];
.t.check["the TP logged the leaderless end of day and keeps it pending"; {x}; .t.logHas["TP*.log"; "'has no leader'"] and staleDay=tph ".u.qs.eod`date"];
.t.check["the staging of that day is still on disk with its stamp"; {(stagedBefore=count .t.staged[]) and staleDay=.t.stamp[]}; ::];
.t.restart "RDB";
.t.check["the writedown RDB returns on the new day, is elected and told to save the pending day"; {x}; .t.waitFor[{((enlist `RDB)~.t.leader[]) and null tph ".u.qs.eod`date"}; 25]];
.t.check["it moved the stale staging aside first, loudly"; {x}; .t.logHas["RDB_2*.log"; "'is stamped ",string[staleDay],"'"]];
.t.check["that day reached the HDB COMPLETE: the staged int-partitions plus the un-flushed tail recovered from the TP log"; {x}; .t.waitFor[{(hdbBefore+closing)=.t.hdb[]}; 15]];
.t.check["the recovery and the save were logged"; {x}; .t.logHas["RDB_2*.log"; "'un-flushed row(s) of ",string[staleDay]," from its TP log'"] and .t.logHas["RDB_2*.log"; "'Saving ",string[staleDay]," from its'"]];
.t.check["the stale stash was consumed by the save"; {()~key hsym `$IDB_DIR,"/stale-",string staleDay}; ::];
.t.check["the chained RDB and the replica released their holds"; {x}; .t.waitFor[{all 0={.t.at[x; "count .rdb.held"]} each (CRDB_PORT; R0_PORT)}; 10]];
.t.check["today's staging is empty or stamped with today, never the stale day"; {s:.t.stamp[]; null[s] or s=tph ".u.d"}; ::];
.t.check["the IDB reloaded empty (the stale rows are in the HDB, not in the idb tier)"; {x}; .t.waitFor[{0=.t.cnt IDB_PORT}; 10]];
.t.check["HDB_0 has the day too"; {x}; .t.waitFor[{(hdbBefore+closing)=.t.cnt H0_PORT}; 10]];
.t.feed[]; system "sleep 3";
.t.check["the chained RDB keeps the new day's rows (the stale watermark did not shed them)"; {x}; .t.waitFor[{0<.t.cnt CRDB_PORT}; 10]];
.t.check["the HDB has every row of the two saved days"; {x=hdbBefore+closing}; .t.hdb[]];
.t.check["no RDB recorded a failed save"; {all null x}; {.t.at[x; ".rdb.eodFailed"]} each (RDB_PORT; CRDB_PORT; R0_PORT)];

// ── Phase 4: a replica restart ───────────────────────────────────────────
.t.section "Phase 4: restart.sh RDB_0 — ineligible again, sheds again, `all exact on the new day";
.t.restart "RDB_0";
.t.check["the replica is back: ready, a follower with no priority and no flag"; {x}; .t.waitFor[{r:.t.reg[]; (`RDB_0 in r`procName) and (exec first ready from r where procName=`RDB_0) and (null exec first priority from r where procName=`RDB_0) and not exec first leader from r where procName=`RDB_0}; 20]];
.t.check["the writedown RDB still leads"; {(enlist `RDB)~x}; .t.leader[]];
.t.check["the new day's first flush happened"; {x}; .t.waitFor[{(0<.t.cnt IDB_PORT) and (.t.stamp[])=tph ".u.d"}; 150]];
.t.check["the restarted replica shed to the watermark: replica count = chained count"; {x}; .t.waitFor[{.t.cnt[CRDB_PORT]=.t.cnt R0_PORT}; 10]];
.t.freeze[];
.t.check["`all through the router counts the new day once: rdb + idb = tail + IDB, hdb = both saved days"; {x}; .t.waitFor[.t.allExact; 10]];
.t.feed[];

// ── Phase 5: a TP restart re-derives the same leader ─────────────────────
.t.section "Phase 5: restart.sh TP";
hclose tph;
.t.restart "TP";
.t.check["TP is back"; {x}; .t.waitFor[{tph::hopen `$"::",string TP_PORT; 1b}; 15]];
.t.check["every RDB re-registered and is ready"; {x}; .t.waitFor[{r:.t.reg[]; (3=count r) and all r`ready}; 25]];
.t.check["the writedown RDB leads again, the chained RDB and the replica never do"; {x}; .t.waitFor[{(enlist `RDB)~.t.leader[]}; 10]];
.t.check["exactly one leader; MAIN_FLAG agrees"; {x~100b}; {.t.at[x; "MAIN_FLAG"]} each (RDB_PORT; CRDB_PORT; R0_PORT)];
.t.check["the chained RDB and the replica re-registered for the watermark relay"; {x}; .t.waitFor[{2=tph "count .u.shedSubs"}; 10]];

fhh (system;"t ",string originalTimer);
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
