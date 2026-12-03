// tests/unit/rdb-eod-test.q — the RDB side of leadership and the fenced end of day in
// core/src/rdb.q: the end-of-day priority (-eodPriority, RDB_EOD_PRIORITY_<proc>,
// RDB_EOD_PRIORITY, role defaults), .rdb.replayOk from .u.rep, the follower action
// .rdb.eodClear, the core TP's .u.end (leader saves, follower clears, failure keeps the rows),
// the fencing TP's .u.endAs (leader saves and acks, follower holds), .rdb.eodHold /
// .rdb.eodConfirmed, the save of a held day by a newly elected leader (.rdb.i.saveHeld), the
// pending ack re-sent on reconnect, the overdue-hold report, and the HDB-list announcement
// sent only to a TP that consumes it. And, since core 1.5: the default .rdb.eod itself (the
// save built aside under stage$ and committed by rename through core/utils/part.q, .owner on
// each table, the closure record written last, an empty table never written over an existing
// partition, per-table ownership: a role that owns nothing writes nothing), .rdb.i.migrate, and
// the connect handshake's sixth element (.rdb.tpInfo, set before the replay; () from a TP
// without .u.subInfo).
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
.ut.match["the query role and any other component role default to null: never elected unless the extension sets one"; {(first prio[`query; ()!()]; first prio[`custom; ()!()])}; (0Nj; 0Nj)];
.ut.match["-eodPriority 7 pins it on any role"; {prio[`query; enlist[`eodPriority]!enlist enlist "7"]}; (7j; 1b)];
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
// q stores same-keyed dictionaries as a table: after one held day the values of .rdb.held are a table whose columns are that day's tables, and stay one (empty) once it is released
.ut.match["a day with ONE table held and released, then a day with TWO tables: held (no 'mismatch), the date advanced, the hooks run"; {reset[]; HOOKED::0Nd; .rdb.hooks.eod[`t]:{[d] HOOKED::d}; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 0b]; .u.eodConfirmed 2026.01.05; put[`trade; rows[2; 0D09:00]]; put[`quote; ([] time:enlist 0D09:00; sym:enlist `A; bid:enlist 1f)]; r:@[{.u.endAs[x; 0b]; `ok}; 2026.01.06; {x}]; (r; key .rdb.held; count each .rdb.held 2026.01.06; .rdb.tpDate; HOOKED; count trade; count quote)}; (`ok; enlist 2026.01.06; `quote`trade!1 2; 2026.01.07; 2026.01.06; 0; 0)];
.ut.match["the same while the first day is STILL held: both days held, each with its own tables"; {reset[]; put[`trade; rows[3; 0D09:00]]; .u.endAs[2026.01.05; 0b]; put[`trade; rows[2; 0D09:00]]; put[`quote; ([] time:enlist 0D09:00; sym:enlist `A; bid:enlist 1f)]; r:@[{.u.endAs[x; 0b]; `ok}; 2026.01.06; {x}]; (r; key .rdb.held; key .rdb.held 2026.01.05; asc key .rdb.held 2026.01.06; .rdb.tpDate)}; (`ok; 2026.01.05 2026.01.06; enlist `trade; `s#`quote`trade; 2026.01.07)];
.ut.match["a day with FEWER tables than the one still held carries its own tables only (no null entry padded in)"; {reset[]; put[`trade; rows[3; 0D09:00]]; put[`quote; ([] time:enlist 0D09:00; sym:enlist `A; bid:enlist 1f)]; .u.endAs[2026.01.05; 0b]; put[`trade; rows[2; 0D09:00]]; .u.endAs[2026.01.06; 0b]; (key .rdb.held 2026.01.06; count each .rdb.held 2026.01.06; asc key .rdb.held 2026.01.05)}; (enlist `trade; enlist[`trade]!enlist 2; `s#`quote`trade)];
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

// ── core 1.5: the save built aside, per-table ownership, the closure record, the handshake ──
// The real .rdb.eod against a scratch HDB root (it saves into `:., so each call runs from
// inside the root), with the catalog's ownership stubbed: OWNED is what the role `rdb owns.
ehdb:tmp,"/ehdb"; eroot:hsym `$ehdb; system"mkdir -p ",ehdb;
.catalog.partitioned:`trade`quote; .catalog.streaming:`trade`quote; .catalog.persisted:{[] `trade`quote};
OWNED:`trade`quote;
.catalog.owner:{[t] $[t in OWNED; `rdb; t in `trade`quote; `wdb; `]};
.catalog.owned:{[r] $[r=`rdb; OWNED; `symbol$()]};
SAVERS:`rdb`wdb; .catalog.saver:{[r] r in SAVERS};                      / the roles that save the stream (core/utils/catalog.q)
.ut.loadDefs["core/src/rdb.q"; `.rdb.i.partExists`.rdb.i.eodTables`.rdb.fillPartitions`.rdb.i.eodStub`.rdb.i.owned`.rdb.i.ensureSym`.rdb.i.ownerSaves`.rdb.i.reloadHdb`.rdb.i.save`.rdb.i.hdpf`.rdb.hdbPeers`.rdb.eod`.rdb.tpInfo`.rdb.i.migrated`.rdb.i.migrate`.rdb.i.handshake`.rdb.i.onHandshake];
.part.setRole`rdb; .rdb.hdbDir:ehdb; .u.x:("0";"1"); .part.ensureSym eroot;
.part.i.today:{[] 2026.02.01};
inRoot:{[f;d] system"cd ",ehdb; r:@[{[f;d] f d; `ok}[f]; d; {x}]; system"cd ",home; r};
T:{[d;t] ` sv eroot,(`$string d),t};
rdT:{[d;t] m:get ` sv T[d;t],`; s:get ` sv eroot,`sym; flip cols[m]!{[s;m;c] v:m c; $[20h=type v; s "j"$v; v]}[s;m] each cols m};
snapT:{[p] fs:asc (),key p; fs!{[p;f] read1 ` sv p,f}[p] each fs};
qrow:([] time:enlist 0D09:00; sym:enlist `A; bid:enlist 1f);

.ut.feature "the default .rdb.eod: built aside, committed by rename, .owner on each table, the closure record last";
.ut.match["a day with rows in one table: the save succeeds from inside the root"; {reset[]; put[`trade; rows[3; 0D09:00]]; inRoot[.rdb.eod; 2026.01.05]}; `ok];
.ut.match["the table is on disk laid out as .Q.dpft would: sym first, sym-sorted, `p#, enumerated"; {m:get ` sv T[2026.01.05;`trade],`; (rdT[2026.01.05;`trade]; cols m; attr m`sym; type m`sym)}; (`sym xasc `sym xcols rows[3; 0D09:00]; `sym`time`price; `p; 20h)];
.ut.match["it carries .owner: written by the role rdb for the role rdb, not a delegate, complete"; {o:.part.owner[eroot;2026.01.05;`trade]; (o`role; o`writer; o`proc; o`delegate; o`complete)}; ("rdb"; "rdb"; "RDB_0"; enlist "0"; enlist "1")];
.ut.match["the table with no rows today got an empty partition as a stub (marked .stub, no .owner), laid out the same way"; {m:get ` sv T[2026.01.05;`quote],`; (count m; cols m; .part.isStub[eroot;2026.01.05;`quote]; count .part.owner[eroot;2026.01.05;`quote])}; (0; `sym`time`bid; 1b; 0)];
.ut.match["the closure record is written: complete=1, by rdb, epoch and msgs -1, the rows per table"; {c:.part.closure[eroot;2026.01.05]; (c`complete; c`by; c`proc; c`epoch; c`msgs; c`rows; c`skipped; c`reason)}; (enlist "1"; "rdb"; "RDB_0"; "-1"; "-1"; "trade:3,quote:0"; ""; "")];
.ut.match["the live tables are empty and keep `g#sym; nothing is left under stage$"; {(count trade; count quote; attr trade`sym; attr quote`sym; count @[key; ` sv eroot,.part.wip; {()}])}; (0; 0; `g; `g; 0)];
.ut.match["a day with no rows at all still closes: every table a stub, a complete record with zero rows"; {reset[]; r:inRoot[.rdb.eod; 2026.01.06]; c:.part.closure[eroot;2026.01.06]; (r; .part.isStub[eroot;2026.01.06] each `trade`quote; c`complete; c`rows)}; (`ok; 11b; enlist "1"; "trade:0,quote:0")];

.ut.feature "the default .rdb.eod never writes an empty table over an existing partition, and replaces a stub with rows";
(` sv T[2026.01.07;`trade],`) set .Q.en[eroot] rows[2; 0D10:00];            / another writer's partition of the day
E7:snapT T[2026.01.07;`trade];
.ut.match["trade is empty in memory and its partition exists: it is left byte-identical; quote (rows) is committed beside it"; {reset[]; put[`quote; qrow]; r:inRoot[.rdb.eod; 2026.01.07]; (r; E7~snapT T[2026.01.07;`trade]; rdT[2026.01.07;`quote]; (.part.closure[eroot;2026.01.07])`rows)}; (`ok; 1b; `sym xcols qrow; "quote:1")];
.ut.match["a stub in the way of a table with rows is replaced by the rows"; {reset[]; put[`quote; qrow]; .part.stub[eroot;2026.01.08;`quote;0!select from 0#get ` sv T[2026.01.07;`quote],`]; a:.part.isStub[eroot;2026.01.08;`quote]; r:inRoot[.rdb.eod; 2026.01.08]; (a; r; .part.isStub[eroot;2026.01.08;`quote]; count rdT[2026.01.08;`quote])}; (1b; `ok; 0b; 1)];

.ut.feature "the default .rdb.eod: a failed save keeps every row in memory and exposes nothing";
PE:.part.end;
.ut.match["a commit that fails (disk full) is a signal, the rows are still in the live tables, no date directory appears, the build is gone"; {reset[]; put[`trade; rows[3; 0D09:00]]; .part.end:{[r;d;s;o] .part.abort s; '"disk full"}; r:inRoot[.rdb.eod; 2026.01.09]; .part.end:PE; (r; count trade; ()~key ` sv eroot,`2026.01.09; .part.closed[eroot;2026.01.09]; count @[key; ` sv eroot,.part.wip; {()}])}; ("disk full"; 3; 1b; 0b; 0)];
.ut.match["... through the core's .rdb.i.runEod that is END OF DAY SAVE FAILED with the date recorded; the retry saves"; {.part.end:{[r;d;s;o] .part.abort s; '"disk full"}; system"cd ",ehdb; a:.rdb.i.runEod 2026.01.09; .part.end:PE; b:.rdb.i.runEod 2026.01.09; system"cd ",home; (a; logged "END OF DAY SAVE FAILED for 2026.01.09"; b; .rdb.eodFailed; count trade; count rdT[2026.01.09;`trade])}; (0b; 1b; 1b; 0Nd; 0; 3)];

.ut.feature "per-table ownership in the default .rdb.eod";
.ut.match["a role rdb that owns nothing (a component's saver owns the persisted tables) refuses: a signal, nothing written, the rows kept"; {reset[]; OWNED::`symbol$(); put[`trade; rows[3; 0D09:00]]; r:inRoot[.rdb.eod; 2026.01.10]; OWNED::`trade`quote; (r like "ownership: the role rdb owns no table*"; count trade; ()~key ` sv eroot,`2026.01.10; .part.closed[eroot;2026.01.10])}; (1b; 3; 1b; 0b)];
.ut.match["a role rdb that owns one of two persisted tables saves that one only; the other belongs to a SAVER role (it has the same rows from the stream), so its rows leave memory; the record lists what it saved"; {reset[]; OWNED::enlist `trade; put[`trade; rows[2; 0D09:00]]; put[`quote; qrow]; r:inRoot[.rdb.eod; 2026.01.11]; OWNED::`trade`quote; (r; count rdT[2026.01.11;`trade]; .part.isStub[eroot;2026.01.11;`quote]; count quote; (.part.closure[eroot;2026.01.11])`rows)}; (`ok; 2; 1b; 0; "trade:2")];
// r2 review S2-3: "their owner has them" is true only of an owner that saves the stream
.ut.match["the other persisted table belongs to a role that does NOT save the stream: its rows are the only copy, so they are kept in memory, not saved, and reported; the owned table is saved"; {reset[]; OWNED::enlist `trade; SAVERS::enlist `rdb; put[`trade; rows[2; 0D09:00]]; put[`quote; qrow]; r:inRoot[.rdb.eod; 2026.01.13]; OWNED::`trade`quote; SAVERS::`rdb`wdb;
    (r; count rdT[2026.01.13;`trade]; count trade; quote~qrow; .part.isStub[eroot;2026.01.13;`quote]; (.part.closure[eroot;2026.01.13])`rows; logged "1 row(s) of 2026.01.13 NOT saved and NOT cleared"; logged "quote] are persisted but owned by role(s)"; logged "wdb], which do not save the stream")};
    (`ok; 2; 0; 1b; 1b; "trade:2"; 1b; 1b; 1b)];
.ut.match["... nothing is reported for such a table when it holds no rows"; {reset[]; OWNED::enlist `trade; SAVERS::enlist `rdb; put[`trade; rows[1; 0D09:00]]; r:inRoot[.rdb.eod; 2026.01.14]; OWNED::`trade`quote; SAVERS::`rdb`wdb; (r; logged "NOT saved and NOT cleared")}; (`ok; 0b)];
.ut.match["a catalog that cannot say who saves (no .catalog.saver: not validated, or older than the rule) never has a table emptied on its word"; {reset[]; OWNED::enlist `trade; f:.catalog.saver; ![`.catalog;();0b;enlist `saver]; put[`trade; rows[1; 0D09:00]]; put[`quote; qrow]; r:@[inRoot[.rdb.eod]; 2026.01.15; {x}]; .catalog.saver:f; OWNED::`trade`quote; (r; .rdb.i.ownerSaves `quote; count quote; logged "NOT saved and NOT cleared")}; (`ok; 1b; 1; 1b)];
.ut.match["a table a batch delegate rewrote for that date is not replaced: skipped, warned, listed in the record; the other table is saved"; {reset[];
    .part.setRole`batch; .part.write[eroot;2026.01.12;`trade;rows[1; 0D08:00];()!()]; .part.setRole`rdb;
    put[`trade; rows[3; 0D09:00]]; put[`quote; qrow]; r:inRoot[.rdb.eod; 2026.01.12];
    (r; count rdT[2026.01.12;`trade]; (.part.owner[eroot;2026.01.12;`trade])`writer; count rdT[2026.01.12;`quote]; (.part.closure[eroot;2026.01.12])`skipped; logged "rewritten by a batch delegate"; count trade)};
    (`ok; 1; "batch"; 1; "trade"; 1b; 0)];
.ut.match["a date that is already closed complete keeps its record when the save is run again by hand"; {reset[]; a:(.part.closure[eroot;2026.01.05])`at; put[`trade; rows[1; 0D09:00]]; r:inRoot[.rdb.eod; 2026.01.05]; (r; a~(.part.closure[eroot;2026.01.05])`at; logged "already has a complete closure record"; count rdT[2026.01.05;`trade])}; (`ok; 1b; 1b; 1)];
.ut.match["the saved root mounts and every table queries on every date"; {system"l ",ehdb; r:(count select from trade where date=2026.01.05; count select from quote where date=2026.01.06; count select from quote where date=2026.01.07; `trade`quote in .Q.pt); system"cd ",home; r}; (1; 0; 1; 11b)];
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$()); quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$()); @[;`sym;`g#] each `trade`quote;

.ut.feature "the sym file at start-up: created only by an RDB that writes the root";
// r2 review S2-5: a query RDB (its role owns nothing) may have the HDB read-only or not mounted
symAt:{[d] not ()~key hsym `$d,"/sym"};
mkd:{[n] d:tmp,"/",n; system"mkdir -p ",d; .rdb.hdbDir::d; d};
.ut.match["a persisting RDB whose role owns a table creates <hdbDir>/sym (the 8-byte empty symbol list)"; {d:mkd "sym-owner"; r:.rdb.i.ensureSym[]; (r; symAt d; read1 hsym `$d,"/sym")}; (`created; 1b; 0xff010b0000000000)];
.ut.match["... and finds it there the next time"; {.rdb.i.ensureSym[]}; `exists];
.ut.match["an RDB whose role owns no table (a query RDB under a component's saver) does not touch the directory: no sym, nothing else"; {d:mkd "sym-query"; OWNED::`symbol$(); r:.rdb.i.ensureSym[]; OWNED::`trade`quote; (r; symAt d; count key hsym `$d)}; (`skipped; 0b; 0)];
.ut.match["... nor is a directory that does not exist looked at, and nothing is logged as an error (a query RDB without the HDB mounted)"; {LOGS::(); .rdb.hdbDir::tmp,"/sym-absent"; OWNED::`symbol$(); r:.rdb.i.ensureSym[]; OWNED::`trade`quote; (r; ()~key hsym `$tmp,"/sym-absent"; logged "HDB sym file")}; (`skipped; 1b; 0b)];
.ut.match["-noPersist: not created either"; {d:mkd "sym-nopersist"; NO_PERSIST::1b; r:.rdb.i.ensureSym[]; NO_PERSIST::0b; (r; symAt d)}; (`skipped; 0b)];
.ut.match["an owner that cannot create it logs the error and carries on (`failed), as before"; {LOGS::(); (hsym `$tmp,"/sym-afile") 0: enlist "a file, not a directory"; .rdb.hdbDir::tmp,"/sym-afile/hdb"; r:.rdb.i.ensureSym[]; (r; logged "HDB sym file")}; (`failed; 1b)];
.ut.true["rdb.q calls it at load, after the role's tables are known, and no longer calls .part.ensureSym unguarded"; {ls:read0 hsym `$home,"/core/src/rdb.q"; (any ls like ".rdb.i.ensureSym[[]];*") and not any ls like "if[[]not NO_PERSIST; @[[].part.ensureSym*"}];
.rdb.hdbDir:ehdb;

.ut.feature ".rdb.i.migrate: the dates an older stack left on disk are closed once, by an RDB that saves";
MIG:(); PM:.part.migrate; .part.migrate:{[r;i;d] MIG,:enlist (r;i;d); `closed`left`moved!(`date$();`date$();`symbol$())};
.ut.match["called with the HDB root, no idbDir and the TP's date; once per process"; {reset[]; .rdb.i.migrated::0b; .rdb.tpDate::2026.01.20; .rdb.i.migrate[]; .rdb.i.migrate[]; (MIG; .rdb.i.migrated)}; (enlist (eroot; `; 2026.01.20); 1b)];
.ut.match["not under -noPersist, not before the TP's date is known, not by an RDB whose role owns nothing"; {MIG::(); .rdb.i.migrated::0b; NO_PERSIST::1b; .rdb.i.migrate[]; NO_PERSIST::0b; .rdb.tpDate::0Nd; .rdb.i.migrate[]; .rdb.tpDate::2026.01.20; OWNED::`symbol$(); .rdb.i.migrate[]; OWNED::`trade`quote; (count MIG; .rdb.i.migrated)}; (0; 0b)];
.ut.match["a failure is an error and is retried at the next connect"; {.part.migrate:{[r;i;d] '"read-only file system"}; .rdb.i.migrate[]; a:(.rdb.i.migrated; logged "HDB migration"); .part.migrate:{[r;i;d] MIG,:enlist (r;i;d); `done}; .rdb.i.migrate[]; (a; .rdb.i.migrated; count MIG)}; ((0b; 1b); 1b; 1)];
.part.migrate:PM;

.ut.feature "the connect handshake: six elements, the sixth from the TP's extension";
// the handshake runs ON the TP; here its .u names are stubbed in this process (.z.w is 0i)
.u.t:`trade`quote; .u.i:7; .u.L:`:tplog; .u.d:2026.01.21;
.u.RDB_CONNECTIONS:([handle:enlist 0i] leader:enlist 0b);
REG:(); .u.regRDB:{[pn;spec] REG,:enlist (pn;spec)}; .u.sub:{[t;s] (t; `schema)};
SPEC:`role`priority`leader!(`follower; 100j; 0b);
.ut.match["a TP without .u.subInfo (a core TP): six elements, the sixth is ()"; {r:.rdb.i.handshake["RDB_0"; SPEC]; (count r; r 0; r 1; r 2; r 3; r 5; REG)}; (6; ((`trade;`schema);(`quote;`schema)); (7; `:tplog); 0b; 2026.01.21; (); enlist ("RDB_0"; SPEC))];
.u.subInfo:{[pn;spec] `date`idx`flushed`pending`closed`saver!(.u.d; .u.i; 5; `long$(); enlist 2026.01.20; 1b)};
.ut.match["a TP whose extension defines .u.subInfo[procName;spec]: its answer is the sixth element"; {r:.rdb.i.handshake["RDB_0"; SPEC]; (count r; r 5)}; (6; `date`idx`flushed`pending`closed`saver!(2026.01.21; 7; 5; `long$(); enlist 2026.01.20; 1b))];
SEEN:(); .u.rep:{[x;y] SEEN,:enlist (.rdb.tpInfo; .rdb.tpDate; y); .rdb.replayOk::1b;};
.ut.match[".rdb.i.onHandshake stores it as .rdb.tpInfo BEFORE the replay runs (an extension's .u.rep reads it there), with the TP's date"; {reset[]; .rdb.tpInfo::(); .rdb.i.migrated::1b; r:.rdb.i.handshake["RDB_0"; SPEC]; SEEN::(); .rdb.i.onHandshake r; (SEEN; .rdb.tpInfo~r 5; .rdb.tpDate)}; (enlist (`date`idx`flushed`pending`closed`saver!(2026.01.21; 7; 5; `long$(); enlist 2026.01.20; 1b); 2026.01.21; (7; `:tplog)); 1b; 2026.01.21)];
.ut.match["a five-element result (a TP running an older handshake) leaves .rdb.tpInfo ()"; {reset[]; .rdb.tpInfo::`stale; .rdb.i.migrated::1b; .rdb.i.onHandshake 5#.rdb.i.handshake["RDB_0"; SPEC]; .rdb.tpInfo}; ()];
.ut.match["the after-replay hooks still run, after the replay"; {reset[]; .rdb.i.migrated::1b; ORDER::(); .u.rep:{[x;y] ORDER,:`rep; .rdb.replayOk::1b;}; .rdb.hooks.afterReplay[`t]:{[] ORDER,:`hook}; .rdb.i.onHandshake .rdb.i.handshake["RDB_0"; SPEC]; .rdb.hooks.afterReplay::()!(); ORDER}; `rep`hook];
.ut.true["rdb.q sends that handshake function to the TP and applies its result"; {any read0[hsym `$home,"/core/src/rdb.q"] like "*r:h (.rdb.i.handshake; .ra.procName; *"}];
