// components/query-scaling/tests/unit/failover-test.q — one leader RDB per stack, by priority,
// with a fenced end of day: the registration wrapper, the election (.u.qs.elect / .u.qs.settle),
// promotion with the union of announced HDB lists, the close-hook failover, the fenced `.u.end`
// (.u.endAs to the RDBs, .u.end to everyone else), the leader's confirmation (.u.eodAck) and its
// relay (.u.eodConfirmed), the re-issue of an unconfirmed day to the next leader, the ack
// timeout, and the orders of failure and return of the intraday-writedown + query-scaling
// composition (F2 F4 F5 F6 F7 of reports/2026-11-16-round-report.md). The role names
// `writedown and `query (a null-priority query RDB, formerly the chained RDB) in those composition sections are historical labels for "a priority-0
// saver" and "a null-priority RDB": since core 1.5 intraday-writedown brings a standalone saver
// (the WDB) instead, and the last sections cover that mode — with `.u.eodOwner` at `saver
// nothing is elected, promoted or demoted, `.u.end` delegates to the saver component in both
// load orders of the two extensions, and the leader metrics are gated.
//
// No stack: core/utils/main.q and core/src/u.q are loaded (the registry, .u.regSpec and the
// close-hook chain), the core .u.regRDB / .u.rdbReady are replaced by ones that key on CUR
// instead of .z.w so the suite can play several RDB handles, and .u.qs.rdbCall / .u.qs.subCall
// record what the TP would send instead of sending it. The RDB-side pieces (rdb.q) are in
// tests/unit/rdb-eod-test.q.
// Run through: q tests/unit/run-unit.q -suite failover -q
home:$[count h:getenv`RA_HOME; h; first system"pwd"];
system"l ",home,"/core/utils/main.q";
system"l ",home,"/core/src/u.q";
.u.t:`symbol$();                                   / tick.q sets the table list; the core close hook reads it
CUR:0i;                                            / the handle "calling" the TP
.u.regRDB:{[pn;spec] s:.u.regSpec spec; `.u.RDB_CONNECTIONS upsert (CUR; `$$[10h=abs type pn; pn; string pn]; 1b; s`leader; s`role; s`priority; 0b)};
.u.rdbReady:{[pn] if[CUR in key .u.RDB_CONNECTIONS; .u.RDB_CONNECTIONS[CUR;`ready]:1b]};
system"l ",home,"/components/query-scaling/src/tp-ext.q";
.u.qs.caller:{[] CUR};
CALLS:(); SUBS:(); LOGS:(); ERRS:();
.u.qs.rdbCall:{[h;msg] CALLS,:enlist (h;msg); `ok};
.u.qs.subCall:{[hs;msg] SUBS,:enlist (hs;msg); `ok};
// the stub logger formats like kx.printf would (%s / %d in order) so assertions can quote lines
fmt:{[m] if[10h=type m; :m]; {[s;v] i:first s ss "%"; $[null i; s; (i#s),(.ut.i.str v),(i+2)_s]}/[first m; 1_m]};
.log.warn:{[m] LOGS,:enlist fmt m};
.log.error:{[m] LOGS,:enlist fmt m; ERRS,:enlist fmt m};   / ERRS: the error-level lines only, so a suite can pin the level
.log.info:.log.warn; .log.debug:{[m]};
logged:{[s] any 0<count each LOGS ss\: s};
erred:{[s] any 0<count each ERRS ss\: s};
nlogged:{[s] `long$sum 0<count each LOGS ss\: s};
reset:{[] delete from `.u.RDB_CONNECTIONS; delete from `.u.RDB_HDBS; .u.qs.eod:`date`saver`started`expired!(0Nd; 0Ni; 0Np; 0b); .u.qs.epoch:0; .u.qs.lastLeader:`none; CALLS::(); SUBS::(); LOGS::(); ERRS::()};
// an RDB connects on handle h with registration spec s and reads back the flag the TP recorded
// (the handshake core/src/rdb.q performs); `ready` is its .u.rdbReady after the replay
connect:{[h;pn;s] CUR::h; .u.regRDB[pn;s]; .u.RDB_CONNECTIONS[h;`leader]};
ready:{[h] CUR::h; .u.rdbReady[.u.RDB_CONNECTIONS[h;`procName]]};
join:{[h;pn;s] connect[h;pn;s]; ready h; leaders[]};
leaders:{[] exec procName from .u.RDB_CONNECTIONS where alive, leader};
close:{[h] .z.pc h};                                / the TP's close chain: core marks dead, then failover
ack:{[h;d;ok] CUR::h; .u.eodAck[.u.RDB_CONNECTIONS[h;`procName]; d; ok]};
// what was sent to handle h: the MAIN_FLAG values (promote 1b / demote 0b), the .u.endAs
// (date; isLeader) pairs, the .u.eodConfirmed dates, the .rdb.addHdb peers
to:{[h] (CALLS where CALLS[;0]=h)[;1]};
flags:{[h] {x 1} each (to h) where 100h=type each first each to h};
endAs:{[h] {1_x} each (to h) where (first each to h)~\:`.u.endAs};
confirms:{[h] {x 1} each (to h) where (first each to h)~\:`.u.eodConfirmed};
peers:{[h] {1_x} each (to h) where (first each to h)~\:`.rdb.addHdb};
// registration specs: legacy booleans and the dictionaries the roles send
L:1b; F:0b;
W:`role`priority`leader!(`writedown; 0j; 1b);
C:`role`priority`leader!(`query; 0Nj; 0b);
R:{[p] `role`priority`leader!(`follower; `long$p; 0b)};

.ut.feature "the extension is installed";
.ut.true["the core registration and end of day are kept as .u.qs.regRDBCore / .u.qs.endCore"; {all `regRDBCore`endCore`rdbReadyCore in key `.u.qs}];
.ut.true["every helper lives under .u.qs, none under .u.i (tick.q reassigns .u.i as its message counter)"; {all `elect`settle`promote`demote`leader`allHdbPeers`rdbCall`subCall`caller`reissueEod`relayConfirm`ackOverdue in key `.u.qs}];
.ut.true["the failover hook is on the close chain"; {`rdbFailover in key .hooks.pc}];
.ut.true["the ack timeout check is on the timer and the leader metrics are registered"; {(`qsEodAck in key .timer.funcs) and `tpLeader in key .metrics.collectors}];
.ut.match["the HDB-list registry starts empty, the epoch at 0, no end of day pending"; {(count .u.RDB_HDBS; .u.qs.epoch; .u.qs.eod`date)}; (0; 0; 0Nd)];
.ut.match["RDB_EOD_ACK_TIMEOUT_MS unset -> 300000 ms"; {.u.qs.ackTimeoutMs}; 300000];

