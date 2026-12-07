// components/intraday-writedown/tests/unit/rdb-idb-live-test.q — a query RDB against a REAL IDB
// that is slow or hung (review finding N1).
//
// After every tickerplant connect and replay a query RDB has the IDB load the int-partitions
// below its flush point (rows it did not take into memory). That was a SYNCHRONOUS call made
// inside the connect handshake: q has no client-side call timeout, so an IDB busy with a large
// load, or stopped after it took the connection, held the RDB there — the rdb tier stopped
// answering because the idb tier was unwell. tests/unit/wdb-rdb-query-test.q covers the state
// machine with a stubbed sender; here two real q processes talk over real connections: the real
// src/idb.q (fixtures/live-idb.q; its load can be made slow, and it is stopped with SIGSTOP to
// hang it) and the real src/rdb-query.q with its own sender, kept connection, timer entry and
// close handler (fixtures/live-rdbq.q). Every call into them is bounded: one that does not come
// back in time is a failed assertion, not a hung suite. Processes listen on ports the system
// picks (-p 0W), are stopped by pid at the end, and each has a 110 s watchdog.
// WDB_SAVER_TIMEOUT_MS is 6000 here: a load is reported late after 1 s, the IDB is told again
// every 6 s. The RDB's timer runs at the core's 60 s housekeeping period, as in a real RDB: both
// bounds are met only because the extension lowers the period while it has something to time
// (live finding, 2026-12-03: with the period left at 60 s a load was reported late 62 s into a
// hang and the IDB was told again a whole tick after it was back).
// Run through: q tests/unit/run-unit.q -suite rdb-idb-live -q
tmp:.ut.tmpdir[];
qbin:$[(count .z.X) and count first .z.X; first .z.X; "q"];
fx:.ut.home,"/components/intraday-writedown/tests/unit/fixtures";
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb";
system"mkdir -p ",idbDir," ",hdbDir;
setenv[`WDB_SAVER_TIMEOUT_MS; "6000"];

PIDS:`long$();
spawn:{[file;args;lf]
    cmd:"env ",qbin," ",fx,"/",file," -p 0W -home ",.ut.home," -out ",tmp," ",args," -q < /dev/null > ",tmp,"/",lf," 2>&1 & p=$!; ",
        "( sleep 110; if ps -p $p -o command= 2>/dev/null | grep -q '",file,"'; then kill -9 $p; fi ) > /dev/null 2>&1 & echo $p";
    p:"J"$first system cmd;
    PIDS,:p;
    p
 };
stop:{[p] @[system; "kill -CONT ",string[p]," 2>/dev/null; kill -9 ",string[p]," 2>/dev/null; echo"; {}];};
waitFile:{[f;secs] n:0; while[(()~key hsym `$f) and n<secs*20; system"sleep 0.05"; n+:1]; if[not ()~key hsym `$f; system"sleep 0.05"]; not ()~key hsym `$f};
portOf:{[nm] $[waitFile[tmp,"/",nm,".port"; 15]; "J"$first read0 hsym `$tmp,"/",nm,".port"; 0N]};
// A bounded call: `TIMEOUT when the callee has not answered after `secs` (it is blocked)
SEQ:0;
call:{[port;expr;secs]
    f:tmp,"/res.",string SEQ+::1;
    h:@[hopen; (`$"::",string port; 2000); 0Ni];
    if[null h; :`NOCONN];
    r:@[{[h;m] neg[h] m; neg[h][]; 1b}[h]; ({[e;f] (hsym `$f) set @[value; e; {(`ERR;x)}];}; expr; f); 0b];
    ok:r and waitFile[f; secs];
    @[hclose; h; {}];
    $[ok; get hsym `$f; `TIMEOUT]
 };
