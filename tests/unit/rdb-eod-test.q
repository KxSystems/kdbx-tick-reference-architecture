// tests/unit/rdb-eod-test.q — the RDB side of leadership and the fenced end of day in
// core/src/rdb.q: the end-of-day priority (-eodPriority, RDB_EOD_PRIORITY_<proc>,
// RDB_EOD_PRIORITY, role defaults), .rdb.replayOk from .u.rep, the follower action
// .rdb.eodClear, the core TP's .u.end (leader saves, follower clears, failure keeps the rows),
// the fencing TP's .u.endAs (leader saves and acks, follower holds), .rdb.eodHold /
// .rdb.eodConfirmed, the save of a held day by a newly elected leader (.rdb.i.saveHeld), the
// pending ack re-sent on reconnect, the overdue-hold report, and the HDB-list announcement
// sent only to a TP that consumes it.
//
// No stack: core/utils/main.q is loaded (hooks, logging stubs replace it), the rdb.q
// definitions are loaded alone with .ut.loadDefs, .rdb.eod is replaced by a recorder that
// clears the tables like a save would, and .rdb.i.tpSend records what would go to the TP.
// Run through: q tests/unit/run-unit.q -suite rdb-eod -q
home:.ut.home;
system"l ",home,"/core/utils/main.q";
tmp:.ut.tmpdir[];
LOGS:();
fmt:{[m] if[10h=type m; :m]; {[s;v] i:first s ss "%"; $[null i; s; (i#s),(.ut.i.str v),(i+2)_s]}/[first m; 1_m]};
.log.info:{[m] LOGS,:enlist fmt m}; .log.warn:.log.info; .log.error:.log.info; .log.debug:{[m]};
logged:{[s] any 0<count each LOGS ss\: s};
nlogged:{[s] `long$sum 0<count each LOGS ss\: s};
.ra.procName:"RDB_0";
.rdb.role:`follower; CLI_ARGS:enlist[`hdbPort]!enlist enlist "5012";
.rdb.hdbHosts:enlist "localhost"; .rdb.hdbDir:tmp;
.timer.funcs:()!();
TP_H:0Ni; NO_PERSIST:0b; MAIN_FLAG:0b;
setenv[`RDB_EOD_PRIORITY; ""]; setenv[`RDB_EOD_PRIORITY_RDB_0; ""]; setenv[`RDB_EOD_ACK_TIMEOUT_MS; ""];
defs:`.rdb.i.priorityPinned`.rdb.eodPriority`.rdb.tpDate`.rdb.replayOk`.rdb.eodAckTimeoutMs,
    `.rdb.i.tpSend`.rdb.i.tpCaps`.rdb.i.announceHdbs`.rdb.addHdb,
    `.rdb.i.gTables`.rdb.eodClear`.rdb.hooks.eod`.rdb.hooks.afterReplay`.rdb.held`.rdb.heldSince`.rdb.eodHold`.rdb.eodConfirmed`.u.eodConfirmed,
    `.rdb.eodFailed`.rdb.i.runEod`.rdb.i.saveHeld`.rdb.i.pendingAck`.rdb.i.ack`.rdb.i.resendAck`.rdb.i.endOfDay`.u.end`.u.endAs,
    `.rdb.i.heldOverdue`.rdb.i.reportHeld`.u.rep`.rdb.eodPast`.rdb.i.runPast;
.ut.loadDefs["core/src/rdb.q"; defs];
// the TP seam: record instead of sending; "connected" when TP_H is not null
SENT:(); .rdb.i.tpSend:{[msg] if[null TP_H; :0b]; SENT,:enlist msg; 1b};
// the leader action: record the rows it was given and clear, like the real save
SAVED:(); .rdb.eod:{[x] t:.rdb.i.gTables[]; SAVED,:enlist (x; t!count each value each t); @[`.;t;@[;`sym;`g#]0#];};
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
plain:([] time:`timespan$(); sym:`symbol$(); v:`long$());                        / no `g#: not an ingest table
@[;`sym;`g#] each `trade`quote;
rows:{[n;t0] ([] time:t0+0D00:01*til n; sym:n#`B`A; price:`float$til n)};
put:{[t;r] @[`.;t;:;r]; @[t;`sym;`g#];};
reset:{[] put[`trade; 0#trade]; put[`quote; 0#quote]; plain::0#plain; .rdb.tpDate::0Nd; .rdb.held::(`date$())!(); .rdb.heldSince::(`date$())!`timestamp$(); .rdb.eodFailed::0Nd; .rdb.i.pendingAck::(); .rdb.hooks.eod::()!(); SENT::(); SAVED::(); LOGS::(); TP_H::1i; .rdb.i.tpCaps::`rdbHdbs`rdbReady`eodAck};
acks:{[] SENT where (first each SENT)~\:`.u.eodAck};

.ut.feature "the end-of-day priority: CLI, per-process env, env, role default";
prio:{[role;args] .rdb.role::role; CLI_ARGS::args; .ut.loadDefs["core/src/rdb.q"; `.rdb.i.priorityPinned`.rdb.eodPriority]; (.rdb.eodPriority; .rdb.i.priorityPinned)};
.ut.match["-role leader defaults to 0, not pinned"; {prio[`leader; ()!()]}; (0j; 0b)];
.ut.match["-role follower defaults to 100"; {prio[`follower; ()!()]}; (100j; 0b)];
.ut.match["a component role (chained, writedown) defaults to null: never elected unless the extension sets one"; {(first prio[`chained; ()!()]; first prio[`writedown; ()!()])}; (0Nj; 0Nj)];
.ut.match["-eodPriority 7 pins it on any role"; {prio[`chained; enlist[`eodPriority]!enlist enlist "7"]}; (7j; 1b)];
.ut.match["RDB_EOD_PRIORITY pins every RDB of the stack"; {setenv[`RDB_EOD_PRIORITY; "42"]; r:prio[`follower; ()!()]; setenv[`RDB_EOD_PRIORITY; ""]; r}; (42j; 1b)];
.ut.match["RDB_EOD_PRIORITY_<procName> beats RDB_EOD_PRIORITY, and -eodPriority beats both"; {setenv[`RDB_EOD_PRIORITY; "42"]; setenv[`RDB_EOD_PRIORITY_RDB_0; enlist "3"]; a:first prio[`follower; ()!()]; b:first prio[`follower; enlist[`eodPriority]!enlist enlist "1"]; setenv[`RDB_EOD_PRIORITY; ""]; setenv[`RDB_EOD_PRIORITY_RDB_0; ""]; (a;b)}; (3j; 1j)];
.ut.match["a non-numeric pin is ignored (role default, not pinned)"; {setenv[`RDB_EOD_PRIORITY; "high"]; r:prio[`leader; ()!()]; setenv[`RDB_EOD_PRIORITY; ""]; r}; (0j; 0b)];
.ut.match["RDB_EOD_ACK_TIMEOUT_MS unset -> 300000"; {.rdb.eodAckTimeoutMs}; 300000];
.rdb.role:`follower; CLI_ARGS:enlist[`hdbPort]!enlist enlist "5012"; .ut.loadDefs["core/src/rdb.q"; `.rdb.i.priorityPinned`.rdb.eodPriority];

.ut.feature ".u.rep sets .rdb.replayOk";
upd:{[t;x] t insert x};
.ut.match["no log to replay (null): ok, nothing inserted"; {.rdb.replayOk::0b; .u.rep[(); (0N; `)]; (.rdb.replayOk; count trade)}; (1b; 0)];
.ut.match["a readable log is replayed and ok"; {reset[]; L:hsym `$tmp,"/tplog"; L set (); h:hopen L; h enlist (`upd; `trade; rows[3; 0D09:00]); hclose h; .rdb.replayOk::0b; .u.rep[(); (1; L)]; system"cd ",home; (.rdb.replayOk; count trade)}; (1b; 3)];
.ut.match["an unreadable log leaves the process alive, warned, and NOT ok"; {reset[]; .rdb.replayOk::1b; .u.rep[(); (1; hsym `$tmp,"/nolog")]; system"cd ",home; (.rdb.replayOk; logged "tplog replay skipped")}; (0b; 1b)];

.ut.feature ".rdb.eodClear — the follower action";
.ut.match["clears every `g#sym table, keeps the attribute, leaves other tables alone"; {reset[]; put[`trade; rows[2; 0D09:00]]; put[`quote; ([] time:enlist 0D09:00; sym:enlist `A; bid:enlist 1f)]; plain::([] time:enlist 0D09:00; sym:enlist `A; v:enlist 1); .rdb.eodClear[]; (count trade; count quote; attr trade`sym; count plain)}; (0; 0; `g; 1)];

.ut.feature "a core TP's .u.end: the role's own flag decides, nothing is held or acked";
.ut.match["leader: .rdb.eod runs with the day's rows, eodFailed null, hooks run, tpDate advanced, no ack"; {reset[]; MAIN_FLAG::1b; HOOKED::0Nd; .rdb.hooks.eod[`t]:{[d] HOOKED::d}; put[`trade; rows[2; 0D09:00]]; .u.end 2026.01.05; (SAVED; count trade; .rdb.eodFailed; HOOKED; .rdb.tpDate; count acks[])}; (enlist (2026.01.05; `quote`trade!0 2); 0; 0Nd; 2026.01.05; 2026.01.06; 0)];
.ut.match["follower: cleared at once, nothing held, no save, no ack"; {reset[]; MAIN_FLAG::0b; put[`trade; rows[2; 0D09:00]]; .u.end 2026.01.05; (count SAVED; count trade; count .rdb.held; count acks[])}; (0; 0; 0; 0)];
.ut.match["-noPersist leader: cleared, no save"; {reset[]; MAIN_FLAG::1b; NO_PERSIST::1b; put[`trade; rows[2; 0D09:00]]; .u.end 2026.01.05; NO_PERSIST::0b; (count SAVED; count trade)}; (0; 0)];
.ut.match["a failing save keeps the rows in the live tables, records the date, logs the rows and the table; the hooks still run"; {reset[]; MAIN_FLAG::1b; HOOKED::0b; .rdb.hooks.eod[`t]:{[d] HOOKED::1b}; put[`trade; rows[2; 0D09:00]]; .rdb.eod:{[x] '"./sym. OS reports: No such file"}; .u.end 2026.01.03; (count trade; .rdb.eodFailed; logged "END OF DAY SAVE FAILED for 2026.01.03"; logged "2 row(s)"; logged "trade"; logged "No such file"; HOOKED)}; (2; 2026.01.03; 1b; 1b; 1b; 1b; 1b)];
.ut.match["... and the next successful end of day clears .rdb.eodFailed"; {.rdb.eod:{[x] t:.rdb.i.gTables[]; SAVED,:enlist (x; t!count each value each t); @[`.;t;@[;`sym;`g#]0#];}; .u.end 2026.01.04; .rdb.eodFailed}; 0Nd];
.ut.match["tpDate never moves backwards (a held day saved later)"; {.rdb.tpDate::2026.02.01; .u.end 2026.01.04; .rdb.tpDate}; 2026.02.01];

.ut.feature "a fencing TP's .u.endAs on a follower: the day is held, new rows go into fresh tables";
.ut.match["MAIN_FLAG taken from the TP, snapshot held under the date, live tables emptied, warned"; {reset[]; MAIN_FLAG::1b; put[`trade; rows[3; 0D09:00]]; put[`quote; ([] time:enlist 0D09:00; sym:enlist `A; bid:enlist 1f)]; .u.endAs[2026.01.05; 0b]; (MAIN_FLAG; key .rdb.held; count each .rdb.held 2026.01.05; count trade; count quote; count SAVED; count acks[]; logged "3 row(s)"; logged "held in memory")}; (0b; enlist 2026.01.05; `quote`trade!1 3; 0; 0; 0; 0; 0b; 1b)];
.ut.true["... the hold records when it started"; {(2026.01.05 in key .rdb.heldSince) and 0D00:00:05 > .z.p - .rdb.heldSince 2026.01.05}];
.ut.match["rows published after the hold land in the live tables only; the snapshot is unchanged"; {upd[`trade; rows[2; 0D00:01]]; (count trade; count .rdb.held[2026.01.05;`trade])}; (2; 3)];
.ut.match["the TP's confirmation releases the hold and leaves the new day alone"; {.u.eodConfirmed 2026.01.05; (count .rdb.held; count .rdb.heldSince; count trade; logged "4 held row(s) released")}; (0; 0; 2; 1b)];
.ut.match["a confirmation for a day not held is a no-op"; {LOGS::(); .rdb.eodConfirmed 2025.01.01; (count .rdb.held; count LOGS)}; (0; 0)];
.ut.match["the same date held twice keeps the first snapshot and the live tables, with an error"; {reset[]; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 0b]; put[`trade; rows[1; 0D10:00]]; .u.endAs[2026.01.05; 0b]; (count .rdb.held[2026.01.05;`trade]; count trade; logged "already held")}; (3; 1; 1b)];
.ut.match["a second unconfirmed day is held too (never dropped) and reported as an error"; {.u.endAs[2026.01.06; 0b]; (asc key .rdb.held; count .rdb.held[2026.01.06;`trade]; logged "still unconfirmed by the TP")}; (`s#2026.01.05 2026.01.06; 1; 1b)];
.ut.match["an overdue hold is reported, not dropped; a fresh one is not"; {reset[]; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 0b]; .rdb.heldSince[2026.01.05]:.z.p-1000000j*1+.rdb.eodAckTimeoutMs; put[`trade; rows[1; 0D10:00]]; .u.endAs[2026.01.06; 0b]; LOGS::(); .rdb.i.reportHeld[]; (.rdb.i.heldOverdue[]; nlogged "unconfirmed for more than"; logged "2026.01.05"; count .rdb.held)}; (enlist 2026.01.05; 1; 1b; 2)];
.ut.true["... the report is on the housekeeping timer (rdb.q registers .rdb.i.reportHeld as .timer.funcs[`rdbEodHold])"; {any read0[hsym `$home,"/core/src/rdb.q"] like ".timer.funcs?`rdbEodHold?:.rdb.i.reportHeld;*"}];
.ut.match["-noPersist follower under a fencing TP: cleared, nothing held"; {reset[]; NO_PERSIST::1b; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 0b]; NO_PERSIST::0b; (count trade; count .rdb.held)}; (0; 0)];

.ut.feature "a fencing TP's .u.endAs on the leader: save, then confirm";
.ut.match["MAIN_FLAG set, the save runs, the ack (.u.eodAck; procName; date; 1b) is sent, nothing held"; {reset[]; MAIN_FLAG::0b; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 1b]; (MAIN_FLAG; SAVED; acks[]; count .rdb.held; count trade)}; (1b; enlist (2026.01.05; `quote`trade!0 3); enlist (`.u.eodAck; "RDB_0"; 2026.01.05; 1b); 0; 0)];
.ut.match["a failed save acks 0b, records the date, and holds what is left under the day so the new day's rows never mix with it"; {reset[]; put[`trade; rows[3; 0D09:00]]; .rdb.eod:{[x] '"disk full"}; .u.endAs[2026.01.05; 1b]; .rdb.eod:{[x] t:.rdb.i.gTables[]; SAVED,:enlist (x; t!count each value each t); @[`.;t;@[;`sym;`g#]0#];}; (acks[]; .rdb.eodFailed; count trade; count .rdb.held[2026.01.05;`trade])}; (enlist (`.u.eodAck; "RDB_0"; 2026.01.05; 0b); 2026.01.05; 0; 3)];
.ut.match["... another RDB saves it and the confirmation releases the hold; a retry by hand here saves the hold instead"; {.u.eodConfirmed 2026.01.05; a:count .rdb.held; put[`trade; rows[2; 0D09:00]]; .rdb.eod:{[x] '"disk full"}; .u.endAs[2026.01.06; 1b]; .rdb.eod:{[x] t:.rdb.i.gTables[]; SAVED,:enlist (x; t!count each value each t); @[`.;t;@[;`sym;`g#]0#];}; .u.endAs[2026.01.06; 1b]; (a; SAVED; count .rdb.held; .rdb.eodFailed; last acks[])}; (0; enlist (2026.01.06; `quote`trade!0 2); 0; 0Nd; (`.u.eodAck; "RDB_0"; 2026.01.06; 1b))];
.ut.match["a day that closed before this RDB connected (x < tpDate, re-issued by the TP) is NOT saved from the live tables: .rdb.eodPast decides, the default refuses, acks 0b, nothing held"; {reset[]; .rdb.tpDate::2026.01.06; put[`trade; rows[2; 0D00:01]]; .u.endAs[2026.01.05; 1b]; (count SAVED; acks[]; .rdb.eodFailed; count trade; count .rdb.held; logged "nothing of 2026.01.05 here")}; (0; enlist (`.u.eodAck; "RDB_0"; 2026.01.05; 0b); 2026.01.05; 2; 0; 1b)];
.ut.match["... a role that keeps that day on disk overrides .rdb.eodPast and acks 1b"; {reset[]; .rdb.tpDate::2026.01.06; PAST::0Nd; .rdb.eodPast:{[x] PAST::x; 1b}; put[`trade; rows[2; 0D00:01]]; .u.endAs[2026.01.05; 1b]; r:(PAST; acks[]; .rdb.eodFailed; count trade); .ut.loadDefs["core/src/rdb.q"; `.rdb.eodPast]; r}; (2026.01.05; enlist (`.u.eodAck; "RDB_0"; 2026.01.05; 1b); 0Nd; 2)];
.ut.match["... under a core TP (not fenced) a manual .u.end[x] after a failed save still saves the live tables (the documented remedy)"; {reset[]; MAIN_FLAG::1b; .rdb.tpDate::2026.01.06; put[`trade; rows[2; 0D09:00]]; .u.end 2026.01.05; (SAVED; count trade)}; (enlist (2026.01.05; `quote`trade!0 2); 0)];
.ut.match["-noPersist leader: no save, still confirms (the followers must not hold an ephemeral day)"; {reset[]; NO_PERSIST::1b; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 1b]; NO_PERSIST::0b; (count SAVED; acks[]; count trade)}; (0; enlist (`.u.eodAck; "RDB_0"; 2026.01.05; 1b); 0)];
.ut.match["with the TP unreachable the ack is kept and re-sent on the next connect"; {reset[]; TP_H::0Ni; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 1b]; a:(count acks[]; .rdb.i.pendingAck); TP_H::1i; .rdb.i.resendAck[]; (a; acks[]; .rdb.i.pendingAck)}; ((0; (2026.01.05; 1b)); enlist (`.u.eodAck; "RDB_0"; 2026.01.05; 1b); ())];
.ut.match["... but not to a TP that does not consume acks"; {reset[]; .rdb.i.pendingAck::(2026.01.05; 1b); .rdb.i.tpCaps::`rdbHdbs`rdbReady; .rdb.i.resendAck[]; count acks[]}; 0];

.ut.feature "F2: a follower promoted after the leader died saves the held day from its snapshot";
.ut.match["hold the day, ingest the new day, then .u.endAs[date;1b]: the save sees the held rows, the new day's rows come back, the hold is dropped, the ack is 1b"; {reset[]; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 0b]; upd[`trade; rows[2; 0D00:01]]; .u.endAs[2026.01.05; 1b]; (SAVED; count trade; exec time from trade; count .rdb.held; acks[]; attr trade`sym; logged "saving 3 held row(s)")}; (enlist (2026.01.05; `quote`trade!0 3); 2; 0D00:01 0D00:02; 0; enlist (`.u.eodAck; "RDB_0"; 2026.01.05; 1b); `g; 1b)];
.ut.match["a failing save of a held day keeps the snapshot and the new day's rows apart, acks 0b"; {reset[]; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 0b]; upd[`trade; rows[2; 0D00:01]]; .rdb.eod:{[x] '"disk full"}; .u.endAs[2026.01.05; 1b]; .rdb.eod:{[x] t:.rdb.i.gTables[]; SAVED,:enlist (x; t!count each value each t); @[`.;t;@[;`sym;`g#]0#];}; (count .rdb.held[2026.01.05;`trade]; count trade; .rdb.eodFailed; acks[])}; (3; 2; 2026.01.05; enlist (`.u.eodAck; "RDB_0"; 2026.01.05; 0b))];
.ut.match["... and the retry by hand saves it"; {LOGS::(); .u.endAs[2026.01.05; 1b]; (SAVED; count .rdb.held; .rdb.eodFailed; count trade)}; (enlist (2026.01.05; `quote`trade!0 3); 0; 0Nd; 2)];
.ut.match["a leader with no hold for that date saves the live tables (the usual case)"; {reset[]; put[`trade; rows[4; 0D09:00]]; .u.endAs[2026.01.05; 1b]; (SAVED; count trade)}; (enlist (2026.01.05; `quote`trade!0 4); 0)];

.ut.feature "the HDB reload list: accepted on a follower, announced only to a TP that consumes it";
.ut.match["a follower accepts .rdb.addHdb (the list is used only if it is promoted)"; {reset[]; .rdb.addHdb["localhost";"5041"]}; `ok];
.ut.match["... the list widened and was announced as (.u.rdbHdbs; procName; hosts; ports)"; {(.rdb.hdbHosts; CLI_ARGS`hdbPort; SENT)}; (("localhost";"localhost"); ("5012";"5041"); enlist (`.u.rdbHdbs; "RDB_0"; ("localhost";"localhost"); ("5012";"5041")))];
.ut.match["a known peer is reported as exists"; {.rdb.addHdb[`localhost;5041]}; `exists];
.ut.match["announcing with no TP connection is a no-op"; {TP_H::0Ni; .rdb.i.announceHdbs[]}; ()];
.ut.match["a core TP (no .u.rdbHdbs) is never sent the announcement"; {reset[]; .rdb.i.tpCaps::`rdbReady`eodAck; .rdb.i.announceHdbs[]; count SENT}; 0];
