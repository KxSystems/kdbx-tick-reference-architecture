// End-to-end test — core + query-scaling (run against a disposable stack started with -m 2,
// MAX_QUEUE_DEPTH=1, REQ_TIMEOUT=6, QUERY_TIMEOUT=4, as tests/run_e2e.py does)
//
// Covers:
//   Phase 1  — routing: two workers registered and alive, tiers rdb/hdb, `all through the
//              worker fan-out (atom and dictionary forms, per-tier error slots), unknown
//              target, the core api-test.q end to end through GW -> QR -> QP
//   Phase 2  — read replicas: RDB_i hold today's data; REST through the adapter pool
//   Phase 3  — concurrency: round-robin over both workers, bounded queue (BUSY rejection when
//              the queue is full), database -T timeout surfaces as a query error
//   Phase 4  — failure: GW request timeout when every worker dies mid-query; relaunched
//              workers re-register with zero in-flight (no phantom inflight); QR restart
//              fails nothing permanently (GW and QPs reconnect); REST adapter restart
//   Phase 5  — runtime scaling: scale.sh up 1 -> third worker registered and the leader's EOD
//              reload list widened; scale.sh down 1
//   Phase 6  — end of day through the leader reaches every worker HDB
//   Phase 7  — leader election by priority and the fenced end of day: killing the leader RDB
//              promotes exactly RDB_0 (priority, then name); restart.sh RDB reclaims the role
//              (priority 0 beats the replicas' 100), one leader, MAIN_FLAG agrees; restart.sh TP
//              re-derives the same leader; the next end of day is saved once, confirmed, and
//              reaches the core HDB and every worker HDB; the leader killed mid-save leaves the
//              day held on the followers and RDB_0 saves it
//
// Usage (from project root, env from the harness):
//   q components/query-scaling/tests/e2e-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile /abs/path]
// Reads QR_PORT, REST_PORT, PARALLEL_PORT_RANGE_START, RDB_PORT from the environment.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort];
TP_PORT:"I"$first CLI_ARGS[`tpPort];
FH_PORT:"I"$first CLI_ARGS[`fhPort];
QR_PORT:"I"$getenv`QR_PORT;
REST_PORT:"I"$getenv`REST_PORT;
BASE:"I"$getenv`PARALLEL_PORT_RANGE_START;
LEADER_PORT:"I"$getenv`RDB_PORT;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
if[any null (QR_PORT;REST_PORT;BASE); -2 "QR_PORT, REST_PORT and PARALLEL_PORT_RANGE_START must be set"; exit 2];
QS:.ra.home,"/components/query-scaling";
rdbPort:{BASE+3*x}; hdbPort:{BASE+1+3*x}; qpPort:{BASE+2+3*x};