.ut.feature "the registration spec (.u.regSpec, core)";
.ut.match["1b is the legacy leader: role leader, priority 0"; {.u.regSpec 1b}; `leader`role`priority!(1b; `leader; 0j)];
.ut.match["0b is the legacy follower: priority 100"; {.u.regSpec 0b}; `leader`role`priority!(0b; `follower; 100j)];
.ut.match["a dictionary carries role and priority; the flag asked for defaults to role=leader"; {.u.regSpec `role`priority!(`leader; 3)}; `leader`role`priority!(1b; `leader; 3j)];
.ut.match["a null priority stays null (ineligible); a string role is accepted"; {.u.regSpec `role`priority`leader!("query"; 0Nj; 0b)}; `leader`role`priority!(0b; `query; 0Nj)];
.ut.err["anything else is rejected"; {.u.regSpec 7}; "*boolean or a*"];

.ut.feature "the election order (.u.qs.elect): alive, ready, non-null priority; priority, shortlex name, handle";
setupOrder:{[] reset[];
    connect[1i;`RDB_10;R 100]; connect[2i;`RDB_9;R 100]; connect[3i;`RDB_1;R 100]; connect[4i;`RDB_0;R 100];
    connect[5i;`RDB;L]; connect[6i;`QUERY_RDB;C]; connect[7i;`RDB_2;R 100]; connect[8i;`RDB_3;R 5];
    ready each 1 2 3 4 5 6 8i; CALLS::(); LOGS::()};
.ut.match["priority first, then length-then-name, so RDB < RDB_0 < RDB_1 < RDB_9 < RDB_10"; {setupOrder[]; exec procName from .u.RDB_CONNECTIONS where handle in .u.qs.elect[]}; `RDB_10`RDB_9`RDB_1`RDB_0`RDB`RDB_3];
.ut.match["... in that order"; {{.u.RDB_CONNECTIONS[x;`procName]} each .u.qs.elect[]}; `RDB`RDB_3`RDB_0`RDB_1`RDB_9`RDB_10];
.ut.true["the query RDB (null priority) and the unready RDB_2 are not candidates"; {not any 6 7i in .u.qs.elect[]}];
.ut.match["a dead RDB is not a candidate"; {update alive:0b from `.u.RDB_CONNECTIONS where handle=5i; {.u.RDB_CONNECTIONS[x;`procName]} each .u.qs.elect[]}; `RDB_3`RDB_0`RDB_1`RDB_9`RDB_10];
.ut.match["elect is pure: nothing is sent, nothing changes"; {.u.qs.elect[]; .u.qs.elect[]; (count CALLS; count LOGS)}; (0; 0)];
.ut.match["nobody eligible -> empty"; {reset[]; connect[1i;`RDB;L]; connect[2i;`QUERY_RDB;C]; ready 2i; .u.qs.elect[]}; `int$()];

.ut.feature "leadership follows readiness, not registration";
.ut.false["a -role leader is NOT leader at registration (the handshake reads back 0b)"; {reset[]; connect[10i;`RDB;L]}];
.ut.match["... nothing was sent to it and the registry says so"; {(count CALLS; leaders[])}; (0; `symbol$())];
.ut.true["... and 'No eligible RDB' at registration is a WARN (expected on every scaled start), not an ERROR"; {logged["No eligible RDB to lead end of day yet (reason: register)"] and not erred "No eligible RDB"}];
.ut.true["a query RDB becoming ready with nobody eligible is a WARN too (reason ready)"; {LOGS::(); ERRS::(); connect[9i;`QUERY_RDB;C]; ready 9i; logged["No eligible RDB to lead end of day yet (reason: ready)"] and not erred "No eligible RDB"}];
.ut.match["once it announces readiness it is elected: MAIN_FLAG 1b sent, epoch 1"; {ready 10i; (leaders[]; flags 10i; .u.qs.epoch)}; (enlist `RDB; enlist 1b; 1)];
.ut.true["... with one log line naming old, new, priority, epoch and reason"; {logged "Leader RDB: none -> RDB (priority 0) epoch 1 reason ready"}];
.ut.match["a follower that registers and becomes ready does not displace it (priority 100 > 0)"; {join[11i;`RDB_0;F]; (leaders[]; flags 11i; .u.qs.epoch)}; (enlist `RDB; (); 1)];
.ut.match["a second -role leader (equal priority 0) does not displace it either: equal priority never preempts"; {join[12i;`RDB_1;L]; (leaders[]; flags 12i; .u.qs.epoch)}; (enlist `RDB; (); 1)];
.ut.true["... and its request was logged at registration"; {logged["RDB_1"] and logged["asked to be leader"]}];
.ut.match["exactly one alive leader"; {count leaders[]}; 1];

.ut.feature "F5: an RDB that has not finished its replay is never promoted";
.ut.match["leader dies with the only follower still replaying: no leader, an error, nothing sent"; {reset[]; join[1i;`RDB;L]; connect[2i;`RDB_0;F]; CALLS::(); LOGS::(); ERRS::(); close 1i; (leaders[]; count CALLS; logged "No eligible RDB")}; (`symbol$(); 0; 1b)];
.ut.true["... at ERROR level: a sitting leader was lost (reason close)"; {erred "No eligible RDB to lead end of day (reason: close)"}];
.ut.match["... when the follower announces readiness it is elected (reason ready)"; {ready 2i; (leaders[]; flags 2i; logged "reason ready")}; (enlist `RDB_0; enlist 1b; 1b)];
.ut.match["a leader that is ready stays leader when an unready higher-priority RDB registers"; {reset[]; join[1i;`RDB_0;F]; connect[2i;`RDB;L]; (leaders[]; flags 2i)}; (enlist `RDB_0; ())];
.ut.match["... and is displaced only when that RDB is ready: demoted (0b) BEFORE the new one is promoted (1b)"; {CALLS::(); ready 2i; (leaders[]; (first CALLS) 0; (first CALLS)[1] 1; (last CALLS) 0; flags 2i; .u.qs.epoch)}; (enlist `RDB; 1i; 0b; 2i; enlist 1b; 2)];

.ut.feature "F4: a TP restart re-derives a leader from whoever is ready — nobody has to ask";
.ut.match["fresh registry, the core RDB gone, replicas re-register: the first ready replica leads"; {reset[]; connect[3i;`RDB_1;F]; connect[4i;`RDB_0;F]; ready 3i; leaders[]}; enlist `RDB_1];
.ut.match["... the second (equal priority) does not flap it, though it sorts first"; {ready 4i; (leaders[]; .u.qs.epoch)}; (enlist `RDB_1; 1)];
.ut.match["when both are ready before the election, the shortlex order decides: RDB_0"; {reset[]; connect[3i;`RDB_1;F]; connect[4i;`RDB_0;F]; ready 4i; ready 3i; leaders[]}; enlist `RDB_0];
.ut.match["... and the returning core RDB (priority 0) reclaims the role from either"; {join[5i;`RDB;L]; (leaders[]; flags 4i; flags 5i; .u.qs.epoch)}; (enlist `RDB; 10b; enlist 1b; 2)];
.ut.match["a TP restart after that failover: whatever the reconnect order, the core RDB leads once it is ready"; {reset[]; connect .' ((6i;`RDB_0;F);(7i;`RDB;L);(8i;`RDB_1;F)); ready each 8 6 7i; (leaders[]; .u.qs.epoch)}; (enlist `RDB; 2)];

.ut.feature "the preemption rule: strictly lower priority only, pins through RDB_EOD_PRIORITY";
.ut.match["a replica pinned to 5 displaces a priority-100 leader"; {reset[]; join[1i;`RDB_0;F]; join[2i;`RDB_1;R 5]; (leaders[]; flags 1i; flags 2i)}; (enlist `RDB_1; 10b; enlist 1b)];
.ut.match["... but not the core RDB at 0"; {join[3i;`RDB;L]; join[4i;`RDB_2;R 5]; leaders[]}; enlist `RDB];
.ut.match["a leader pinned ineligible (null) is never a candidate; a priority-0 replica ties with the core RDB and whoever is ready first keeps it"; {reset[]; join[1i;`RDB_0;R 0]; join[2i;`RDB;`role`priority`leader!(`leader;0Nj;1b)]; join[3i;`RDB_1;R 0]; leaders[]}; enlist `RDB_0];

.ut.feature "re-registration under the same procName supersedes the stale alive row";
.ut.match["the stale row is dead, not ready, not leader; the new row is not leader until ready"; {reset[]; join[30i;`RDB;L]; connect[31i;`RDB;L]; (exec handle from .u.RDB_CONNECTIONS where alive; .u.RDB_CONNECTIONS[30i;`leader`ready]; .u.RDB_CONNECTIONS[31i;`leader])}; (enlist 31i; 00b; 0b)];
.ut.true["... with a warning naming the handles"; {logged "superseding"}];
.ut.match["... once ready it leads again (epoch bumped, reason ready)"; {ready 31i; (leaders[]; .u.qs.epoch)}; (enlist `RDB; 2)];
.ut.match["closing the superseded handle triggers nothing (no flag on it)"; {CALLS::(); close 30i; (count CALLS; leaders[])}; (0; enlist `RDB)];
.ut.match["a restart of the leader while a replica is ready: the replica leads meanwhile, the leader reclaims when ready"; {reset[]; join[40i;`RDB;L]; join[41i;`RDB_0;F]; connect[42i;`RDB;L]; a:leaders[]; ready 42i; (a; leaders[]; .u.qs.epoch)}; (enlist `RDB_0; enlist `RDB; 3)];

.ut.feature "HDB reload lists announced by the RDBs";
.ut.match["an announcement is stored by procName"; {reset[]; .u.rdbHdbs["RDB"; ("localhost";"localhost";"localhost"); ("5012";"5041";"5044")]; .u.RDB_HDBS[`RDB]}; `hosts`ports!(("localhost";"localhost";"localhost");("5012";"5041";"5044"))];
.ut.match["a re-announcement replaces it"; {.u.rdbHdbs[`RDB; enlist "localhost"; enlist "5012"]; count .u.RDB_HDBS[`RDB;`ports]}; 1];
.ut.match["the union over every RDB is distinct, first seen first"; {.u.rdbHdbs[`RDB; ("localhost";"localhost"); ("5012";"5041")]; .u.rdbHdbs[`RDB_0; enlist "localhost"; enlist "5041"]; .u.rdbHdbs[`RDB_1; enlist "localhost"; enlist "5044"]; .u.qs.allHdbPeers[]}; (("localhost";"5012");("localhost";"5041");("localhost";"5044"))];

.ut.feature "failover: the leader's close promotes the next in order with every HDB peer";
setup:{[] reset[]; join[40i;`RDB;L]; join[41i;`RDB_0;F]; join[42i;`RDB_1;F];
    .u.rdbHdbs[`RDB; ("localhost";"localhost";"localhost"); ("5012";"5041";"5044")];
    .u.rdbHdbs[`RDB_0; enlist "localhost"; enlist "5041"]; .u.rdbHdbs[`RDB_1; enlist "localhost"; enlist "5044"]; CALLS::(); LOGS::()};
.ut.match["closing a follower changes nothing"; {setup[]; close 42i; (count CALLS; leaders[])}; (0; enlist `RDB)];
.ut.match["closing the leader promotes RDB_0 — exactly RDB_0, by order, not by connection time"; {setup[]; close 40i; leaders[]}; enlist `RDB_0];
.ut.match["... the dead leader's row is no longer a leader"; {.u.RDB_CONNECTIONS[40i;`alive`leader]}; 00b];
.ut.match["... the follower was told to set MAIN_FLAG first"; {(first CALLS)[0], (first CALLS)[1] 1}; (41i; 1b)];
.ut.true["... the change line names the dead leader as the old one"; {logged "Leader RDB: RDB -> RDB_0 (priority 100) epoch 2 reason close"}];
.ut.match["... then handed every announced HDB peer, including the dead leader's"; {peers 41i}; (("localhost";"5012");("localhost";"5041");("localhost";"5044"))];
.ut.true["... and logged the peer list and the change"; {logged["HDB peer(s)"] and logged["localhost:5044"] and logged["Leader RDB: RDB -> RDB_0"]}];
.ut.match["a returning -role leader reclaims the role once ready: RDB_0 demoted first"; {CALLS::(); join[43i;`RDB;L]; (leaders[]; (first CALLS) 0; (first CALLS)[1] 1; flags 43i)}; (enlist `RDB; 41i; 0b; enlist 1b)];
.ut.match["closing it again promotes RDB_0 again (RDB_1 is behind it in order)"; {CALLS::(); close 43i; leaders[]}; enlist `RDB_0];
.ut.match["closing RDB_0 promotes RDB_1 — the registry has one leader row and no new keys"; {CALLS::(); close 41i; (leaders[]; exec handle from .u.RDB_CONNECTIONS where leader; count .u.RDB_CONNECTIONS)}; (enlist `RDB_1; enlist 42i; 4)];
.ut.match["a failing promotion send leaves the registry without a leader and logs an error"; {setup[]; .u.qs.rdbCall:{[h;m] 'closed}; close 40i; r:(leaders[]; logged "Failed to promote"); .u.qs.rdbCall:{[h;msg] CALLS,:enlist (h;msg); `ok}; r}; (`symbol$(); 1b)];
.ut.true["no eligible RDB to promote is an error, not a signal"; {reset[]; join[50i;`RDB;L]; close 50i; erred "No eligible RDB"}];
.ut.match["an unknown handle closing is ignored"; {reset[]; .u.failoverRDB 99i; count CALLS}; 0];

.ut.feature "F6: the query RDB is never the saver; the writedown RDB reclaims the role when it returns";
comp:{[] reset[]; join[60i;`RDB;W]; join[61i;`QUERY_RDB;C]; join[62i;`RDB_0;F]; CALLS::(); LOGS::()};
.ut.match["the writedown RDB (priority 0) leads the composition"; {comp[]; leaders[]}; enlist `RDB];
.ut.match["kill the writedown RDB: the replica is promoted, never the query RDB"; {close 60i; (leaders[]; flags 61i; flags 62i)}; (enlist `RDB_0; (); enlist 1b)];
.ut.match["kill the replica too: nobody leads, the query RDB still is not promoted, an error"; {CALLS::(); close 62i; (leaders[]; count CALLS; logged "No eligible RDB")}; (`symbol$(); 0; 1b)];
.ut.match["the writedown RDB returns and is ready: it leads again"; {join[63i;`RDB;W]; (leaders[]; flags 63i)}; (enlist `RDB; enlist 1b)];
.ut.match["the writedown RDB returns while the replica leads: the replica is demoted first, then the writedown promoted"; {comp[]; close 60i; CALLS::(); join[64i;`RDB;W]; (leaders[]; (first CALLS) 0; (first CALLS)[1] 1; flags 64i)}; (enlist `RDB; 62i; 0b; enlist 1b)];

.ut.feature "the fenced end of day: .u.endAs to the RDBs, .u.end to everyone else";
// the subscription map: the three RDBs and a non-RDB subscriber (the RTE) on handle 99
fence:{[] setup[]; .u.t:enlist `trade; .u.w:(enlist `trade)!enlist ((40i;`);(41i;`);(42i;`);(99i;`)); CALLS::(); SUBS::(); LOGS::()};
.ut.match["every alive RDB gets (.u.endAs; date; isLeader): 1b for the leader only"; {fence[]; .u.end 2026.01.05; (endAs 40i; endAs 41i; endAs 42i)}; (enlist (2026.01.05;1b); enlist (2026.01.05;0b); enlist (2026.01.05;0b))];
.ut.match["the non-RDB subscriber keeps the plain .u.end"; {SUBS}; enlist (enlist 99i; (`.u.end;2026.01.05))];
.ut.match["a send that fails (a handle dying this instant) is logged and the other RDBs and subscribers still get theirs"; {fence[]; .u.qs.rdbCall:{[h;msg] if[h=41i; 'closed]; CALLS,:enlist (h;msg); `ok}; .u.end 2026.01.05; .u.qs.rdbCall:{[h;msg] CALLS,:enlist (h;msg); `ok}; (count endAs 40i; count endAs 41i; count endAs 42i; count SUBS; logged "could not send .u.endAs to RDB handle 41")}; (1; 0; 1; 1; 1b)];
.ut.match["the day is recorded as awaiting the leader's confirmation"; {(.u.qs.eod`date; .u.qs.eod`saver; .u.qs.eod`expired)}; (2026.01.05; 40i; 0b)];
.ut.true["... and logged with the saver and the count of holders"; {logged "End of day 2026.01.05 fenced: ?RDB? saves, 2 other RDB(s) hold"}];
.ut.match["the leader's ack (ok) relays .u.eodConfirmed to the other alive RDBs only and closes the wait"; {CALLS::(); ack[40i;2026.01.05;1b]; (confirms 40i; confirms 41i; confirms 42i; .u.qs.eod`date; count SUBS)}; ((); enlist 2026.01.05; enlist 2026.01.05; 0Nd; 1)];
.ut.match["a dead RDB gets no confirmation"; {fence[]; close 42i; .u.end 2026.01.06; CALLS::(); ack[40i;2026.01.06;1b]; (confirms 41i; confirms 42i)}; (enlist 2026.01.06; ())];
.ut.match["a confirmation for a day nobody waits for is still relayed (a TP restarted mid-save learns the day was saved)"; {fence[]; ack[40i;2025.12.31;1b]; (confirms 41i; .u.qs.eod`date)}; (enlist 2025.12.31; 0Nd)];

.ut.feature "F2: the leader fails or dies before confirming — the next leader saves the held day";
.ut.match["a FAILED ack demotes the saver, marks it not ready, promotes RDB_0 and tells it (.u.endAs; date; 1b)"; {fence[]; .u.end 2026.01.05; CALLS::(); ack[40i;2026.01.05;0b]; (leaders[]; .u.RDB_CONNECTIONS[40i;`ready`leader]; flags 40i; flags 41i; endAs 41i; .u.qs.eod`saver)}; (enlist `RDB_0; 00b; enlist 0b; enlist 1b; enlist (2026.01.05;1b); 41i)];
.ut.true["... loudly"; {logged["FAILED save"] and logged["save it from its held rows"]}];
.ut.match["... the new saver's ack confirms the day to the failed leader and the other follower"; {CALLS::(); ack[41i;2026.01.05;1b]; (confirms 40i; confirms 42i; .u.qs.eod`date)}; (enlist 2026.01.05; enlist 2026.01.05; 0Nd)];
.ut.match["... the failed leader stays out until it reconnects: a new ready RDB_1-class candidate does not hand it back"; {leaders[]}; enlist `RDB_0];
.ut.match["... but once it reconnects and replays it reclaims the role"; {join[44i;`RDB;L]; leaders[]}; enlist `RDB];
.ut.match["the leader DIES before confirming: the close promotes RDB_0 and re-issues the day to it"; {fence[]; .u.end 2026.01.05; CALLS::(); close 40i; (leaders[]; endAs 41i; .u.qs.eod`saver; .u.qs.eod`date)}; (enlist `RDB_0; enlist (2026.01.05;1b); 41i; 2026.01.05)];
.ut.match["... whose ack then confirms the remaining follower"; {CALLS::(); ack[41i;2026.01.05;1b]; (confirms 42i; .u.qs.eod`date)}; (enlist 2026.01.05; 0Nd)];
.ut.match["the saver dies and nobody is eligible: the day stays pending, an error, nothing sent"; {fence[]; update ready:0b from `.u.RDB_CONNECTIONS where handle in 41 42i; .u.end 2026.01.05; CALLS::(); ERRS::(); close 40i; (leaders[]; count CALLS; .u.qs.eod`date; erred "No eligible RDB")}; (`symbol$(); 0; 2026.01.05; 1b)];
.ut.true["a FAILED save with nobody else eligible is an ERROR too (reason saveFailed)"; {fence[]; update ready:0b from `.u.RDB_CONNECTIONS where handle in 41 42i; .u.end 2026.01.05; ERRS::(); ack[40i;2026.01.05;0b]; erred "No eligible RDB to lead end of day (reason: saveFailed)"}];
.ut.match["... the first RDB to become ready is promoted and told to save that day"; {CALLS::(); ready 42i; (leaders[]; endAs 42i; .u.qs.eod`saver)}; (enlist `RDB_1; enlist (2026.01.05;1b); 42i)];
.ut.match["end of day with NO leader at all: every RDB holds (all 0b), an error, saver null"; {fence[]; update ready:0b, leader:0b from `.u.RDB_CONNECTIONS; CALLS::(); LOGS::(); .u.end 2026.01.07; (endAs 40i; endAs 41i; .u.qs.eod`saver; logged "has no leader")}; (enlist (2026.01.07;0b); enlist (2026.01.07;0b); 0Ni; 1b)];
.ut.match["... the next ready RDB saves it"; {CALLS::(); ready 40i; (leaders[]; endAs 40i)}; (enlist `RDB; enlist (2026.01.07;1b))];
.ut.match["a SLOW save is never re-issued: a higher-priority RDB becoming ready takes the role for the future, the pending day keeps its saver"; {fence[]; close 40i; CALLS::(); .u.end 2026.01.05; join[45i;`RDB;L]; (leaders[]; .u.qs.eod`saver; endAs 45i)}; (enlist `RDB; 41i; ())];
.ut.match["... and the old saver's ack still confirms it (relayed to the new leader too)"; {CALLS::(); ack[41i;2026.01.05;1b]; (confirms 45i; confirms 42i; .u.qs.eod`date)}; (enlist 2026.01.05; enlist 2026.01.05; 0Nd)];
.ut.true["a second end of day while the first is unconfirmed is an error (both days held on the followers)"; {fence[]; .u.end 2026.01.05; LOGS::(); .u.end 2026.01.06; logged["2026.01.05 is still unconfirmed when end of day 2026.01.06 starts"] and 2026.01.06=.u.qs.eod`date}];

.ut.feature "the ack timeout: reported once, nothing re-issued, nothing dropped";
.ut.match["before the timeout: pending, not overdue, timer entry silent"; {fence[]; .u.end 2026.01.05; LOGS::(); .timer.funcs[`qsEodAck][]; (.u.qs.ackOverdue[]; count LOGS; (.metrics.collectors[`tpLeader][])[`mval])}; (0b; 0; (1;1b;1b;0b))];
.ut.match["after the timeout: an error once, expired set, the saver unchanged, nothing sent"; {.u.qs.eod[`started]:.z.p-1000000j*1+.u.qs.ackTimeoutMs; CALLS::(); .timer.funcs[`qsEodAck][]; .timer.funcs[`qsEodAck][]; (nlogged "unconfirmed after"; .u.qs.eod`expired; .u.qs.eod`saver; count CALLS; (.metrics.collectors[`tpLeader][])[`mval] 3)}; (1; 1b; 40i; 0; 1b)];
.ut.match["the late ack still confirms"; {ack[40i;2026.01.05;1b]; (.u.qs.eod`date; confirms 41i; .u.qs.ackOverdue[])}; (0Nd; enlist 2026.01.05; 0b)];
.ut.match["the operator's .u.qs.resolveEod releases every alive RDB and stops the wait"; {fence[]; .u.end 2026.01.05; CALLS::(); .u.qs.resolveEod 2026.01.05; (confirms 40i; confirms 41i; confirms 42i; .u.qs.eod`date; logged "resolved by the operator")}; (enlist 2026.01.05; enlist 2026.01.05; enlist 2026.01.05; 0Nd; 1b)];
.ut.match["RDB_EOD_ACK_TIMEOUT_MS is read at load (floor 0)"; {setenv[`RDB_EOD_ACK_TIMEOUT_MS; "-5"]; v:{v:"J"$getenv`RDB_EOD_ACK_TIMEOUT_MS; $[null v; 300000; 0|v]}[]; setenv[`RDB_EOD_ACK_TIMEOUT_MS; "1234"]; w:{v:"J"$getenv`RDB_EOD_ACK_TIMEOUT_MS; $[null v; 300000; 0|v]}[]; setenv[`RDB_EOD_ACK_TIMEOUT_MS; ""]; (v;w)}; (0; 1234)];

.ut.feature "F7 and the composition orders: exactly one saver per date, the writedown RDB whenever it is up";
compw:{[] reset[]; join[60i;`RDB;W]; join[61i;`QUERY_RDB;C]; join[62i;`RDB_0;F]; .u.t:enlist `trade; .u.w:(enlist `trade)!enlist ((60i;`);(61i;`);(62i;`)); CALLS::(); LOGS::()};
.ut.match["writedown up: it is the only RDB told to save; the query RDB and the replica hold"; {compw[]; .u.end 2026.01.05; (endAs 60i; endAs 61i; endAs 62i)}; (enlist (2026.01.05;1b); enlist (2026.01.05;0b); enlist (2026.01.05;0b))];
.ut.match["kill the writedown RDB, return it, end of day: the returned writedown saves, the replica (registered follower again) does not"; {compw[]; close 60i; join[63i;`RDB;W]; .u.w[`trade]:((63i;`);(61i;`);(62i;`)); CALLS::(); .u.end 2026.01.05; (leaders[]; endAs 63i; endAs 62i; endAs 61i)}; (enlist `RDB; enlist (2026.01.05;1b); enlist (2026.01.05;0b); enlist (2026.01.05;0b))];
.ut.match["kill the writedown RDB and let the replica save: it is the one told 1b, the query RDB holds"; {compw[]; close 60i; .u.w[`trade]:((61i;`);(62i;`)); CALLS::(); .u.end 2026.01.05; (leaders[]; endAs 62i; endAs 61i)}; (enlist `RDB_0; enlist (2026.01.05;1b); enlist (2026.01.05;0b))];
.ut.match["... the writedown RDB returning during that save does not get the day re-issued (one saver per date), only the role"; {CALLS::(); join[64i;`RDB;W]; (leaders[]; endAs 64i; .u.qs.eod`saver)}; (enlist `RDB; (); 62i)];
.ut.match["... and the replica's ack confirms the returned writedown and the query RDB"; {CALLS::(); ack[62i;2026.01.05;1b]; (confirms 64i; confirms 61i; .u.qs.eod`date)}; (enlist 2026.01.05; enlist 2026.01.05; 0Nd)];
.ut.match["query RDB alone: never promoted, the day is held, the first eligible RDB to return saves it"; {compw[]; close 60i; close 62i; .u.w[`trade]:enlist (61i;`); CALLS::(); .u.end 2026.01.05; a:(leaders[]; endAs 61i); join[65i;`RDB_0;F]; (a; leaders[]; endAs 65i)}; ((`symbol$(); enlist (2026.01.05;0b)); enlist `RDB_0; enlist (2026.01.05;1b))];
.ut.match["two kills during one day: writedown dies (replica leads), replica dies before end of day (nobody), writedown returns and saves"; {compw[]; close 60i; a:leaders[]; close 62i; b:leaders[]; .u.w[`trade]:enlist (61i;`); CALLS::(); .u.end 2026.01.05; join[66i;`RDB;W]; (a; b; leaders[]; endAs 66i)}; (enlist `RDB_0; `symbol$(); enlist `RDB; enlist (2026.01.05;1b))];
.ut.match["TP restart in the middle (registry lost): the RDBs reconnect in any order, the writedown leads, the query RDB never does"; {reset[]; connect .' ((70i;`QUERY_RDB;C);(71i;`RDB_0;F);(72i;`RDB;W)); ready each 70 71 72i; a:leaders[]; reset[]; connect .' ((73i;`RDB;W);(74i;`QUERY_RDB;C);(75i;`RDB_0;F)); ready each 75 74 73i; (a; leaders[])}; (enlist `RDB; enlist `RDB)];

.ut.feature "the composition as deployed: the replica runs rdb-query.q (sheds, registers ineligible) — only the writedown RDB ever saves; a day it misses waits for it";
S:`role`priority`leader!(`follower; 0Nj; 0b);     / what a replica announces with intraday-writedown attached
comps:{[] reset[]; join[80i;`RDB;W]; join[81i;`QUERY_RDB;C]; join[82i;`RDB_0;S]; .u.t:enlist `trade; .u.w:(enlist `trade)!enlist ((80i;`);(81i;`);(82i;`)); CALLS::(); LOGS::()};
.ut.match["the writedown RDB leads; neither the query RDB nor the shedding replica is a candidate"; {comps[]; (leaders[]; .u.qs.elect[])}; (enlist `RDB; enlist 80i)];
.ut.match["kill the writedown RDB: nobody is promoted (not the replica), the TP says so"; {close 80i; (leaders[]; flags 82i; flags 81i; logged "No eligible RDB")}; (`symbol$(); (); (); 1b)];
.ut.match["end of day while it is down: the query RDB and the replica hold their tails (told 0b), the day is pending with no saver"; {.u.w[`trade]:((81i;`);(82i;`)); CALLS::(); LOGS::(); .u.end 2026.01.09; (endAs 81i; endAs 82i; .u.qs.eod`date; .u.qs.eod`saver; logged "has no leader")}; (enlist (2026.01.09;0b); enlist (2026.01.09;0b); 2026.01.09; 0Ni; 1b)];
.ut.match["the writedown RDB returns and is ready: promoted and told to save the pending day (its .rdb.eodPast merges the staging and recovers the tail from the TP log)"; {CALLS::(); join[83i;`RDB;W]; (leaders[]; flags 83i; endAs 83i; .u.qs.eod`saver)}; (enlist `RDB; enlist 1b; enlist (2026.01.09;1b); 83i)];
.ut.match["its confirmation releases the query RDB and the replica"; {CALLS::(); ack[83i;2026.01.09;1b]; (confirms 81i; confirms 82i; .u.qs.eod`date)}; (enlist 2026.01.09; enlist 2026.01.09; 0Nd)];
.ut.match["a replica restart re-registers ineligible: the writedown RDB is still the only candidate"; {close 82i; join[84i;`RDB_0;S]; (leaders[]; .u.qs.elect[])}; (enlist `RDB; enlist 83i)];

// ── saver mode (core 1.5): a standalone saver process owns end of day ─────────────────────
// Everything above ran with .u.eodOwner at its core default (`rdb). intraday-writedown's
// tp-ext.q sets it to `saver (its WDB is the only saver): this extension then elects, promotes
// and demotes nobody and hands end of day to that component, in either load order of the two
// extensions. The real writedown extension is loaded here (its sends recorded in WSENT), first
// AFTER this one (the process so far), then BEFORE it (both reloaded on a fresh u.q).
.ut.feature "without the flag, or on a core that has none, the election is in force";
.ut.match["the core default is `rdb: not saver mode"; {(.u.eodOwner; .u.qs.saver[])}; (`rdb; 0b)];
.ut.match["a core without .u.eodOwner reads as `rdb"; {o:.u.eodOwner; .u.eodOwner:`saver; a:.u.qs.saver[]; .u:`eodOwner _ .u; r:(a; `eodOwner in key `.u; .u.qs.saver[]); .u.eodOwner:o; r}; 100b];

NO_PERSIST:0b; .u.d:2026.01.05; .u.i:10; .u.l:7i; .u.L:`:tplog; .u.t:enlist `trade; .u.w:(enlist `trade)!enlist ();
system"l ",home,"/components/intraday-writedown/src/tp-ext.q";      / load order: query-scaling, then intraday-writedown
WSENT:(); .u.wdb.send:{[h;msg] WSENT,:enlist (h;msg);}; .u.wdb.caller:{[] CUR};
wto:{[h] (WSENT where WSENT[;0]=h)[;1]};
sreset:{[] reset[]; WSENT::(); .u.wdb.h:0Ni; .u.wdb.readers:`int$(); .u.wdb.unacked:(`date$())!`timestamp$(); .u.wdb.pending:`long$()};
sfence:{[] sreset[]; join[40i;`RDB;L]; join[41i;`RDB_0;F]; join[42i;`RDB_1;R 5]; .u.w:(enlist `trade)!enlist ((40i;`);(41i;`);(42i;`);(99i;`)); CALLS::(); SUBS::(); LOGS::(); ERRS::(); WSENT::()};

.ut.feature "saver mode, the saver's extension loaded AFTER this one: nobody is elected, promoted or demoted";
.ut.match["the flag is `saver and this extension reads it"; {(.u.eodOwner; .u.qs.saver[])}; (`saver; 1b)];
.ut.match["RDBs register and announce readiness: nobody leads, nothing is sent to any RDB (MAIN_FLAG is never set remotely), the epoch does not move"; {sreset[]; join[1i;`RDB;L]; join[2i;`RDB_0;F]; join[3i;`RDB_1;R 0]; (leaders[]; count CALLS; .u.qs.epoch; exec leader from .u.RDB_CONNECTIONS)}; (`symbol$(); 0; 0; 000b)];
.ut.true["... and there is no 'No eligible RDB' line, nor 'asked to be leader'"; {not logged["No eligible RDB"] or logged "asked to be leader"}];
.ut.match["the election itself is untouched (pure): it would still order them, but settle does not act on it"; {(count .u.qs.elect[]; .u.qs.settle[`ready]; leaders[])}; (3; (); `symbol$())];
.ut.match["a re-registration under the same procName still supersedes the stale alive row"; {connect[4i;`RDB;L]; (exec handle from .u.RDB_CONNECTIONS where alive, procName=`RDB; .u.RDB_CONNECTIONS[1i;`alive`ready]; logged "superseding")}; (enlist 4i; 00b; 1b)];
.ut.match["an RDB closing triggers nothing: no promotion, no demotion, no error"; {CALLS::(); ERRS::(); close 2i; close 4i; (count CALLS; leaders[]; count ERRS)}; (0; `symbol$(); 0)];
.ut.match["a row that somehow carries the leader flag is not acted on either (no demotion is sent)"; {sreset[]; join[1i;`RDB;L]; .u.RDB_CONNECTIONS[1i;`leader]:1b; join[2i;`RDB_0;R 0]; CALLS::(); .u.qs.settle[`ready]; count CALLS}; 0];

.ut.feature "saver mode, loaded AFTER: end of day is the saver component's";
.ut.match["every alive RDB is told (.u.endAs; d; 0b) by the saver's .u.end (the hold), the other subscriber the plain .u.end; this extension sends nothing and records no pending day"; {sfence[]; .u.end 2026.01.05; (wto 40i; wto 41i; wto 42i; wto 99i; count CALLS; count SUBS; .u.qs.eod`date)}; (enlist (`.u.endAs; 2026.01.05; 0b); enlist (`.u.endAs; 2026.01.05; 0b); enlist (`.u.endAs; 2026.01.05; 0b); enlist (`.u.end; 2026.01.05); 0; 0; 0Nd)];
.ut.true["the ack-timeout entry stays silent (nothing is pending here)"; {LOGS::(); .timer.funcs[`qsEodAck][]; 0=count LOGS}];
SAFTER:WSENT;

.ut.feature "saver mode: the leader metrics report the saver, and zero for the fenced wait";
lm:{[] m:.metrics.collectors[`tpLeader][]; (m`mname)!m`mval};
.ut.match["tp_leader_present is 'a saver is registered': 0 without one, whatever the registry says"; {sfence[]; .u.RDB_CONNECTIONS[40i;`leader]:1b; (lm[])`tp_leader_present}; 0b];
.ut.match["... 1 with one"; {.u.wdb.h:77i; r:(lm[])`tp_leader_present; .u.wdb.h:0Ni; r}; 1b];
.ut.match["tp_eod_pending and tp_eod_unconfirmed are 0 even with a stale pending record (the tp_wdb_* metrics carry them)"; {.u.qs.eod:`date`saver`started`expired!(2026.01.01; 0Ni; .z.p-0D01; 0b); m:lm[]; .u.qs.eod:`date`saver`started`expired!(0Nd; 0Ni; 0Np; 0b); (m`tp_eod_pending; m`tp_eod_unconfirmed)}; 00b];
.ut.match["with the flag back at `rdb the same registry elects again and the metrics are the leader's"; {sreset[]; .u.eodOwner:`rdb; join[1i;`RDB;L]; r:(leaders[]; flags 1i; (lm[])`tp_leader_present); .u.eodOwner:`saver; r}; (enlist `RDB; enlist 1b; 1b)];

// load order: intraday-writedown, then query-scaling — on a fresh u.q, with the suite's stubs put back
system"l ",home,"/core/src/u.q";
.u.t:enlist `trade; .u.w:(enlist `trade)!enlist ();
.u.regRDB:{[pn;spec] s:.u.regSpec spec; `.u.RDB_CONNECTIONS upsert (CUR; `$$[10h=abs type pn; pn; string pn]; 1b; s`leader; s`role; s`priority; 0b)};
.u.rdbReady:{[pn] if[CUR in key .u.RDB_CONNECTIONS; .u.RDB_CONNECTIONS[CUR;`ready]:1b]};
CORE_END:.u.end;
system"l ",home,"/components/intraday-writedown/src/tp-ext.q";
SAVER_END:.u.end;
system"l ",home,"/components/query-scaling/src/tp-ext.q";
.u.qs.caller:{[] CUR};
.u.qs.rdbCall:{[h;msg] CALLS,:enlist (h;msg); `ok};
.u.qs.subCall:{[hs;msg] SUBS,:enlist (hs;msg); `ok};
.u.wdb.send:{[h;msg] WSENT,:enlist (h;msg);}; .u.wdb.caller:{[] CUR};

.ut.feature "saver mode, the saver's extension loaded BEFORE this one: the same result";
.ut.true["this extension kept the saver's end of day as .u.qs.endCore (not the core's) and its own .u.end is in force"; {(.u.qs.endCore~SAVER_END) and (not .u.qs.endCore~CORE_END) and not .u.end~SAVER_END}];
.ut.match["registration and readiness: nobody leads, nothing sent"; {sreset[]; join[1i;`RDB;L]; join[2i;`RDB_0;F]; (leaders[]; count CALLS; .u.qs.epoch)}; (`symbol$(); 0; 0)];
.ut.match["its .u.end delegates at once: exactly the messages of the other load order, none of its own"; {sfence[]; .u.end 2026.01.05; (WSENT~SAFTER; count CALLS; count SUBS; .u.qs.eod`date)}; (1b; 0; 0; 0Nd)];
.ut.match["an RDB closing triggers nothing"; {CALLS::(); ERRS::(); close 40i; (count CALLS; count ERRS)}; (0; 0)];
