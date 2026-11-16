// components/query-scaling/tests/unit/failover-test.q — one leader RDB per stack: the
// registration wrapper and the failover promotion that src/tp-ext.q installs on the TP, and
// the RDB-side pieces of core/src/rdb.q they rely on (.rdb.addHdb on a follower, the loud
// end-of-day failure in .u.end).
//
// No stack: core/utils/main.q and core/src/u.q are loaded (the registry and the close-hook
// chain), the core .u.regRDB is replaced by one that keys on .u.qs.caller[] instead of .z.w so
// the suite can play several RDB handles, and .u.qs.rdbCall records what the TP would send an
// RDB instead of sending it. The rdb.q definitions are loaded alone with .ut.loadDefs.
// Run through: q tests/unit/run-unit.q -suite failover -q
home:$[count h:getenv`RA_HOME; h; first system"pwd"];
system"l ",home,"/core/utils/main.q";
system"l ",home,"/core/src/u.q";
.u.t:`symbol$();                                   / tick.q sets the table list; the core close hook reads it
CUR:0i;                                            / the handle "calling" the TP
.u.regRDB:{[pn;leader] `.u.RDB_CONNECTIONS upsert (CUR; `$$[10h=abs type pn; pn; string pn]; 1b; leader)};
system"l ",home,"/components/query-scaling/src/tp-ext.q";
.u.qs.caller:{[] CUR};
CALLS:(); LOGS:();
.u.qs.rdbCall:{[h;msg] CALLS,:enlist (h;msg); `ok};
.log.warn:{[m] LOGS,:enlist $[10h=type m; m; " " sv {$[10h=type x; x; .Q.s1 x]} each m]};
.log.error:.log.warn; .log.info:.log.warn;             / info too: .u.qs.promote reports the peer list at info
logged:{[s] any 0<count each LOGS ss\: s};
reset:{[] delete from `.u.RDB_CONNECTIONS; delete from `.u.RDB_HDBS; CALLS::(); LOGS::()};
// an RDB connects on handle h, asks for `leader` and reads back what the TP recorded (the
// handshake core/src/rdb.q performs)
connect:{[h;pn;leader] CUR::h; .u.regRDB[pn;leader]; .u.RDB_CONNECTIONS[h;`leader]};
alive:{[] select procName, leader from .u.RDB_CONNECTIONS where alive};
close:{[h] .z.pc h};                                / the TP's close chain: core marks dead, then failover

.ut.feature "the extension is installed";
.ut.true["the core registration is kept as .u.qs.regRDBCore"; {`regRDBCore in key `.u.qs}];
.ut.true["every helper lives under .u.qs, none under .u.i (tick.q reassigns .u.i as its message counter)"; {all `regRDBCore`rdbCall`caller`promote`allHdbPeers in key `.u.qs}];
.ut.true["the failover hook is on the close chain"; {`rdbFailover in key .hooks.pc}];
.ut.match["the HDB-list registry starts empty"; {count .u.RDB_HDBS}; 0];

.ut.feature "registration: at most one leader";
.ut.true["the first -role leader is registered as leader"; {reset[]; connect[10i;`RDB;1b]}];
.ut.false["a follower stays a follower"; {connect[11i;`RDB_0;0b]}];
.ut.false["a second -role leader is registered as a follower"; {connect[12i;`RDB_1;1b]}];
.ut.true["... with a warning naming the holder"; {logged["asked to be leader"] and logged["RDB_1"]}];   / the stub joins format and args
.ut.match["exactly one alive leader"; {exec procName from alive[] where leader}; enlist `RDB];
.ut.false["a follower is NOT promoted at registration when no leader is alive"; {reset[]; connect[20i;`RDB_0;0b]}];
.ut.true["... the next -role leader takes the role"; {connect[21i;`RDB;1b]}];
.ut.match["re-registration under the same procName supersedes the stale alive row"; {reset[]; connect[30i;`RDB;1b]; connect[31i;`RDB;1b]; (exec handle from .u.RDB_CONNECTIONS where alive; exec leader from .u.RDB_CONNECTIONS where handle=30i)}; (enlist 31i; enlist 0b)];
.ut.true["... and keeps the role"; {.u.RDB_CONNECTIONS[31i;`leader]}];
.ut.match["closing the superseded handle triggers no failover (no leader flag on it)"; {close 30i; (count CALLS; exec procName from alive[] where leader)}; (0; enlist `RDB)];

.ut.feature "HDB reload lists announced by the RDBs";
.ut.match["an announcement is stored by procName"; {reset[]; .u.rdbHdbs["RDB"; ("localhost";"localhost";"localhost"); ("5012";"5041";"5044")]; .u.RDB_HDBS[`RDB]}; `hosts`ports!(("localhost";"localhost";"localhost");("5012";"5041";"5044"))];
.ut.match["a re-announcement replaces it"; {.u.rdbHdbs[`RDB; enlist "localhost"; enlist "5012"]; count .u.RDB_HDBS[`RDB;`ports]}; 1];
.ut.match["the union over every RDB is distinct, first seen first"; {.u.rdbHdbs[`RDB; ("localhost";"localhost"); ("5012";"5041")]; .u.rdbHdbs[`RDB_0; enlist "localhost"; enlist "5041"]; .u.rdbHdbs[`RDB_1; enlist "localhost"; enlist "5044"]; .u.qs.allHdbPeers[]}; (("localhost";"5012");("localhost";"5041");("localhost";"5044"))];