.t.pass:0; .t.fail:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok; [.log.info["[PASS] ",name]; .t.pass+:1; -1 "PASS ",name];
          [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]];
 };
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
.t.runScript:{[cmd] @[{out:system "env ",x; {-1 x} each out; 1b}; cmd; {0b}]};
.t.q:{[target;query] gwh (`.kxgw.query; target; query)};
.t.cnt:{[target] .t.q[target; "count energy"]};
.t.isErr:{$[99h=type x; `error in key x; 0b]};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
.t.workers:{[] qrh "select from 0!WORKERS where alive"};
// pid of the process listening on a port this suite owns (0N when nothing answers); kills are by pid only
.t.pidAt:{[p] h:@[hopen; (`$"::",string p; 2000); {0Ni}]; if[null h; :0N]; pid:@[h; ".z.i"; {0N}]; @[hclose; h; {}]; pid};
.t.killPids:{[pids] {system "kill -9 ",string x} each pids where not null pids};
.t.restart:{[n] system .ra.core,"/scripts/restart.sh ",n,envArg};
.t.http:{[path] first system "curl -s -o /dev/null -w '%{http_code}' 'http://localhost:",string[REST_PORT],path,"'"};
// Background clients: each writes `result`elapsed to its own file
.t.clients:{[n;secs;dir]
    files:{[dir;i] dir,"/client",string[i],".res"}[dir] each til n;
    {[f;secs] system "q ",QS,"/tests/slow-client.q -gwPort ",string[GW_PORT]," -out ",f," -sleep ",string[secs]," -procName slowclient > /dev/null 2>&1 &"}[;secs] each files;
    files };
.t.collect:{[files;secs] .t.waitFor[{[fs] all {not ()~key hsym `$x} each fs}[files]; secs]; {@[get; hsym `$x; {`result`elapsed!(`error`msg!("no result";"");0Nn)}]} each files};
tmpDir:first system "mktemp -d \"${TMPDIR:-/tmp}/qs-e2e.XXXXXX\"";

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP"]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH"]; exit 1}];
qrh:@[hopen; `$"::",string QR_PORT; {.log.error["Cannot connect to QR"]; exit 1}];
originalTimer:fhh "system\"t\"";
fhh "\\t 1000";
tiers:gwh ".kxgw.tiers[]";

// ── Phase 1: routing ─────────────────────────────────────────────────────
.t.section "Phase 1: routing through QR and workers";
.t.check["two workers registered and alive"; {2=count x}; .t.workers[]];
.t.check["tiers are rdb and hdb"; {x~`rdb`hdb}; tiers];
.t.check["RDB tier has data within 15s (through QP -> RDB_i)"; {x}; .t.waitFor[{0<.t.cnt`rdb}; 15]];
.t.check["single-tier query returns a table"; {98h=type x}; .t.q[`rdb; "select from energy"]];
.t.check["all with an atom query is keyed by every tier (worker fan-out)"; {(99h=type x) and (key x)~tiers}; .t.q[`all; "count energy"]];
.t.check["all with a dictionary runs per-tier queries"; {(key x)~`rdb`hdb}; .t.q[`all; `rdb`hdb!("count energy";"count weather")]];
.t.check["all dictionary with an unknown tier is an error"; .t.isErr; .t.q[`all; `nope`rdb!("1";"1")]];
.t.check["all with a failing query keeps per-tier error slots"; {((key x)~tiers) and all .t.isErr each value x}; .t.q[`all; "select from nosuchtable"]];
.t.check["unknown target rejected by the GW"; .t.isErr; .t.q[`invalid; "1"]];
.t.check["core api-test.q passes end to end through the router"; {x}; .t.runScript["q ",.ra.core,"/tests/api-test.q -gwPort ",string[GW_PORT]," -procName api-test"]];
.t.check["GW tracks no in-flight requests when idle"; {0=count x}; gwh ".kxgw.inflight[]"];

// ── Phase 2: replicas and REST ───────────────────────────────────────────
.t.section "Phase 2: read replicas and the REST adapter pool";
r0:hopen `$"::",string rdbPort 0; r1:hopen `$"::",string rdbPort 1;
.t.check["RDB_0 (follower) holds today's rows"; {0<x}; r0 "count energy"];
.t.check["RDB_1 (follower) holds today's rows"; {0<x}; r1 "count energy"];
.t.check["followers are not leaders"; {not any x}; (r0 "MAIN_FLAG"; r1 "MAIN_FLAG")];
.t.check["leader RDB knows every worker HDB for EOD reloads"; {2=count x}; (hopen `$"::",string LEADER_PORT) ".rdb.hdbPeers[]"];
hclose each (r0;r1);
.t.check["REST adapter answers /energy/rdb with 200"; {x~"200"}; .t.http"/energy/rdb"];
.t.check["REST adapter answers /energy/meta with 200"; {x~"200"}; .t.http"/energy/meta"];
.t.check["REST unknown path is 404"; {x~"404"}; .t.http"/nonexistent"];
.t.check["core rest-test.q passes against the adapter pool"; {x}; .t.runScript["q ",.ra.core,"/tests/rest-test.q -gwPort ",string[REST_PORT]," -tiers rdb,hdb 2>&1"]];

// ── Phase 3: concurrency and backpressure ────────────────────────────────
.t.section "Phase 3: concurrency, bounded queue, database timeout";
// 2 workers, MAX_QUEUE_DEPTH=1: of 4 concurrent 2-second queries, 2 run, 1 queues, 1 is rejected BUSY
res:.t.collect[.t.clients[4; 2; tmpDir]; 20];
results:res@\:`result;
.t.check["4 concurrent slow queries: 3 served"; {3=sum not .t.isErr each x}; results];
.t.check["4 concurrent slow queries: 1 rejected with queue full"; {1=sum {$[.t.isErr x; x[`error] like "Server busy*"; 0b]} each x}; results];
.t.check["both workers took work (round-robin)"; {all 0=x}; exec inflight from .t.workers[]];
.t.check["database -T timeout surfaces as a query error (sleep 6 > QUERY_TIMEOUT 4)"; {.t.isErr x}; .t.q[`rdb; "system\"sleep 6\";1"]];
.t.check["queue drained and workers idle afterwards"; {x}; .t.waitFor[{(0=qrh "count QUEUE") and all 0=exec inflight from .t.workers[]}; 10]];

// ── Phase 4: failures ────────────────────────────────────────────────────
.t.section "Phase 4: worker death, QR restart, adapter restart";
// resolve the workers' pids while they are idle (a worker running the slow query cannot answer .z.i until it ends)
qpPids:.t.pidAt each qpPort each 0 1;
files:.t.clients[1; 8; tmpDir,"/dead"]; system "mkdir -p ",tmpDir,"/dead"; files:.t.clients[1; 8; tmpDir,"/dead"];
system "sleep 1";
.t.killPids qpPids; system "sleep 0.3";
dead:first .t.collect[files; 15];
.t.check["GW times out a request whose worker died (REQ_TIMEOUT 6)"; {$[.t.isErr x`result; x[`result;`error] like "*timed out*"; 0b]}; dead];
.t.check["timed-out request took about REQ_TIMEOUT"; {(x>0D00:00:05) and x<0D00:00:12}; dead`elapsed];
.t.check["QR marked both workers dead"; {0=count x}; .t.workers[]];
.t.restart"QP_0"; .t.restart"QP_1";
.t.check["relaunched workers re-registered"; {x}; .t.waitFor[{2=count .t.workers[]}; 20]];
.t.check["relaunched workers start with zero in-flight (no phantom inflight)"; {all 0=x}; exec inflight from .t.workers[]];
.t.check["queries flow again"; {-7h=type x}; .t.cnt`rdb];
qrPid:qrh ".z.i"; hclose qrh;
system "kill -9 ",string qrPid; system "sleep 0.5";
.t.check["GW reports QR not connected while the router is down"; .t.isErr; .t.q[`rdb; "1"]];
.t.restart"QR"; system "sleep 1";
qrh:@[hopen; `$"::",string QR_PORT; {0Ni}];
.t.check["QR restarted"; {not null x}; qrh];
.t.check["GW and workers reconnected to the new QR within 10s"; {x}; .t.waitFor[{(2=count .t.workers[]) and -7h=type .t.q[`rdb;"1"]}; 10]];
.t.restart"REST_GW_0"; system "sleep 2";
.t.check["REST adapter back after restart"; {x}; .t.waitFor[{"200"~.t.http"/energy/rdb"}; 10]];

// ── Phase 5: runtime scaling ─────────────────────────────────────────────
.t.section "Phase 5: scale.sh";
scaleOut:system "env ",QS,"/scripts/scale.sh up 1",envArg," 2>&1 | cat";
.t.check["scale.sh up 1 ran"; {any x like "Done*"}; scaleOut];
.t.check["third worker registered"; {x}; .t.waitFor[{3=count .t.workers[]}; 20]];
.t.check["leader RDB EOD list widened by the new HDB"; {3=count x}; (hopen `$"::",string LEADER_PORT) ".rdb.hdbPeers[]"];
.t.check["scale.sh status shows 3 workers"; {any x like "Worker triplets: 3*"}; system "env ",QS,"/scripts/scale.sh status",envArg," 2>&1 | cat"];
.t.check["monitor.sh status is healthy with 3 workers"; {any x like "*All processes healthy*"}; system "env ",.ra.core,"/scripts/monitor.sh status",envArg," 2>&1 | cat"];
system "env ",QS,"/scripts/scale.sh down 1",envArg," > /dev/null 2>&1";
.t.check["scale.sh down 1 -> two workers alive"; {x}; .t.waitFor[{2=count .t.workers[]}; 10]];

// ── Phase 6: end of day ──────────────────────────────────────────────────
.t.section "Phase 6: end of day reaches every worker HDB";
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 0.5";
closing:.t.cnt`rdb;
tph ".u.endofday[]"; system "sleep 4";
.t.check["hdb tier (through a worker HDB) holds the closing count"; {x~closing}; .t.cnt`hdb];
.t.check["rdb tier empty after EOD"; {0=x}; .t.cnt`rdb];
h0:hopen `$"::",string hdbPort 0; h1:hopen `$"::",string hdbPort 1;
.t.check["both worker HDBs reloaded the new partition"; {all x=closing}; (h0 "count energy"; h1 "count energy")];
hclose each (h0;h1);

// ── Phase 7: leader election and the fenced end of day ───────────────────
.t.section "Phase 7: leader election by priority, failover, fenced end of day";
.t.reg:{[] select procName, leader, role, priority, ready from 0!tph ".u.RDB_CONNECTIONS" where alive};
.t.leader:{[] exec procName from .t.reg[] where leader};
.t.flags:{[ports] {h:hopen `$"::",string x; r:h "MAIN_FLAG"; hclose h; r} each ports};
.t.held:{[ports] {h:hopen `$"::",string x; r:h "count .rdb.held"; hclose h; r} each ports};
// does any log matching glob contain pat? (grep -l exits 1 on no match -> 'os, trapped; q's system
// does not capture the output of a compound "cmd; true", so no shell-level fallback)
.t.logHas:{[glob;pat] 0<count @[system; "grep -l ",pat," ",getenv[`PROCESS_LOG_DIR],"/",glob," 2>/dev/null"; {()}]};
allRdb:(LEADER_PORT; rdbPort 0; rdbPort 1);
reg0:.t.reg[];
.t.check["registry: RDB is leader at priority 0, RDB_0 and RDB_1 are followers at 100, all ready"; {((exec procName from x where leader)~enlist `RDB) and ((exec priority from x where procName=`RDB)~enlist 0j) and ((exec priority from x where procName in `RDB_0`RDB_1)~100 100j) and all x`ready}; reg0];
.t.check["TP leader epoch is at least 1"; {x>=1}; tph ".u.qs.epoch"];
// 7a: the leader dies — RDB_0 exactly (priority, then shortlex name), not whichever connected first
.t.killPids enlist .t.pidAt LEADER_PORT; system "sleep 0.5";
.t.check["TP promoted RDB_0 — exactly RDB_0, by (priority, name) order"; {x}; .t.waitFor[{(enlist `RDB_0)~.t.leader[]}; 5]];
.t.check["RDB_0 has MAIN_FLAG, RDB_1 has not"; {x~10b}; .t.flags (rdbPort 0; rdbPort 1)];
.t.check["TP logged the change with the epoch"; {x}; .t.logHas["TP*.log"; "'Leader RDB: RDB -> RDB_0 (priority 100) epoch'"]];
// 7b: the core RDB returns — priority 0 reclaims the role from the priority-100 replica
.t.restart"RDB";
.t.check["the returning -role leader RDB reclaims leadership once replayed (priority 0 < 100)"; {x}; .t.waitFor[{(enlist `RDB)~.t.leader[]}; 15]];
alive:.t.reg[];
.t.check["exactly one alive leader after restart.sh RDB"; {1=sum x`leader}; alive];
.t.check["every RDB is ready (replayed) and the roles are intact"; {all[x`ready] and (asc x`procName)~`RDB`RDB_0`RDB_1}; alive];
.t.check["MAIN_FLAG matches the registry: RDB 1b, RDB_0 0b, RDB_1 0b"; {x~100b}; .t.flags allRdb];
.t.check["RDB_0 was demoted by the TP (its log says so)"; {x}; .t.logHas["RDB_0*.log"; "'Demoted by the TP'"]];
// 7c: a TP restart re-derives the same leader from the static priorities — nobody asks
hclose tph;
.t.restart"TP";
.t.check["TP is back after restart.sh TP"; {x}; .t.waitFor[{tph::hopen `$"::",string TP_PORT; 1b}; 15]];
.t.check["every RDB reconnected and re-registered within 20s"; {x}; .t.waitFor[{3=count .t.reg[]}; 20]];
.t.check["the restarted TP elects the same leader: RDB"; {x}; .t.waitFor[{((enlist `RDB)~.t.leader[]) and all (.t.reg[])`ready}; 20]];
.t.check["exactly one leader; MAIN_FLAG agrees on every RDB"; {(1=sum (.t.reg[])`leader) and x~100b}; .t.flags allRdb];
// 7d: the next end of day is saved once by the leader and confirmed to the followers
rc:hopen `$"::",string LEADER_PORT; r0:hopen `$"::",string rdbPort 0; r1:hopen `$"::",string rdbPort 1;
rdbs:(rc;r0;r1);
hdbBefore:.t.cnt`hdb;
fhh "system\"t 1000\""; .t.waitFor[{all 0<{x "count energy"} each rdbs}; 15];
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 1";
.t.check["every RDB holds the same new rows before the second EOD"; {x}; .t.waitFor[{(1=count distinct c) and 0<first c:{x "count energy"} each rdbs}; 10]];
closing2:rc "count energy";
tph ".u.endofday[]"; system "sleep 4";
hc:hopen `$"::",getenv`HDB_PORT; h0:hopen `$"::",string hdbPort 0; h1:hopen `$"::",string hdbPort 1;
.t.check["core HDB, HDB_0 and HDB_1 all hold the new count after EOD"; {x}; .t.waitFor[{all (hdbBefore+closing2)={x "count energy"} each (hc;h0;h1)}; 10]];
.t.check["rdb count is 0 on every RDB after EOD"; {all 0=x}; {x "count energy"} each rdbs];
.t.check["the leader confirmed the save: the TP has no end of day pending"; {x}; .t.waitFor[{null tph ".u.qs.eod`date"}; 10]];
.t.check["the followers released their held day (nothing in .rdb.held)"; {x}; .t.waitFor[{all 0={x "count .rdb.held"} each rdbs}; 10]];
.t.check["repeated hdb-tier counts agree (no stale HDB in rotation)"; {(1=count distinct x) and (hdbBefore+closing2)=first x}; .t.cnt each 6#`hdb];
.t.check["no RDB recorded a failed end-of-day save (.rdb.eodFailed null)"; {all null x}; {x ".rdb.eodFailed"} each rdbs];
.t.check["no RDB log has END OF DAY SAVE FAILED"; {not x}; .t.logHas["RDB*.log"; "'END OF DAY SAVE FAILED'"]];
.t.check["exactly one RDB ran that save as leader (across every RDB log)"; {x~enlist "1"}; {trim first system "grep -h 'Running .u.end for ",string[x]," as leader' ",getenv[`PROCESS_LOG_DIR],"/RDB*.log 2>/dev/null | wc -l"} (tph ".u.d")-1];
hclose each rdbs,(hc;h0;h1);
// 7e: the leader dies MID-SAVE — the followers held the day, RDB_0 is told to save it
.t.section "Phase 7e: leader killed mid-save";
leaderPid:.t.pidAt LEADER_PORT;                     / resolved before the save: a busy RDB cannot answer .z.i
rc:hopen `$"::",string LEADER_PORT; r0:hopen `$"::",string rdbPort 0; r1:hopen `$"::",string rdbPort 1; rdbs:(rc;r0;r1);
rc ".rdb.eodSlowCore:.rdb.eod; .rdb.eod:{[x] system\"sleep 4\"; .rdb.eodSlowCore x}";
hdbBefore:.t.cnt`hdb;
fhh "system\"t 1000\""; .t.waitFor[{all 0<{x "count energy"} each rdbs}; 15];
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 1";
.t.waitFor[{(1=count distinct c) and 0<first c:{x "count energy"} each rdbs}; 10];
closing3:r0 "count energy"; eodDate3:tph ".u.d";
hclose rc;
tph ".u.endofday[]"; system "sleep 0.7";
.t.killPids enlist leaderPid;
.t.check["the TP promoted RDB_0 and re-issued the day to it"; {x}; .t.waitFor[{((enlist `RDB_0)~.t.leader[]) and .t.logHas["TP*.log"; "'saver is gone'"]}; 10]];
hc:hopen `$"::",getenv`HDB_PORT; h0:hopen `$"::",string hdbPort 0; h1:hopen `$"::",string hdbPort 1;
.t.check["the day killed mid-save reached every HDB in full, saved by RDB_0 from its held rows"; {x}; .t.waitFor[{all (hdbBefore+closing3)={x "count energy"} each (hc;h0;h1)}; 15]];
.t.check["RDB_0 logged the held save"; {x}; .t.logHas["RDB_0*.log"; "'held row(s) as the leader'"]];
.t.check["RDB_1 was confirmed and released its hold; RDB_0 holds nothing either"; {x}; .t.waitFor[{all 0=.t.held (rdbPort 0; rdbPort 1)}; 10]];
.t.check["the TP has no end of day pending"; {x}; .t.waitFor[{null tph ".u.qs.eod`date"}; 5]];
.t.check["rdb count is 0 on the surviving RDBs"; {all 0=x}; (r0 "count energy"; r1 "count energy")];
.t.check["repeated hdb-tier counts agree"; {(1=count distinct x) and (hdbBefore+closing3)=first x}; .t.cnt each 6#`hdb];
.t.check["no surviving RDB recorded a failed save"; {all null x}; (r0 ".rdb.eodFailed"; r1 ".rdb.eodFailed")];
hclose each (r0;r1;hc;h0;h1);
.t.restart"RDB";
.t.check["the restarted core RDB reclaims leadership again"; {x}; .t.waitFor[{(enlist `RDB)~.t.leader[]}; 15]];

fhh (system;"t ",string originalTimer);
system "rm -rf ",tmpDir;
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
