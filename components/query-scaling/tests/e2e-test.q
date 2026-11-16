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
//   Phase 7  — leader failover: killing the leader RDB promotes a follower (MAIN_FLAG);
//              restart.sh RDB rejoins as a follower (one leader), and the next end of day is
//              saved once and reaches the core HDB and every worker HDB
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
.t.waitFor:{[pred;secs] i:0; while[(i<secs*2) and not 1b~@[pred;::;{0b}]; system "sleep 0.5"; i+:1]; i<secs*2};
.t.workers:{[] qrh "select from 0!WORKERS where alive"};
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
files:.t.clients[1; 8; tmpDir,"/dead"]; system "mkdir -p ",tmpDir,"/dead"; files:.t.clients[1; 8; tmpDir,"/dead"];
system "sleep 1";
system "pkill -9 -f 'procName QP_[01]$' ; sleep 0.3; true";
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

// ── Phase 7: leader failover ─────────────────────────────────────────────
.t.section "Phase 7: leader failover";
system "pkill -9 -f 'procName RDB$' ; sleep 0.5; true";
.t.check["TP promoted a follower to leader"; {x}; .t.waitFor[{1b~first exec leader from (select from 0!tph ".u.RDB_CONNECTIONS" where alive) where procName like "RDB_*"}; 5]];
promoted:first exec procName from (select from 0!tph ".u.RDB_CONNECTIONS" where alive) where leader;
ph:hopen `$"::",string rdbPort "J"$-1#string promoted;
.t.check["promoted follower has MAIN_FLAG set"; {x}; ph "MAIN_FLAG"];
hclose ph;
.t.restart"RDB"; system "sleep 2";
.t.check["restarted -role leader RDB re-registers"; {`RDB in exec procName from x}; select from 0!tph ".u.RDB_CONNECTIONS" where alive];
// B3: the TP registry is authoritative — the restarted RDB rejoins as a follower, the promoted
// RDB keeps the role, and the next end of day is saved once and reloads every HDB
alive:select from 0!tph ".u.RDB_CONNECTIONS" where alive;
.t.check["exactly one alive leader after restart.sh RDB"; {1=sum x`leader}; alive];
/ the promoted follower is the first alive candidate in handle order (RDB_0 or RDB_1, whichever
/ connected to the TP first), so the check names it rather than assuming RDB_0
.t.check["the promoted follower is still the only leader"; {(promoted in `RDB_0`RDB_1) and (enlist promoted)~exec procName from x where leader}; alive];
.t.check["restarted RDB is registered as a follower"; {not any exec leader from x where procName=`RDB}; alive];
rc:hopen `$"::",string LEADER_PORT; r0:hopen `$"::",string rdbPort 0; r1:hopen `$"::",string rdbPort 1;
rdbs:(rc;r0;r1);
.t.check["MAIN_FLAG matches the registry: restarted RDB 0b, only the promoted follower 1b"; {x~(`RDB`RDB_0`RDB_1)=promoted}; {x "MAIN_FLAG"} each rdbs];
hdbBefore:.t.cnt`hdb;
fhh "system\"t 1000\""; .t.waitFor[{all 0<{x "count energy"} each rdbs}; 15];
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 1";
.t.check["every RDB holds the same new rows before the second EOD"; {x}; .t.waitFor[{(1=count distinct c) and 0<first c:{x "count energy"} each rdbs}; 10]];
closing2:rc "count energy";
tph ".u.endofday[]"; system "sleep 4";
hc:hopen `$"::",getenv`HDB_PORT; h0:hopen `$"::",string hdbPort 0; h1:hopen `$"::",string hdbPort 1;
.t.check["core HDB, HDB_0 and HDB_1 all hold the new count after EOD"; {x}; .t.waitFor[{all (hdbBefore+closing2)={x "count energy"} each (hc;h0;h1)}; 10]];
.t.check["rdb count is 0 on every RDB after EOD"; {all 0=x}; {x "count energy"} each rdbs];
.t.check["repeated hdb-tier counts agree (no stale HDB in rotation)"; {(1=count distinct x) and (hdbBefore+closing2)=first x}; .t.cnt each 6#`hdb];
.t.check["no RDB recorded a failed end-of-day save (.rdb.eodFailed null)"; {all null x}; {x ".rdb.eodFailed"} each rdbs];
.t.check["no RDB log has END OF DAY SAVE FAILED"; {0=count x}; system "grep -l 'END OF DAY SAVE FAILED' ",getenv[`PROCESS_LOG_DIR],"/RDB*.log 2>/dev/null; true"];
hclose each rdbs,(hc;h0;h1);

fhh (system;"t ",string originalTimer);
system "rm -rf ",tmpDir;
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
