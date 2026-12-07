// components/intraday-writedown/tests/unit/wdb-lease-live-test.q — the saver lease between REAL
// processes (review finding N2).
//
// The tickerplant keeps "who is the saver" in memory, and the .saver record is judged on its own
// host only. Two things followed, and wdb-test.q (one process, a faked tickerplant) cannot show
// either:
//   A  the tickerplant RESTARTS while WDB A is in the middle of a merge. A WDB B on another host
//      (or in another container) that shares IDB_DIR and HDB_DIR claimed the role at the new
//      tickerplant, which knew nothing, and recovered and merged the same day at the same time.
//   B  a saver that HANGS in a merge, is evicted by the tickerplant after the busy limit and
//      then resumes was checked at the start of the merge only: it went on to replace the
//      tables the new saver had written.
// Here real q processes talk over real connections and share one disk: a stand-in tickerplant
// running the real src/tp-ext.q (fixtures/live-tp.q), killed and started again on the same port
// to restart it; the real src/idb.q; and WDBs running the real src/wdb.q (fixtures/live-wdb.q).
// "Another host" is a WDB started with -hostTag: what .part.hostTag answers is all the same-host
// checks go by. "Hung in a merge" is a WDB that stops at the midMerge fault point without
// exiting, until the suite lets it go. Nothing between the processes is stubbed. Every process
// listens on a port the system picks (-p 0W; the restarted tickerplants take over the first
// one's), is driven through bounded calls, is stopped by its pid at the end and has a 110 s
// watchdog.
//   D  (review finding L2) the tickerplant is away for longer than an idle holder's limit: the
//      holder, alive all the while, must keep its lease moving, or a WDB on another host takes it.
// Settings here: WDB_SAVER_TIMEOUT_MS 6000 (an idle lease is rewritten every 2 s and may be
// taken over when unchanged for 6 s), the WDBs' busy limit at its default (30 minutes), the
// restarted tickerplant's busy limit 3000 ms, WDB_LEASE_SETTLE_MS 500, TP_RECONNECT_MS 500.
// Run through: q tests/unit/run-unit.q -suite wdb-lease-live -q
tmp:.ut.tmpdir[];
qbin:$[(count .z.X) and count first .z.X; first .z.X; "q"];
fx:.ut.home,"/components/intraday-writedown/tests/unit/fixtures";
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb"; logDir:tmp,"/tplogs";
system"mkdir -p ",idbDir," ",hdbDir," ",logDir;
setenv[`WDB_SAVER_TIMEOUT_MS; "6000"]; setenv[`WDB_SAVER_BUSY_TIMEOUT_MS; ""]; setenv[`TP_RECONNECT_MS; "500"]; setenv[`TPLOG_NAME; "tp"];
setenv[`WDB_FAULT; ""]; setenv[`WDB_REPLAY_CHUNK_ROWS; ""]; setenv[`WDB_LEASE_SETTLE_MS; "500"];

PIDS:`long$();
spawn:{[file;args;lf]
    cmd:"env ",qbin," ",fx,"/",file," -p 0W -home ",.ut.home," -out ",tmp," ",args," -q < /dev/null > ",tmp,"/",lf," 2>&1 & p=$!; ",
        "( sleep 110; if ps -p $p -o command= 2>/dev/null | grep -q '",file,"'; then kill -9 $p; fi ) > /dev/null 2>&1 & echo $p";
    p:"J"$first system cmd;
    PIDS,:p;
    p
 };
stop:{[p] @[system; "kill -CONT ",string[p]," 2>/dev/null; kill -9 ",string[p]," 2>/dev/null; echo"; {}];};
alive:{[p] (enlist "0")~first @[system; "kill -0 ",string[p]," 2>/dev/null; echo $?"; {enlist enlist "1"}]};
has:{[f] not ()~key hsym `$f};
waitFile:{[f;secs] n:0; while[(not has f) and n<secs*20; system"sleep 0.05"; n+:1]; if[has f; system"sleep 0.05"]; has f};
portOf:{[nm] $[waitFile[tmp,"/",nm,".port"; 15]; "J"$first read0 hsym `$tmp,"/",nm,".port"; 0N]};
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
// the current lease, read from the disk as any WDB reads it: the highest generation
lease:{[] e:@[key; hsym `$hdbDir,"/lease$"; ()]; e:$[11h=type e; e where (string e) like "wdb.[0-9]*"; `symbol$()]; e:e where not (string e) like "*.tmp.*";
    $[count e; (kv hdbDir,"/lease$/",string last asc e),enlist[`file]!enlist string last asc e; ()!()]};
closure:{[d] kv hdbDir,"/closed$/",string d};
closedRecs:{[] ns:@[key; hsym `$hdbDir,"/closed$"; ()]; asc {x where not null x} "D"$string $[11h=type ns; ns; `symbol$()]};
rowsOf:{[d;t] @[{count get x}; hsym `$hdbDir,"/",string[d],"/",string[t],"/"; -1]};
ownerOf:{[d;t] kv hdbDir,"/",string[d],"/",string[t],"/.owner"};
stagedNames:{[d] ns:@[key; hsym `$idbDir,"/stage/",string d; ()]; $[11h=type ns; asc ns; `symbol$()]};
go:{[nm;n] (hsym `$tmp,"/",nm,".go.",string n) 0: enlist "go";};

TP:spawn["live-tp.q"; ""; "tp.log"]; tp:portOf "tp";
IDB:spawn["live-idb.q"; "-idbDir ",idbDir," -hdbDir ",hdbDir; "idb.log"]; ip:portOf "idb";
wargs:{[nm] "-name ",nm," -tpPort ",string[tp]," -idbPort ",string[ip]," -hdbDir ",hdbDir," -idbDir ",idbDir," -tplogDir ",logDir};
// a restart of the tickerplant: the process is killed and a new one, which remembers nothing, listens on the same port
restartTp:{[lf] stop TP; system"rm -f ",tmp,"/tp.port"; system"sleep 0.3"; TP::spawn["live-tp.q"; "-port ",string tp; lf]; portOf "tp"};
.ut.match["(the stand-in tickerplant and the IDB are up)"; {(null tp; null ip; call[tp; ".u.eodOwner"; 5])}; (0b; 0b; `saver)];

// ── A ─────────────────────────────────────────────────────────────────────
.ut.feature "N2-A: the tickerplant restarts while WDB A is in the middle of a merge; WDB B on another host touches nothing";
// A day nobody closed, sealed: two rows of trade. A recovers it as soon as it holds the role.
.part.ensureSym:{[r]}; EN:{[t] .Q.en[hsym `$hdbDir] t};
(hsym `$idbDir,"/stage/2026.01.05/0000000000_0_2_end/trade/") set EN ([] time:2#0D09:00; sym:`A`B; price:1 2f);
W1:spawn["live-wdb.q"; wargs["w1"]," -pauseAt midMerge:trade"; "w1.log"]; w1:portOf "w1";
.ut.true["WDB A claims the role, takes the lease, starts the merge of the unclosed day and hangs in the middle of it (the trade table is built, nothing is in the HDB yet)"; {waitFile[tmp,"/w1.paused.1"; 15]}];
.ut.match["... the lease on the shared disk is A's: generation 1 (the epoch of its claim), state merging, the busy limit"; {L:lease[]; (L`file; (L`instance) like "WDB_w1-*"; L`state; L`ttlMs; L`epoch)}; ("wdb.0000000001"; 1b; "merging"; "1800000"; enlist "1")];
.ut.match["... and the tickerplant has A as the holder of the role (not registered yet: it is recovering)"; {call[tp; "(.u.wdb.saver`procName; .u.wdb.live; .u.wdb.epoch)"; 3]}; (`WDB_w1; 0b; 1)];
setenv[`WDB_SAVER_BUSY_TIMEOUT_MS; "3000"];                / the new tickerplant's busy limit (part B); the WDBs keep the default
tp2:restartTp "tp2.log";
setenv[`WDB_SAVER_BUSY_TIMEOUT_MS; ""];
.ut.match["the tickerplant is restarted on the same port: it knows no saver and its epoch is 0"; {(tp2=tp; call[tp; "(null .u.wdb.h; .u.wdb.epoch; .u.wdb.i.limitMs[]; .u.wdb.busyTimeoutMs)"; 5])}; (1b; (1b; 0; 6000; 3000))];
W2:spawn["live-wdb.q"; wargs["w2"]," -hostTag otherhost+ns9"; "w2.log"]; w2:portOf "w2";
.ut.true["WDB B (another host: the .saver record tells it nothing) finds A's lease, which this tickerplant cannot vouch for, and waits"; {
    waitFor[{1b~call[w2; "(.wdb.leaseWaiting) and logged[`warn; \"The saver lease (generation 1) is held by WDB_w1-*\"]"; 3]}; 15]}];
system"sleep 3";                                           / six more reconnect attempts
.ut.match["B keeps trying and claims NOTHING: it never asks the tickerplant for the role, holds no lease, writes no fence, starts no recovery"; {
    (call[w2; "(.wdb.registered; .wdb.held; .wdb.i.claimed; .wdb.leaseGen; .wdb.leaseWaiting; any LOGS[;1] like \"Recovering*\"; any LOGS[;1] like \"*EOD complete*\")"; 3];
     call[tp; "(null .u.wdb.h; .u.wdb.epoch)"; 3])}; ((0b; 0b; 0b; 0N; 1b; 0b; 0b); (1b; 0))];
.ut.match["the disk is as A left it: no closure record, nothing of the day in the HDB, the sealed staging intact, the lease still A's generation 1"; {
    (closedRecs[]; rowsOf[2026.01.05;`trade]; stagedNames 2026.01.05; (lease[])`file)}; (`date$(); -1; enlist `$"0000000000_0_2_end"; "wdb.0000000001")];
go["w1"; 1];
.ut.true["A is let go: it finishes its merge (it still holds the lease) and closes the day"; {waitFor[{2026.01.05 in closedRecs[]}; 15]}];
.ut.match["... once: every row once, the record written by A at the epoch of its claim, the staging removed"; {c:closure 2026.01.05; (rowsOf[2026.01.05;`trade]; c`proc; c`epoch; c`complete; stagedNames 2026.01.05)}; (2; "WDB_w1"; enlist "1"; enlist "1"; `symbol$())];
.ut.true["A then finds its tickerplant gone, reconnects to the new one and registers: a new claim, a new lease generation above its own"; {
    waitFor[{(1b; 2)~call[w1; "(.wdb.registered; .wdb.leaseGen)"; 3]}; 15]}];
.ut.match["... the new tickerplant has A as the live saver at epoch 2 and the lease on disk is generation 2, A's, idle"; {L:lease[]; (call[tp; "(.u.wdb.live; .u.wdb.saver`procName; .u.wdb.epoch)"; 3]; L`file; (L`instance) like "WDB_w1-*"; L`state)}; ((1b; `WDB_w1; 2); "wdb.0000000002"; 1b; "idle")];
.ut.true["B now meets a tickerplant that handed that generation out itself: it asks, and is refused there while A is heard"; {
    waitFor[{1b~call[w2; "logged[`warn; \"Claim refused, another WDB is the saver*\"]"; 3]}; 15]}];
.ut.match["... B still holds nothing and the day is as A closed it"; {(call[w2; "(.wdb.registered; .wdb.held; .wdb.i.claimed; .wdb.leaseGen)"; 3]; rowsOf[2026.01.05;`trade]; (closure 2026.01.05)`proc)}; ((0b; 0b; 0b; 0N); 2; "WDB_w1")];

// ── B ─────────────────────────────────────────────────────────────────────
.ut.feature "N2-B: a saver that hangs in a merge, is evicted and resumes writes nothing more";
.ut.match["three rows are published and A holds them; the next merge A starts will hang in the middle"; {
    call[tp; "pubRows[`trade; ([] time:3#0D09:00; sym:`A`B`C; price:1 2 3f)]"; 3];
    ok:waitFor[{3~call[w1; "count trade"; 3]}; 10];
    (ok; call[w1; "pauseAt \"midMerge:trade\""; 3])}; (1b; "midMerge:trade")];
call[tp; "endOfDay[]"; 3];
.ut.true["end of day: A seals the day, says `merging, builds the trade table and hangs (alive, connected, silent)"; {waitFile[tmp,"/w1.paused.2"; 15]}];
.ut.match["... nothing of the day is in the HDB yet; the lease is A's generation 2, state merging"; {L:lease[]; (rowsOf[2026.01.06;`trade]; L`file; L`state; stagedNames 2026.01.06)}; (-1; "wdb.0000000002"; "merging"; enlist `$"0000000000_0_1_end")];
.ut.true["the tickerplant evicts A after its busy limit (3 s here) for B, whose claim it accepts: B takes the lease over, waits the settle time, closes the day A left and registers"; {
    waitFor[{(1b; 3)~call[w2; "(.wdb.registered; .wdb.leaseGen)"; 3]}; 25]}];
.ut.match["... B says how it got the lease: the tickerplant vouched (it handed out generation 2 itself and has evicted its holder)"; {
    call[w2; "logged[`warn; \"Saver lease taken over from WDB_w1-*\"] and any (LOGS[;1] where LOGS[;0]=`warn) like \"*(generation 2, vouched): generation 3. Waiting 500 ms*\""; 3]}; 1b];
.ut.match["... the day is closed by B: every row once, the record and the table's marker written by B at epoch 3, the staging removed, the lease generation 3"; {
    c:closure 2026.01.06; OWN::ownerOf[2026.01.06;`trade];
    (rowsOf[2026.01.06;`trade]; c`proc; c`epoch; c`complete; OWN`proc; stagedNames 2026.01.06; (lease[])`file; call[tp; "(.u.wdb.live; .u.wdb.saver`procName; .u.wdb.epoch)"; 3])};
    (3; "WDB_w2"; enlist "3"; enlist "1"; "WDB_w2"; `symbol$(); "wdb.0000000003"; (1b; `WDB_w2; 3))];
.ut.true["(A is still alive: hung, not dead)"; {alive W1}];
go["w1"; 2];
.ut.true["A resumes in the middle of its merge and STOPS at its next lease check: the process exits"; {waitFor[{not alive W1}; 15]}];
.ut.match["... saying it was replaced by B, at generation 3"; {
    f:@[read0; hsym `$tmp,"/w1.fatal"; enlist ""]; .ut.like[first f; "This WDB (WDB_w1-*, lease generation 2) was replaced as the saver by WDB_w2-* (lease generation 3): stopping before it writes"]}; 1b];
system"sleep 1";
.ut.match["... and it wrote NOTHING after it resumed: the table in the HDB is the one B placed (same marker, same rows), the closure record is B's, the staging A read from stays removed, the lease is B's"; {
    c:closure 2026.01.06;
    (ownerOf[2026.01.06;`trade]~OWN; rowsOf[2026.01.06;`trade]; c`proc; c`epoch; stagedNames 2026.01.06; (lease[])`file; closedRecs[])};
    (1b; 3; "WDB_w2"; enlist "3"; `symbol$(); "wdb.0000000003"; 2026.01.05 2026.01.06)];
.ut.match["B is the saver and carries on: a row published now is flushed and reported"; {
    call[tp; "pubRows[`trade; ([] time:1#0D09:00; sym:1#`A; price:1#9f)]"; 3];
    call[w2; ".wdb.i.mark[]"; 3];
    ok:waitFor[{(2026.01.07; 1)~call[tp; ".u.wdb.flushedTo"; 3]}; 10];
    (ok; call[w2; "(.wdb.registered; .wdb.leaseGen; .wdb.W)"; 3])}; (1b; (1b; 3; 1))];

// ── C ─────────────────────────────────────────────────────────────────────
.ut.feature "N2-C: a holder that DIED (kill -9: nothing released) on another host, and a tickerplant that restarted: taken over after its own limit";
stop W2;                                                   / an idle holder: its lease says ttlMs 6000 and is not rewritten any more
tp3:restartTp "tp3.log";
W3:spawn["live-wdb.q"; wargs["w3"]," -hostTag thirdhost+ns3"; "w3.log"]; w3:portOf "w3"; T3:.z.p;
.ut.true["a WDB on a third host first waits: the tickerplant (epoch 0) cannot vouch for generation 3"; {waitFor[{1b~call[w3; ".wdb.leaseWaiting"; 3]}; 10]}];
.ut.match["... 3 s later it is still waiting and has claimed nothing"; {system"sleep 3"; (call[w3; "(.wdb.leaseWaiting; .wdb.held; .wdb.leaseGen)"; 3]; call[tp; ".u.wdb.epoch"; 3])}; ((1b; 0b; 0N); 0)];
.ut.true["the lease does not change for the 6 s its holder promised: the WDB takes it over, settles, and registers"; {waitFor[{1b~call[w3; ".wdb.registered"; 3]}; 20]}];
.ut.match["... not before those 6 s had passed, as a new generation above the dead holder's, and it says the lease was stale"; {
    L:lease[];
    ((.z.p-T3)>0D00:00:06; L`file; (L`instance) like "WDB_w3-*"; call[w3; "any (LOGS[;1] where LOGS[;0]=`warn) like \"*(generation 3, stale): generation 4. Waiting 500 ms*\""; 3]; call[tp; "(.u.wdb.live; .u.wdb.saver`procName; .u.wdb.epoch)"; 3])};
    (1b; "wdb.0000000004"; 1b; 1b; (1b; `WDB_w3; 4))];

// ── D ─────────────────────────────────────────────────────────────────────
// Review finding L2. The timer rewrote the lease only while the role was held at the tickerplant,
// and returned before that when there was no tickerplant: a live idle holder's lease stood still
// for as long as the tickerplant was away, and after an outage longer than its limit a WDB on
// another host that had started to watch it found it stale. A tickerplant outage is not the
// holder's death.
.ut.feature "L2: a tickerplant outage longer than the holder's limit does not make a LIVE idle holder's lease stale";
stop TP; system"rm -f ",tmp,"/tp.port";
.ut.true["the tickerplant is gone and the holder (WDB on the third host, generation 4, idle) knows it"; {waitFor[{(0b; 0b; 4)~call[w3; "(.wdb.registered; .wdb.held; .wdb.leaseGen)"; 3]}; 10]}];
S0:"J"$(lease[])`seq; T4:.z.p;
system"sleep 8";                                           / longer than the 6 s the lease promises
.ut.match["8 s without a tickerplant: the lease is still generation 4, the holder's, idle — and it was rewritten all the while (every 2 s: its seq moved at least three times)"; {
    L:lease[]; (L`file; (L`instance) like "WDB_w3-*"; L`state; L`ttlMs; ("J"$L`seq)>=S0+3; alive W3; call[w3; "(.wdb.leaseGen; null .wdb.h)"; 3])};
    ("wdb.0000000004"; 1b; "idle"; "6000"; 1b; 1b; (4; 1b))];
.ut.match["... so a watcher's 6 s never run out: no two looks 2.5 s apart find the same lease text"; {
    a:(lease[])`seq; system"sleep 2.5"; b:(lease[])`seq; system"sleep 2.5"; c:(lease[])`seq; (a~b; b~c)}; 00b];
TP:spawn["live-tp.q"; "-port ",string tp; "tp4.log"]; tp4:portOf "tp";
.ut.true["the tickerplant is back (it remembers nothing): the holder claims again and registers under a new generation above its own, with no watch and no settle wait"; {
    waitFor[{(1b; 5)~call[w3; "(.wdb.registered; .wdb.leaseGen)"; 3]}; 15]}];
.ut.match["... the lease on disk is generation 5, the same WDB's; it took nothing over from anyone, and the tickerplant has it as the live saver at epoch 5"; {
    L:lease[]; (tp4=tp; L`file; (L`instance) like "WDB_w3-*"; call[w3; "any (LOGS[;1] where LOGS[;0]=`warn) like \"*): generation 5. Waiting*\""; 3]; call[tp; "(.u.wdb.live; .u.wdb.saver`procName; .u.wdb.epoch; .u.wdb.issued 5)"; 3] ~ (1b; `WDB_w3; 5; `$L`instance))};
    (1b; "wdb.0000000005"; 1b; 0b; 1b)];

stop each PIDS;
