// components/intraday-writedown/tests/unit/wdb-lease-fault-live-test.q — the saver lease between
// REAL processes when something is wrong with it (v2 review findings F1, F2, F3 and the L2
// decision). wdb-test.q shows each rule with a faked tickerplant and seams; here nothing is
// stubbed: a stand-in tickerplant running the real src/tp-ext.q (fixtures/live-tp.q), the real
// src/idb.q, and WDBs running the real src/wdb.q (fixtures/live-wdb.q) over real connections
// and one shared disk, with the real kill, ps, ln and chmod.
//   E  (F1) the lease directory cannot be written (chmod 555: what a read-only mount or a
//      permission error gives). Every failure of the take used to read as "another WDB has
//      it": the WDB claimed at the tickerplant (an epoch), was "refused" the lease, dropped the
//      connection and tried again every TP_RECONNECT_MS, for ever. It must claim NOTHING, say
//      why, and become the saver as soon as the directory can be written.
//   F  (F2) .wdb.resetDay called on a STANDBY moved the live saver's staging to quarantine/.
//   G  (L2) a holder that is alive but cut off from the tickerplant — the tickerplant came back
//      at another address, which the holder does not reach — keeps its lease for as long as it
//      runs: a WDB at the new tickerplant waits, however long, and its log names the call that
//      overrides it; .wdb.breakLease[] then hands the role over and the old holder stands down.
//   H  (F3) a WDB on the holder's own host that cannot examine the holder's pid (no ps on its
//      PATH, as in a minimal image) took the holder for dead and replaced it at once, alive and
//      registered. It must wait.
// "Another host" is a WDB started with -hostTag (what .part.hostTag answers is all the same-host
// checks go by). Every process listens on a port the system picks, is driven through bounded
// calls, is stopped by its pid at the end and has a 110 s watchdog.
// Settings here: WDB_SAVER_TIMEOUT_MS 6000 (an idle lease is rewritten every 2 s and may be
// taken over when unchanged for 6 s), WDB_LEASE_SETTLE_MS 500, TP_RECONNECT_MS 500.
// Run through: q tests/unit/run-unit.q -suite wdb-lease-fault-live -q
tmp:.ut.tmpdir[];
qbin:$[(count .z.X) and count first .z.X; first .z.X; "q"];
qabs:{$[count x; first x; qbin]} @[system; "command -v ",qbin; {()}];       / the q binary by its path: section H starts one with another PATH
fx:.ut.home,"/components/intraday-writedown/tests/unit/fixtures";
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb"; logDir:tmp,"/tplogs"; leaseDir:hdbDir,"/lease$";
system"mkdir -p ",idbDir," ",hdbDir," ",logDir;
setenv[`WDB_SAVER_TIMEOUT_MS; "6000"]; setenv[`WDB_SAVER_BUSY_TIMEOUT_MS; ""]; setenv[`TP_RECONNECT_MS; "500"]; setenv[`TPLOG_NAME; "tp"];
setenv[`WDB_FAULT; ""]; setenv[`WDB_REPLAY_CHUNK_ROWS; ""]; setenv[`WDB_LEASE_SETTLE_MS; "500"];

PIDS:`long$();
// `pre` goes between env and the q binary (section H: PATH=<a directory without ps>)
spawnWith:{[pre;file;args;lf]
    cmd:"env ",pre," ",qabs," ",fx,"/",file," -p 0W -home ",.ut.home," -out ",tmp," ",args," -q < /dev/null > ",tmp,"/",lf," 2>&1 & p=$!; ",
        "( sleep 110; if ps -p $p -o command= 2>/dev/null | grep -q '",file,"'; then kill -9 $p; fi ) > /dev/null 2>&1 & echo $p";
    p:"J"$first system cmd;
    PIDS,:p;
    p
 };
spawn:spawnWith[""];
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
leaseNames:{[] e:@[key; hsym `$leaseDir; ()]; $[11h=type e; asc e; `symbol$()]};
// the current lease, read from the disk as any WDB reads it: the highest generation
lease:{[] e:leaseNames[]; e:e where (string e) like "wdb.[0-9]*"; e:e where not (string e) like "*.tmp.*";
    $[count e; (kv leaseDir,"/",string last asc e),enlist[`file]!enlist string last asc e; ()!()]};
stagedNames:{[d] ns:@[key; hsym `$idbDir,"/stage/",string d; ()]; $[11h=type ns; asc ns; `symbol$()]};
quarantined:{[] ns:@[key; hsym `$idbDir,"/quarantine"; ()]; $[11h=type ns; ns; `symbol$()]};
// a WDB's warnings and errors that match a pattern (the fixture keeps its log in LOGS)
said:{[port;lvl;pat] 1b~call[port; "any (LOGS[;1] where LOGS[;0]=`",string[lvl],") like \"",pat,"\""; 3]};

TP:spawn["live-tp.q"; ""; "tp.log"]; tp:portOf "tp";
IDB:spawn["live-idb.q"; "-idbDir ",idbDir," -hdbDir ",hdbDir; "idb.log"]; ip:portOf "idb";
wargs:{[nm;tpp] "-name ",nm," -tpPort ",string[tpp]," -idbPort ",string[ip]," -hdbDir ",hdbDir," -idbDir ",idbDir," -tplogDir ",logDir};
// a tickerplant that came back at ANOTHER address: a new process, which remembers nothing, on a new port
newTp:{[lf] system"rm -f ",tmp,"/tp.port"; p:spawn["live-tp.q"; ""; lf]; (p; portOf "tp")};
.ut.match["(the stand-in tickerplant and the IDB are up)"; {(null tp; null ip; call[tp; ".u.eodOwner"; 5])}; (0b; 0b; `saver)];
D:2026.01.06;                                              / the stand-in tickerplant's date

// ── E ─────────────────────────────────────────────────────────────────────
.ut.feature "F1-E: a lease directory that cannot be written is not 'another WDB has it': the WDB claims nothing, says why, and takes the role once it can";
ROOT:`root~.z.u;                                           / as root the mode is not enforced: the section's checks are skipped, the WDB simply registers
system"mkdir -p '",leaseDir,"'; chmod 555 '",leaseDir,"'";
W1:spawn["live-wdb.q"; wargs["w1"; tp]; "w1.log"]; w1:portOf "w1";
$[ROOT; .ut.skip["F1-E (a lease directory this user cannot write)"; "runs as root: chmod 555 is not enforced"]; [
    .ut.true["WDB A starts on an HDB whose lease$ it cannot write: it finds out (a real write refused by the OS, no seam) and says so in .wdb.leaseError"; {
        waitFor[{1b~call[w1; "0<count .wdb.leaseError"; 3]}; 15]}];
    system"sleep 3";                                       / six more reconnect attempts
    .ut.match["... it holds nothing: not registered, no role, no lease, not 'waiting on another WDB's lease' — and the reason is the OS's"; {
        call[w1; "(.wdb.registered; .wdb.held; .wdb.i.claimed; .wdb.leaseGen; .wdb.leaseWaiting; (.wdb.status[])[`leaseError] like \"no file can be written in *\")"; 3]}; (0b; 0b; 0b; 0N; 0b; 1b)];
    .ut.match["... and it never asked the tickerplant for the role: no saver there and its epoch is still 0 (it used to rise with every attempt)"; {call[tp; "(null .u.wdb.h; .u.wdb.epoch)"; 3]}; (1b; 0)];
    .ut.match["... the log has the error, once (not once per attempt), and nowhere says another WDB has the lease"; {
        (call[w1; "sum (LOGS[;1] where LOGS[;0]=`error) like \"The saver lease cannot be created under *\""; 3]; said[w1; `error; "*This is NOT another WDB holding it. This WDB does not take the saver role*"];
         said[w1; `warn; "*another WDB has it*"]; said[w1; `warn; "*held by*"])}; (1i; 1b; 0b; 0b)];
    .ut.match["... nothing was created: no lease generation, no leftover temp file, no .saver"; {(count leaseNames[]; has idbDir,"/.saver")}; (0; 0b)]]];
system"chmod 755 '",leaseDir,"'";
.ut.true["the directory becomes writable: at its next reconnect A claims, takes lease generation 1 and registers"; {waitFor[{(1b; 1)~call[w1; "(.wdb.registered; .wdb.leaseGen)"; 3]}; 15]}];
.ut.match["... the error is cleared, the lease on disk is A's, and the tickerplant has A as the live saver at epoch 1"; {
    L:lease[]; (call[w1; ".wdb.leaseError"; 3]; L`file; (L`instance) like "WDB_w1-*"; call[tp; "(.u.wdb.live; .u.wdb.saver`procName; .u.wdb.epoch)"; 3])}; (""; "wdb.0000000001"; 1b; (1b; `WDB_w1; 1))];

// ── F ─────────────────────────────────────────────────────────────────────
.ut.feature "F2-F: .wdb.resetDay on a standby does not move the live saver's staging";
.ut.match["three rows are published and A flushes them: the day has staging, A's"; {
    call[tp; "pubRows[`trade; ([] time:3#0D09:00; sym:`A`B`C; price:1 2 3f)]"; 3];
    ok:waitFor[{3~call[w1; "count trade"; 3]}; 10];
    call[w1; ".wdb.i.mark[]"; 3];
    (ok; waitFor[{0<count stagedNames D}; 10])}; 11b];
STAGED:stagedNames D;
W2:spawn["live-wdb.q"; wargs["w2"; tp]," -hostTag otherhost+ns9"; "w2.log"]; w2:portOf "w2";
.ut.true["WDB B (another host) is a standby: the tickerplant, which handed A its lease, refuses B's claim while A is heard"; {waitFor[{said[w2; `warn; "Claim refused, another WDB is the saver*"]}; 15]}];
.ut.match["an operator calls .wdb.resetDay on B, the wrong process: refused with a signal that says why and names the override"; {
    r:call[w2; ".wdb.resetDay 2026.01.06"; 5];
    (first r; (last r) like "resetDay: refused, nothing moved (this WDB is not the saver; the override is .wdb.resetDayUnfenced): WDB_w1-* holds the saver lease (generation 1, state idle) and may be alive")}; (`ERR; 1b)];
.ut.match["... A's staging is where it was, nothing is in quarantine/, and A is still the registered saver with its rows flushed"; {
    (STAGED~stagedNames D; count quarantined[]; call[w1; "(.wdb.registered; .wdb.leaseGen; .wdb.W)"; 3]; call[w2; "(.wdb.registered; .wdb.leaseGen)"; 3])}; (1b; 0; (1b; 1; 1); (0b; 0N))];
stop W2;

// ── G ─────────────────────────────────────────────────────────────────────
.ut.feature "L2-G: a holder alive but cut off from the tickerplant keeps its lease, however long; the standby's log names .wdb.breakLease[], which hands the role over";
stop TP;
.ut.true["the tickerplant is gone and A (generation 1, alive) knows it"; {waitFor[{(0b; 0b; 1)~call[w1; "(.wdb.registered; .wdb.held; .wdb.leaseGen)"; 3]}; 10]}];
x:newTp "tp2.log"; TP2:x 0; tpB:x 1;
.ut.match["the tickerplant comes back at another address, which A does not reach (A keeps dialling the old one): it knows no saver, its epoch is 0"; {(tpB=tp; call[tpB; "(null .u.wdb.h; .u.wdb.epoch)"; 5])}; (0b; (1b; 0))];
W3:spawn["live-wdb.q"; wargs["w3"; tpB]," -hostTag thirdhost+ns3"; "w3.log"]; w3:portOf "w3"; T3:.z.p;
.ut.true["WDB C, at the new tickerplant on a third host, finds A's lease, which that tickerplant cannot vouch for, and waits"; {waitFor[{1b~call[w3; ".wdb.leaseWaiting"; 3]}; 10]}];
system"sleep 9";                                           / one and a half times the 6 s after which an unchanged idle lease is taken over
.ut.match["9 s later — past the 6 s limit — C is still waiting and has claimed nothing: A rewrites its lease, and a live holder's lease is not taken by a timeout"; {
    L:lease[];
    ((.z.p-T3)>0D00:00:09; call[w3; "(.wdb.leaseWaiting; .wdb.held; .wdb.leaseGen; .wdb.registered)"; 3]; call[tpB; "(null .u.wdb.h; .u.wdb.epoch)"; 3]; L`file; (L`instance) like "WDB_w1-*"; alive W1)};
    (1b; (1b; 0b; 0N; 0b); (1b; 0); "wdb.0000000001"; 1b; 1b)];
.ut.match["... C's log says that A is alive, why it waits, and the exact call that overrides it, with C's own port"; {
    m:call[w3; "{x where x like \"*that WDB is ALIVE*\"} LOGS[;1] where LOGS[;0]=`warn"; 3];
    t:"call .wdb.breakLease[] on THIS process (port ",string[w3],"): q) h:hopen ",string[w3],"; h\".wdb.breakLease[]\"";
    (0<count m; (first m) like "The saver lease (generation 1) is held by WDB_w1-*"; t~neg[count t]#first m; said[w3; `warn; "Saver lease taken over*"])}; (1b; 1b; 1b; 0b)];
// (round-2 review S2-1: the reset is asked for in the same message as the override, so it runs before C's timer can take the lease over.
// It used to go through here — "the operator has declared the holder dead" — and moved the staging of A, which is alive and holds the lease.)
.ut.match["the operator does what the log says, on C: .wdb.breakLease[] answers with the holder it overrides; a .wdb.resetDay on C right behind it, BEFORE the takeover, is refused — A is alive, the lease is still its own, and its staging stays where it flushed it"; {
    r:call[w3; "{a:.wdb.breakLease[]; b:@[.wdb.resetDay; 2026.01.06; {x}]; (a; b; .wdb.leaseGen)}[]"; 5];
    if[(-11h=type r) or not 3=count r; :r];                  / `TIMEOUT, `NOCONN, or (`ERR; text)
    // the signal is cut at about 250 characters and carries the instance name (the host name is in it): the reason comes first; the log has it whole
    ($[10h=type r 0; (r 0) like "WDB_w1-*"; r 0];
     $[10h=type r 1; (r 1) like "resetDay: refused, nothing moved (lease not taken over yet: call again after the takeover; the override is .wdb.resetDayUnfenced): WDB_w1-*"; r 1];
     r 2; STAGED~stagedNames D; count quarantined[];
     said[w3; `error; "*holds the saver lease (generation 1, state idle) and .wdb.breakLease?? has not taken it over yet. The override takes the lease at this WDB's next connect to the tickerplant*"])};
    (1b; 1b; 0N; 1b; 0; 1b)];
.ut.true["C takes the lease at its next connect (forced, after the settle wait), and registers under generation 2"; {waitFor[{(1b; 2)~call[w3; "(.wdb.registered; .wdb.leaseGen)"; 3]}; 15]}];
.ut.match["... saying so, and the lease on disk is C's"; {L:lease[]; (said[w3; `warn; "*(generation 1, forced): generation 2. Waiting 500 ms*"]; L`file; (L`instance) like "WDB_w3-*")}; (1b; "wdb.0000000002"; 1b)];
.ut.true["A, still without a tickerplant, finds the higher generation at its next look and stands down: it gives the lease up, stays alive, and writes nothing"; {
    waitFor[{(1b; 1b)~(alive W1; call[w1; "(null .wdb.leaseGen) and logged[`warn; \"*had no tickerplant the saver lease was taken by WDB_w3-*\"]"; 3])}; 15]}];
stop W1;

// ── H ─────────────────────────────────────────────────────────────────────
.ut.feature "F3-H: a WDB that cannot examine the holder's pid (no ps on its PATH) does not take a live holder on its own host for dead";
// a PATH with everything of /bin and /usr/bin but ps: what a minimal image looks like to .wdb.i.cmdOf
NOPS:tmp,"/nops";
system"mkdir -p '",NOPS,"'; for f in /bin/* /usr/bin/*; do b=${f##*/}; [ \"$b\" = ps ] || [ -e '",NOPS,"'/\"$b\" ] || ln -s \"$f\" '",NOPS,"'/\"$b\"; done; echo";
.ut.match["(that PATH has kill's shell, ln, mkdir and rm, and no ps)"; {(has NOPS,"/ln"; has NOPS,"/mkdir"; has NOPS,"/rm"; has NOPS,"/ps")}; 1110b];
x:newTp "tp3.log"; TP3:x 0; tpC:x 1;
// the same host as C (the same host tag), another tickerplant that remembers nothing: only the pid can tell this WDB whether C is alive
W4:spawnWith["PATH='",NOPS,"'"; "live-wdb.q"; wargs["w4"; tpC]," -hostTag thirdhost+ns3"; "w4.log"]; w4:portOf "w4";
.ut.match["(WDB D runs without ps: the command line of a live pid is unknown to it, and what runs under C's pid is `unknown, not `other)"; {
    call[w4; "(.wdb.i.cmdOf .z.i; .wdb.i.pidState ",string[W3],"; first .wdb.i.procOf ",string[W3],")"; 3]}; (""; `alive; `unknown)];
.ut.true["D finds C's lease and .saver record (its own host, a pid it cannot examine): it does NOT take C for dead — it waits"; {
    waitFor[{1b~call[w4; "(.wdb.leaseWaiting) and logged[`warn; \"The holder of that lease ran on this host as pid ",string[W3]," and its process cannot be examined from here*\"]"; 3]}; 15]}];
system"sleep 3";
.ut.match["... 3 s and six attempts later D has claimed nothing, and C — alive all along — is still the registered saver under its generation 2 (it used to be replaced at once, and stopped at its next check)"; {
    L:lease[];
    (call[w4; "(.wdb.leaseWaiting; .wdb.held; .wdb.i.claimed; .wdb.leaseGen; .wdb.registered)"; 3]; call[tpC; "(null .u.wdb.h; .u.wdb.epoch)"; 3];
     alive W3; call[w3; "(.wdb.registered; .wdb.leaseGen)"; 3]; L`file; (L`instance) like "WDB_w3-*"; has tmp,"/w3.fatal")};
    ((1b; 0b; 0b; 0N; 0b); (1b; 0); 1b; (1b; 2); "wdb.0000000002"; 1b; 0b)];
.ut.match["C goes on saving: a row published at its tickerplant is flushed and reported"; {
    call[tpB; "pubRows[`trade; ([] time:1#0D09:00; sym:1#`A; price:1#9f)]"; 3];
    ok:waitFor[{0<call[w3; "count trade"; 3]}; 10];
    call[w3; ".wdb.i.mark[]"; 3];
    (ok; waitFor[{call[w3; "0<.wdb.W"; 3]}; 10]; call[w3; "(.wdb.registered; .wdb.leaseGen)"; 3])}; (1b; 1b; (1b; 2))];

stop each PIDS;