.ut.feature "failover: the leader's close promotes a follower with every HDB peer";
setup:{[] reset[]; connect[40i;`RDB;1b]; connect[41i;`RDB_0;0b]; connect[42i;`RDB_1;0b];
    .u.rdbHdbs[`RDB; ("localhost";"localhost";"localhost"); ("5012";"5041";"5044")];
    .u.rdbHdbs[`RDB_0; enlist "localhost"; enlist "5041"]; .u.rdbHdbs[`RDB_1; enlist "localhost"; enlist "5044"]; CALLS::(); LOGS::()};
.ut.match["closing a follower changes nothing"; {setup[]; close 42i; (count CALLS; exec procName from alive[] where leader)}; (0; enlist `RDB)];
.ut.match["closing the leader promotes the first alive follower"; {setup[]; close 40i; exec procName from alive[] where leader}; enlist `RDB_0];
.ut.match["... the dead leader's row is no longer a leader"; {.u.RDB_CONNECTIONS[40i;`alive`leader]}; 00b];
.ut.match["... the follower was told to set MAIN_FLAG first"; {(first CALLS)[0], (first CALLS)[1] 1}; (41i; 1b)];
.ut.match["... then handed every announced HDB peer, including the dead leader's"; {{(x[1] 1; x[1] 2)} each 1_CALLS}; (("localhost";"5012");("localhost";"5041");("localhost";"5044"))];
.ut.match["... through .rdb.addHdb"; {distinct {first x 1} each 1_CALLS}; enlist `.rdb.addHdb];
.ut.true["... and logged the peer list"; {logged["HDB peer(s)"] and logged["localhost:5044"]}];
.ut.match["a returning -role leader now rejoins as a follower"; {connect[43i;`RDB;1b]}; 0b];
.ut.match["... so there is still exactly one leader"; {exec procName from alive[] where leader}; enlist `RDB_0];
// Promotion order is registration order among the alive rows (tp-ext.q header, README "promotes
// the first alive follower"): RDB_1 on 42i registered before the returned RDB on 43i, and the
// registry does not record the role a process ASKED for, so the returned -role leader has no
// precedence.
.ut.match["closing the promoted leader promotes the next alive RDB in registration order (RDB_1, not the returned core RDB)"; {CALLS::(); close 41i; exec procName from alive[] where leader}; enlist `RDB_1];
.ut.match["... the promotion amended the existing 42i row (no new key) and only it"; {(exec handle from .u.RDB_CONNECTIONS where leader; count .u.RDB_CONNECTIONS)}; (enlist 42i; 4)];
.ut.false["... the returned -role leader is still a follower"; {.u.RDB_CONNECTIONS[43i;`leader]}];
.ut.match["closing that leader too promotes the returned core RDB (the last alive)"; {CALLS::(); close 42i; (exec procName from alive[] where leader; (first CALLS) 0)}; (enlist `RDB; 43i)];
.ut.match["a failing promotion call leaves the registry without a leader and logs an error"; {setup[]; .u.qs.rdbCall:{[h;m] 'closed}; close 40i; r:(exec procName from alive[] where leader; logged "Failed to promote"); .u.qs.rdbCall:{[h;msg] CALLS,:enlist (h;msg); `ok}; r}; (`symbol$(); 1b)];
.ut.true["no alive RDB to promote is an error, not a signal"; {reset[]; connect[50i;`RDB;1b]; close 50i; logged "No alive RDB to promote"}];
.ut.match["an unknown handle closing is ignored"; {reset[]; .u.failoverRDB 99i; count CALLS}; 0];

.ut.feature "rdb.q: the reload list on a follower and the loud end-of-day failure";
MAIN_FLAG:0b; TP_H:0N; CLI_ARGS:enlist[`hdbPort]!enlist enlist "5012"; .rdb.hdbHosts:enlist "localhost"; .ra.procName:"RDB_0";
.ut.loadDefs["core/src/rdb.q"; `.rdb.addHdb`.rdb.i.announceHdbs`.rdb.eodFailed`.u.end];
.rdb.hooks.eod:()!();
.ut.match["a follower accepts .rdb.addHdb (the list is used only if it is promoted)"; {.rdb.addHdb["localhost";"5041"]}; `ok];
.ut.match["... and the list widened"; {(.rdb.hdbHosts; CLI_ARGS`hdbPort)}; (("localhost";"localhost");("5012";"5041"))];
.ut.match["a known peer is reported as exists"; {.rdb.addHdb[`localhost;5041]}; `exists];
.ut.match["announcing with no TP connection is a no-op"; {TP_H::0N; .rdb.i.announceHdbs[]}; ()];
energy:([] time:2#.z.p; sym:`a`b; consumption:1 2f);
.ut.match["a successful end of day clears .rdb.eodFailed"; {.rdb.eod:{[x]}; .rdb.eodFailed::2026.01.01; .u.end 2026.01.02; .rdb.eodFailed}; 0Nd];
.ut.match["a failing end of day keeps the rows, records the date and logs an error naming the rows and the table"; {LOGS::(); .rdb.eod:{[x] '"./sym. OS reports: No such file"}; .u.end 2026.01.03; (count energy; .rdb.eodFailed; logged "END OF DAY SAVE FAILED"; logged "row(s)"; logged "energy"; logged "No such file")}; (2; 2026.01.03; 1b; 1b; 1b; 1b)];
.ut.true["... the EOD hooks still run"; {HOOKED::0b; .rdb.hooks.eod[`t]:{[d] HOOKED::1b}; .u.end 2026.01.04; HOOKED}];
