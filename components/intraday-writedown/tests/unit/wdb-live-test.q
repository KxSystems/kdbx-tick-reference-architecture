// components/intraday-writedown/tests/unit/wdb-live-test.q — the WDB against REAL peers.
//
// wdb-test.q fakes the tickerplant and the IDB, so it cannot show the two defects that only
// exist between processes:
//   S2-1  a second WDB recovered and merged the unclosed days BEFORE the tickerplant refused it
//         (the only earlier guard looked for the saver on its own host);
//   S2-7  a synchronous call to an IDB that is hung (stopped, not dead: it accepts the
//         connection and never answers) blocked the WDB for ever, in the flush and at end of day.
// Here four real q processes talk over real connections: a stand-in tickerplant running the real
// src/tp-ext.q (fixtures/live-tp.q), the real src/idb.q (fixtures/live-idb.q, stopped with
// SIGSTOP to hang it) and two processes running the real src/wdb.q with its own senders, clock
// and timer (fixtures/live-wdb.q). Nothing between them is stubbed. Every process is started
// here on a port the system picks (-p 0W), is driven through bounded calls (a call that does not
// come back in time is a failed assertion, not a hung suite), and is stopped by its pid at the
// end; each also has a watchdog that removes it after 110 s if this suite dies.
// WDB_SAVER_TIMEOUT_MS is 6000 here, so the WDB waits 1 s for the IDB and beats every 2 s.
// Run through: q tests/unit/run-unit.q -suite wdb-live -q
tmp:.ut.tmpdir[];
qbin:$[(count .z.X) and count first .z.X; first .z.X; "q"];
fx:.ut.home,"/components/intraday-writedown/tests/unit/fixtures";
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb"; logDir:tmp,"/tplogs";
system"mkdir -p ",idbDir," ",hdbDir," ",logDir;
setenv[`WDB_SAVER_TIMEOUT_MS; "6000"]; setenv[`WDB_SAVER_BUSY_TIMEOUT_MS; ""]; setenv[`TP_RECONNECT_MS; "500"]; setenv[`TPLOG_NAME; "tp"];
setenv[`WDB_FAULT; ""]; setenv[`WDB_REPLAY_CHUNK_ROWS; ""];