waitFor:{[f;secs] n:0; r:0b; while[(not 1b~r:@[f; (::); 0b]) and n<secs*5; system"sleep 0.2"; n+:1]; 1b~r};
// an int-partition of the day, committed as the WDB commits it (enumerated against the HDB's sym)
D:2026.01.06;
part:{[nm;n] (hsym `$idbDir,"/stage/",string[D],"/",nm,"/trade/") set .Q.en[hsym `$hdbDir] ([] time:n#0D09:00; sym:n#`A`B; price:`float$til n);};

IDB:spawn["live-idb.q"; "-idbDir ",idbDir," -hdbDir ",hdbDir; "idb.log"]; ip:portOf "idb";
RDB:spawn["live-rdbq.q"; "-idbDir ",idbDir," -idbPort ",string ip; "rdb.log"]; rp:portOf "rdb";
.ut.match["(the IDB and the query RDB are up; the RDB's timer runs at the core's housekeeping period, 60 s)"; {(null ip; null rp; call[rp; "(.rdb.role; .rdb.q.idbAckMs; .rdb.q.idbRetryMs; system\"t\")"; 5])}; (0b; 0b; (`query; 1000; 6000; 60000i))];

.ut.feature "N1: a healthy IDB — the load after a replay is asked asynchronously and confirmed";
part["0000000000_0_4"; 3];
.ut.match["after a replay that found the flush point at 4 the IDB is told the day and loads the partition; its confirmation ends the wait"; {
    r:call[rp; "afterReplay 4"; 3];
    ok:waitFor[{(D; 3)~call[ip; "(.idb.date; count trade)"; 3]}; 10];
    ok2:waitFor[{()~call[rp; ".rdb.q.idbWait"; 3]}; 5];
    (r~`TIMEOUT; ok; ok2; call[rp; "(.rdb.q.idbStale; .rdb.q.idbLate; not null .rdb.q.idbH)"; 3])}; (0b; 1b; 1b; (0b; 0; 1b))];

.ut.feature "N1: a SLOW load (4 s) does not hold the RDB — the old synchronous call kept it for the whole load";
part["0000000001_4_6"; 2];
call[ip; "SLOW::4000"; 3];
T0:.z.p;
.ut.match["the hook returns at once (well inside 2 s; the IDB needs 4): the RDB's connect handshake is not held by the IDB"; {
    r:call[rp; "afterReplay 6"; 2]; EL::.z.p-T0; (r~`TIMEOUT; EL<0D00:00:02)}; (0b; 1b)];
.ut.match["... while the IDB is still inside that load (it does not even answer a connect) the RDB answers queries"; {
    (call[ip; "count trade"; 1]; call[rp; "(count trade; .rdb.q.shed; count .rdb.q.idbWait)"; 2])}; (`NOCONN; (0; 6; 5))];
.ut.true["the load is reported late after its bound (1 s here), once, and the RDB still serves"; {
    waitFor[{(1; 1b)~call[rp; "(.rdb.q.idbLate; logged[`warn; \"The IDB has not confirmed the load of 2026.01.06 up to index 6 within 1000 ms*\"])"; 2]}; 5]}];
.ut.match["when the load is done its confirmation arrives on the kept connection: the wait ends, the rows are on the idb tier"; {
    ok:waitFor[{()~call[rp; ".rdb.q.idbWait"; 2]}; 10];
    (ok; call[ip; "count trade"; 5]; call[rp; "(.rdb.q.idbLate; .rdb.q.idbStale; logged[`info; \"The IDB has now loaded the int-partitions of 2026.01.06 up to index 6\"])"; 2])}; (1b; 5; (1; 0b; 1b))];
.ut.true["with nothing left to time the RDB's timer is back at the housekeeping period"; {waitFor[{60000i~call[rp; "system\"t\""; 2]}; 5]}];
call[ip; "SLOW::0"; 3];

.ut.feature "N1: an IDB that hangs with the connection up (stopped, not dead) — the old call never came back";
part["0000000002_6_7"; 1];
@[system; "kill -STOP ",string IDB; {}];
.ut.match["the hook returns at once and the RDB goes on answering"; {
    t:.z.p; r:call[rp; "afterReplay 7"; 2]; el:.z.p-t;
    (r~`TIMEOUT; el<0D00:00:02; call[rp; "(.rdb.q.shed; count .rdb.q.idbWait)"; 2])}; (0b; 1b; (7; 5))];
.ut.match["the timer period is at the pace (1 s) while the confirmation is awaited"; {call[rp; "(system\"t\"; .rdb.q.idbPaceMs)"; 2]}; (1000i; 1000)];
.ut.true["the unconfirmed load is reported once more (a count of 2), and the RDB still answers 3 s later"; {
    system"sleep 3"; (2; 0b)~call[rp; "(.rdb.q.idbLate; .rdb.q.idbStale)"; 2]}];
@[system; "kill -CONT ",string IDB; {}];
.ut.match["when the IDB resumes it finds the message waiting on the connection, loads, and confirms"; {
    ok:waitFor[{6~call[ip; "count trade"; 3]}; 10]; ok2:waitFor[{()~call[rp; ".rdb.q.idbWait"; 2]}; 5]; (ok; ok2)}; 11b];

.ut.feature "N1: an IDB that does not even answer a connect — one bounded wait per replay, then told again when it is back";
part["0000000003_7_8"; 1];
call[rp; ".rdb.q.idbDrop[]"; 3];
@[system; "kill -STOP ",string IDB; {}];
.ut.match["the hook costs one connect timeout (2 s), not one per message and not for ever; the IDB is marked to be told again and nothing waits"; {
    t:.z.p; r:call[rp; "afterReplay 8"; 5]; el:.z.p-t;
    (r~`TIMEOUT; el<0D00:00:03.5; call[rp; "(.rdb.q.idbStale; .rdb.q.idbWait; logged[`warn; \"Could not tell the IDB the day is 2026.01.06*\"]; logged[`warn; \"Could not have the IDB load the int-partitions of 2026.01.06 up to index 8*\"])"; 2])};
    (0b; 1b; (1b; (); 1b; 1b))];
.ut.match["a second replay right after it (a reconnect) does not wait again"; {
    t:.z.p; r:call[rp; "afterReplay 8"; 2]; el:.z.p-t; (r~`TIMEOUT; el<0D00:00:01)}; (0b; 1b)];
@[system; "kill -CONT ",string IDB; {}];
T1:.z.p;
// (6 s after the last failed message, then once more 6 s later when that attempt falls inside the 10 s in which no second connect is tried)
.ut.match["once the IDB answers again it is told the day and the load from the RDB's timer (once per WDB_SAVER_TIMEOUT_MS, 6 s here — not at the next 60 s tick): the rows the RDB did not take are on the idb tier"; {
    ok:waitFor[{7~call[ip; "count trade"; 3]}; 25]; (ok; (.z.p-T1)<0D00:00:25)}; 11b];
.ut.match["... confirmed, and nothing is stale"; {ok:waitFor[{()~call[rp; ".rdb.q.idbWait"; 2]}; 5]; (ok; call[rp; "(.rdb.q.idbStale; any `error=LOGS[;0])"; 2])}; (1b; (0b; 0b))];
.ut.true["... and the timer is handed back: the housekeeping period again"; {waitFor[{60000i~call[rp; "system\"t\""; 2]}; 5]}];

stop each PIDS;