// ── processes ─────────────────────────────────────────────────────────────
PIDS:`long$(); TPSTATE:`unknown;
// start a fixture; a watchdog removes it after 110 s, and only if that pid still runs the fixture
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
// A bounded call: the expression is sent async and its result written to a file by the callee;
// `TIMEOUT when the file is not there after `secs` (the callee is blocked), `NOCONN when it
// cannot be reached.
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
kv:{[f] ls:@[read0; hsym `$f; ()]; ls:ls where ls like "*=*"; i:ls?\:"="; (`$i#'ls)!(i+1)_'ls};
saver:{[] kv idbDir,"/.saver"};
closedRecs:{[] ns:@[key; hsym `$hdbDir,"/closed$"; ()]; asc {x where not null x} "D"$string $[11h=type ns; ns; `symbol$()]};
rowsOf:{[d;t] @[{count get x}; hsym `$hdbDir,"/",string[d],"/",string[t],"/"; -1]};
stagedNames:{[d] ns:@[key; hsym `$idbDir,"/stage/",string d; ()]; $[11h=type ns; asc ns; `symbol$()]};

TP:spawn["live-tp.q"; ""; "tp.log"]; tp:portOf "tp";
IDB:spawn["live-idb.q"; "-idbDir ",idbDir," -hdbDir ",hdbDir; "idb.log"]; ip:portOf "idb";
wargs:{[nm] "-name ",nm," -tpPort ",string[tp]," -idbPort ",string[ip]," -hdbDir ",hdbDir," -idbDir ",idbDir," -tplogDir ",logDir};
.ut.match["(the stand-in tickerplant and the IDB are up)"; {(null tp; null ip; call[tp; ".u.eodOwner"; 5])}; (0b; 0b; `saver)];

// ── S2-1 ──────────────────────────────────────────────────────────────────
.ut.feature "S2-1: with a live saver, a second WDB process recovers and merges nothing — the tickerplant refuses its claim first";
W1:spawn["live-wdb.q"; wargs "w1"; "w1.log"]; w1:portOf "w1";
.ut.true["the first WDB claims the role and registers at the real tickerplant"; {waitFor[{1b~call[w1; ".wdb.registered"; 3]}; 15]}];
.ut.match["... the TP records it as the live saver, and the fence on disk names it with state=registered"; {
    s:saver[]; (call[tp; "(.u.wdb.live; .u.wdb.saver`procName; .u.wdb.epoch)"; 3]; (s`instance) like "WDB_w1-*"; s`state)}; ((1b; `WDB_w1; 1); 1b; "registered")];
// Two days nobody closed appear on disk while the saver is live and idle: one sealed (its merge
// needs no commit), one with only its TP log (its recovery commits a partition, then merges).
EN:{[t] .Q.en[hsym `$hdbDir] t};
(hsym `$idbDir,"/stage/2026.01.05/0000000000_0_2_end/trade/") set EN ([] time:2#0D09:00; sym:`A`B; price:1 2f);
{[f;ms] f set (); h:hopen f; {[h;m] h enlist m}[h] each ms; hclose h;}[hsym `$logDir,"/tp2026.01.04"; {(`upd; `trade; (0D09:00+x*0D00:00:01; `C`A`B x mod 3; `float$x))} each til 3];
W2:spawn["live-wdb.q"; wargs "w2"; "w2.log"]; w2:portOf "w2";
.ut.true["the second WDB is refused at its CLAIM"; {waitFor[{1b~call[w2; "logged[`warn; \"Claim refused, another WDB is the saver*\"]"; 3]}; 15]}];
system"sleep 2";                                           / four more reconnect attempts (TP_RECONNECT_MS is 500)
.ut.match["it keeps trying and is refused every time; it never holds the role, never writes the fence, never starts a recovery"; {
    r:call[w2; "(.wdb.registered; .wdb.held; .wdb.i.claimed; 2<=sum (LOGS[;1] where LOGS[;0]=`warn) like \"Claim refused*\"; any LOGS[;1] like \"Recovering*\"; any LOGS[;1] like \"*EOD complete*\")"; 3]; r}; (0b; 0b; 0b; 1b; 0b; 0b)];
.ut.match["the disk is as it was: no closure record, no HDB partition, the sealed staging intact, nothing committed for the day that has only a log, no build left"; {
    (closedRecs[]; rowsOf[2026.01.04;`trade]; rowsOf[2026.01.05;`trade]; stagedNames 2026.01.05; stagedNames 2026.01.04; count @[key; hsym `$idbDir,"/wip"; ()])};
    (`date$(); -1; -1; enlist `$"0000000000_0_2_end"; `symbol$(); 0)];
.ut.match["the first WDB is still the saver, at the same epoch, and the fence still names it"; {(call[tp; "(.u.wdb.live; .u.wdb.saver`procName; .u.wdb.epoch)"; 3]; (saver[]`instance) like "WDB_w1-*")}; ((1b; `WDB_w1; 1); 1b)];
stop W1;
.ut.true["when the saver dies the second WDB's next claim is accepted and it registers"; {waitFor[{1b~call[w2; ".wdb.registered"; 3]}; 15]}];
.ut.match["... and only then did it recover the two days: both closed, every row once, the staging of the sealed day removed"; {
    (closedRecs[]; rowsOf[2026.01.04;`trade]; rowsOf[2026.01.05;`trade]; stagedNames 2026.01.05)}; (2026.01.04 2026.01.05; 3; 2; `symbol$())];
.ut.match["the TP has it as the live saver above the dead one's epoch, the fence names it, and the closed dates were reported"; {
    s:saver[]; (call[tp; "(.u.wdb.live; .u.wdb.saver`procName; .u.wdb.epoch; .u.wdb.closed)"; 3]; (s`instance) like "WDB_w2-*"; s`state)}; ((1b; `WDB_w2; 2; 2026.01.04 2026.01.05); 1b; "registered")];

// ── S2-7 ──────────────────────────────────────────────────────────────────
.ut.feature "S2-7: the IDB is never waited for — a healthy one confirms the load, a hung one costs a bounded delay";
.ut.match["a healthy IDB: a published message, a cut, the partition committed, the IDB loads it and confirms, and only then is the flush reported"; {
    call[tp; "pubRows[`trade; ([] time:2#0D09:00; sym:`A`B; price:1 2f)]"; 3];
    call[w2; ".wdb.i.mark[]"; 3];
    ok:waitFor[{(2026.01.06; 1)~call[tp; ".u.wdb.flushedTo"; 3]}; 10];
    (ok; call[ip; "(.idb.date; count trade)"; 3]; call[w2; "(.wdb.W; count trade; count .wdb.i.idbWait)"; 3]; stagedNames 2026.01.06)};
    (1b; (2026.01.06; 2); (1; 0; 0); enlist `$"0000000000_0_1")];
@[system; "kill -STOP ",string IDB; {}];                            / hung, not dead: it accepts connections and bytes and answers nothing
.ut.match["a hung IDB: the next cut still commits and RETURNS — the WDB answers a call right after it (the old synchronous load never came back)"; {
    call[tp; "pubRows[`trade; ([] time:3#0D09:01; sym:`A`B`C; price:3 4 5f)]"; 3];
    call[w2; ".wdb.i.mark[]"; 3];
    ok:waitFor[{2~call[w2; ".wdb.W"; 2]}; 5];
    (ok; call[w2; "(.wdb.W; count trade; .wdb.state)"; 3]; stagedNames 2026.01.06)}; (1b; (2; 0; `idle); `$("0000000000_0_1";"0000000001_1_2"))];
.ut.true["the flush is reported to the TP without the IDB once the bound (1 s here) has passed, with a warning"; {
    ok:waitFor[{(2026.01.06; 2)~call[tp; ".u.wdb.flushedTo"; 3]}; 10];
    ok and 1b~call[w2; "logged[`warn; \"The IDB has not confirmed a load within 1000 ms*\"]"; 3]}];
.ut.true["... and not before it: the report left at least 0.9 s after the partition was committed"; {
    a:call[w2; ".wdb.lastFlush"; 3]; b:call[tp; ".u.wdb.flushedAt"; 3];
    (-12h=type a) and (-12h=type b) and (b-a)>=0D00:00:00.9}];
.ut.true["the heartbeat goes on: the TP keeps hearing the saver and does not consider it silent"; {
    h0:call[tp; ".u.wdb.heard"; 3]; system"sleep 3"; r:call[tp; "(.u.wdb.heard; .u.wdb.i.silent[]; .u.wdb.live; .u.wdb.saver`procName)"; 3];
    (r[0]>h0) and (r 1 2 3)~(0b; 1b; `WDB_w2)}];
.ut.match["end of day with the IDB still hung: the day is sealed, merged, closed and acknowledged; the saver was not evicted"; {
    call[tp; "endOfDay[]"; 3];
    ok:waitFor[{2026.01.06 in call[tp; ".u.wdb.closed"; 3]}; 15];
    TPSTATE::call[tp; ".u.wdb.state"; 3];                 / the very next call: the WDB says idle right behind the acknowledgement
    (ok; rowsOf[2026.01.06;`trade]; 2026.01.06 in closedRecs[]; call[tp; "(.u.wdb.live; .u.wdb.saver`procName; count .u.wdb.unacked; .u.wdb.epoch)"; 3]; call[w2; "(.wdb.date; .wdb.state; .wdb.registered)"; 3])};
    (1b; 5; 1b; (1b; `WDB_w2; 0; 2); (2026.01.07; `idle; 1b))];
// F1: the state the TP holds decides the silence limit (.u.wdb.i.limitMs). The WDB went back to
// idle without saying so, and the TP kept `merging (the 30 minute limit) until the next periodic
// beat, up to a third of WDB_SAVER_TIMEOUT_MS later.
.ut.match["once the TP has the day's acknowledgement it also knows the saver is idle again: the idle silence limit applies from then, not from the next periodic beat"; {(TPSTATE; call[tp; ".u.wdb.i.limitMs[]"; 3])}; (`idle; 6000)];
@[system; "kill -CONT ",string IDB; {}];
// q's connect is a handshake the server must answer, so while the IDB was hung the WDB could not
// even open a connection to tell it the new day: that timed out (bounded) and is told again.
.ut.true["when the IDB answers again the WDB tells it the day once more (within WDB_SAVER_TIMEOUT_MS, 6 s here): it stops serving the closed day"; {waitFor[{(2026.01.07; 0)~call[ip; "(.idb.date; count trade)"; 3]}; 20]}];

stop each PIDS;
