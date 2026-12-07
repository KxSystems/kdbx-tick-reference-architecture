// tests/unit/wdb-rdb-query-test.q — components/intraday-writedown/src/rdb-query.q, the RDB
// extension of the QUERY roles under the standalone saver (WDB): what the file requires at load
// (-role query|follower, -idbDir, -idbPort; a pinned end-of-day priority is fatal), the refusing
// .rdb.eod, cuts and sheds by MESSAGE INDEX (.rdb.cut / .rdb.shedTo), the counting replay that
// keeps flushed messages out of memory and records pending cuts (.u.rep wrapped; the flush point
// from the TP or from the staging names; the desync state), the capped end-of-day hold
// (.rdb.q.capHold over the core's .rdb.eodHold), the release of held days the WDB has closed,
// and telling the IDB the day (D6).
//
// No stack: core/utils/main.q is loaded, the rdb.q definitions the extension builds on are
// loaded alone with .ut.loadDefs (the real .u.rep, the real hold and end of day), the catalog's
// persisted list is stubbed, and the extension is loaded on top. .rdb.q.idbSend records what
// would go to the IDB (every message to it is asynchronous: N1); replays read a real tickerplant log written in the scratch directory.
// This suite lives in tests/unit/ (not under the component) because the component's tests
// directory belongs to the WDB process's own suites.
// Run through: q tests/unit/run-unit.q -suite wdb-rdb-query -q
home:.ut.home;
system"l ",home,"/core/utils/main.q";
tmp:.ut.tmpdir[];
LOGS:(); ERRS:();
fmt:{[m] if[10h=type m; :m]; {[s;v] i:first s ss "%"; $[null i; s; (i#s),(.ut.i.str v),(i+2)_s]}/[first m; 1_m]};
.log.info:{[m] LOGS,:enlist fmt m}; .log.warn:.log.info; .log.debug:{[m]};
.log.error:{[m] LOGS,:enlist fmt m; ERRS,:enlist fmt m};
logged:{[s] any 0<count each LOGS ss\: s};
erred:{[s] any 0<count each ERRS ss\: s};
nerred:{[s] `long$sum 0b,0<count each ERRS ss\: s};
FATAL:(); .ra.fatal:{[m] FATAL,:enlist m; '"fatal: ",m};
.ra.procName:"RDB";
system"mkdir -p ",tmp,"/idb ",tmp,"/hdb";
ARGS:`hdbPort`idbDir`idbPort!(enlist "5012"; enlist tmp,"/idb"; enlist "5015");
.rdb.role:`query; CLI_ARGS:ARGS;
.rdb.hdbHosts:enlist "localhost"; .rdb.hdbDir:tmp,"/hdb";
.timer.funcs:()!();
TP_H:0Ni; NO_PERSIST:0b; MAIN_FLAG:1b;                              / the extension must clear MAIN_FLAG
setenv[`RDB_EOD_PRIORITY; ""]; setenv[`RDB_EOD_PRIORITY_RDB; ""]; setenv[`RDB_EOD_ACK_TIMEOUT_MS; ""]; setenv[`RDB_EOD_HOLD_MAX_MB; ""];
defs:`.rdb.i.priorityPinned`.rdb.eodPriority`.rdb.tpDate`.rdb.replayOk`.rdb.eodAckTimeoutMs`upd,
    `.rdb.i.tpSend`.rdb.i.tpCaps`.rdb.i.gTables`.rdb.eodClear`.rdb.hooks.eod`.rdb.hooks.afterReplay`.rdb.tpInfo,
    `.rdb.held`.rdb.heldSince`.rdb.eodHold`.rdb.eodConfirmed`.u.eodConfirmed`.rdb.eodFailed`.rdb.i.runEod`.rdb.i.saveHeld,
    `.rdb.i.pendingAck`.rdb.i.ack`.rdb.i.resendAck`.rdb.eodPast`.rdb.i.runPast`.rdb.i.endOfDay`.u.end`.u.endAs`.u.rep;
.ut.loadDefs["core/src/rdb.q"; defs];
CORE_REP:.u.rep; CORE_HOLD:.rdb.eodHold;
.catalog.streaming:`trade`quote`ref; .catalog.persisted:{[] `trade`quote};
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
ref:([] time:`timespan$(); sym:`symbol$(); v:`long$());            / streaming, not persisted: never shed, but its messages count
@[;`sym;`g#] each `trade`quote`ref;
EXT:home,"/components/intraday-writedown/src/rdb-query.q";
system"l ",EXT;
REALSEND:.rdb.q.idbSend;                                              / the file's own sender, for the N1 checks below
PERIODFN:(.rdb.q.i.period; .rdb.q.i.setPeriod);                       / the file's own timer seams, as loaded
IDB:(); .rdb.q.idbSend:{[msg] if[IDBDOWN; '"conn refused"]; IDB,:enlist msg;}; IDBDOWN:0b;
// the loads asked of the IDB: (`.idb.loadAckTo; `.rdb.idbAck; date; index; id), always asynchronous
loads:{[] IDB where `.idb.loadAckTo~/:first each IDB};
NOWQ:2026.01.05D09:00:00.000000000; .rdb.q.now:{[] NOWQ};
// the process's one timer period (\t), which the extension lowers while the IDB owes it something (.rdb.q.i.pace): kept here, never set for real
PERIOD:60000; .rdb.q.i.period:{[] PERIOD}; .rdb.q.i.setPeriod:{[ms] PERIOD::ms;};
tr:{[n;t0] ([] time:t0+0D00:01*til n; sym:n#`B`A; price:`float$til n)};
qr:{[n;t0] ([] time:t0+0D00:01*til n; sym:n#`A; bid:`float$til n)};
rr:{[n] ([] time:n#0D; sym:n#`R; v:til n)};
schemas:{[] ((`trade; @[0#trade;`sym;`g#]); (`quote; @[0#quote;`sym;`g#]); (`ref; @[0#ref;`sym;`g#]))};
reset:{[]
    @[`.;;0#] each `trade`quote`ref; @[;`sym;`g#] each `trade`quote`ref;
    .rdb.tpDate::2026.01.05; .rdb.tpInfo::(); .rdb.held::(`date$())!(); .rdb.heldSince::(`date$())!`timestamp$();
    .rdb.q.shed:0; .rdb.q.cuts:(`long$())!(); .rdb.q.desync:0b; .rdb.q.unknown:0; .rdb.q.holdShed:0;
    NO_PERSIST::0b; MAIN_FLAG::0b; LOGS::(); ERRS::(); IDB::(); IDBDOWN::0b;
    .rdb.q.idbWait:(); .rdb.q.idbStale:0b; .rdb.q.idbTried:0Np; .rdb.q.idbFailed:0Np; .rdb.q.idbLate:0; .rdb.q.idbH:0Ni;
    PERIOD::60000; .rdb.q.i.paceBase:0N; .rdb.i.tpTimerSaved:0N;
 };
info:{[fl;pend;closed] `date`idx`flushed`pending`closed`saver!(2026.01.05; 0N; fl; `long$pend; `date$closed; 1b)};
// a tickerplant log of six messages: indices 0..5
MSGS:((`trade; tr[2; 0D09:00]); (`quote; qr[1; 0D09:01]); (`ref; rr 1); (`trade; tr[1; 0D09:03]); (`quote; qr[2; 0D09:04]); (`trade; tr[3; 0D09:05]));
LOGF:hsym `$tmp,"/tpLog2026.01.05";
LOGF set (); {h:hopen LOGF; {[h;m] h enlist (`upd; m 0; m 1)}[h] each x; hclose h} MSGS;
replay:{[n] .u.rep[schemas[]; (n; LOGF)]; system"cd ",home;};
stage:{[d;names] system"mkdir -p ",(" " sv {[d;n] tmp,"/idb/stage/",string[d],"/",n}[d] each names);};

.ut.feature "what the extension requires, and what it makes of the RDB";
.ut.match["loaded under -role query with -idbDir and -idbPort: MAIN_FLAG is 0b and the end-of-day priority null"; {(MAIN_FLAG; .rdb.eodPriority; count FATAL)}; (0b; 0Nj; 0)];
.ut.true["the replay, the hold and the hooks are wrapped, the core ones kept"; {(.rdb.q.repCore~CORE_REP) and (.rdb.q.holdCore~CORE_HOLD) and (not .u.rep~CORE_REP) and (not .rdb.eodHold~CORE_HOLD) and (`query in key .rdb.hooks.afterReplay) and (`query in key .rdb.hooks.eod) and `rdbQuery in key .metrics.collectors}];
.ut.true["the time-watermark shed of the chained RDB is gone"; {not any `readWatermark`shedBelow`applyWatermark`watermarkFile`stampFile in key `.rdb}];
ldExt:{[role;args;pinned] .rdb.role::role; CLI_ARGS::args; .rdb.i.priorityPinned::pinned; r:@[{system"l ",x; `ok}; EXT; {x}]; .rdb.role::`query; CLI_ARGS::ARGS; .rdb.i.priorityPinned::0b; r};
.ut.match["-role follower (a query-scaling replica) loads too"; {ldExt[`follower; ARGS; 0b]}; `ok];
.ut.true["any other role is fatal"; {(ldExt[`leader; ARGS; 0b]) like "fatal: rdb-query.q requires -role query or -role follower (got leader)"}];
.ut.true["-idbDir missing is fatal"; {(ldExt[`query; `idbDir _ ARGS; 0b]) like "fatal: rdb-query.q requires -idbDir"}];
.ut.true["-idbPort missing is fatal"; {(ldExt[`query; `idbPort _ ARGS; 0b]) like "fatal: rdb-query.q requires -idbPort"}];
.ut.true["a pinned end-of-day priority is fatal, not a warning: no RDB is ever a saver"; {(ldExt[`query; ARGS; 1b]) like "fatal: rdb-query.q: an end-of-day priority is pinned on RDB*remove the pin"}];
system"l ",EXT;                                                       / a clean load again (state reset below)
.rdb.q.idbSend:{[msg] if[IDBDOWN; '"conn refused"]; IDB,:enlist msg;};
.rdb.q.now:{[] NOWQ};
.rdb.q.i.period:{[] PERIOD}; .rdb.q.i.setPeriod:{[ms] PERIOD::ms;};
.ut.err[".rdb.eod refuses: a query RDB holds only the un-flushed tail"; {.rdb.eod 2026.01.05}; "a query RDB (role query) holds only the un-flushed tail of 2026.01.05 and never saves*"];
.ut.match["... so .u.endAs[date;1b] by mistake is END OF DAY SAVE FAILED and the rows are kept (held under the date)"; {reset[]; `trade insert tr[3; 0D09:00]; .u.endAs[2026.01.05; 1b]; (erred "END OF DAY SAVE FAILED for 2026.01.05"; .rdb.eodFailed; count .rdb.held[2026.01.05;`trade])}; (1b; 2026.01.05; 3)];
.ut.match["RDB_EOD_HOLD_MAX_MB defaults to 1024 and is read from the environment (0 is a value, not the default)"; {a:.rdb.q.holdMaxMb; f:{v:"J"$getenv`RDB_EOD_HOLD_MAX_MB; $[null v; 1024; 0|v]}; setenv[`RDB_EOD_HOLD_MAX_MB; enlist "0"]; b:f[]; setenv[`RDB_EOD_HOLD_MAX_MB; "64"]; c:f[]; setenv[`RDB_EOD_HOLD_MAX_MB; ""]; (a; b; c; .rdb.q.capBytes[])}; (1024; 0; 64; 1073741824)];

.ut.feature "a cut records what is in memory; a shed drops exactly that, from the head of each table";
.ut.match["a cut at index i records the row count of every persisted table (not of the others)"; {reset[]; `trade insert tr[3; 0D09:00]; `quote insert qr[1; 0D09:00]; `ref insert rr 2; .rdb.cut[2026.01.05; 10]; .rdb.q.cuts 10}; `trade`quote!3 1];
.ut.match["rows that arrive after the cut are not in it"; {`trade insert tr[2; 0D08:00]; `quote insert qr[4; 0D08:00]; (count trade; count quote; .rdb.q.cuts 10)}; (5; 5; `trade`quote!3 1)];
.ut.match["the shed drops the recorded counts across both tables — the rows that arrived before the cut, whatever their times (the two later rows are EARLIER in time and stay)"; {.rdb.shedTo[2026.01.05; 10]; (exec time from trade; count quote; count ref)}; (0D08:00 0D08:01; 4; 2)];
.ut.match["`g#sym is kept, the cut is forgotten, the shed point is the index"; {(attr trade`sym; attr quote`sym; count .rdb.q.cuts; .rdb.q.shed)}; (`g; `g; 0; 10)];
.ut.match["a cut for another date (a stale relay) records nothing"; {reset[]; `trade insert tr[3; 0D09:00]; .rdb.cut[2026.01.04; 10]; count .rdb.q.cuts}; 0];
.ut.match["a shed for another date (the closed day's, arriving after end of day) drops nothing"; {reset[]; `trade insert tr[3; 0D09:00]; .rdb.cut[2026.01.05; 10]; .rdb.shedTo[2026.01.04; 10]; (count trade; count .rdb.q.cuts; .rdb.q.shed)}; (3; 1; 0)];
.ut.match["a cut with nothing in memory sheds nothing and still moves the shed point"; {reset[]; .rdb.cut[2026.01.05; 4]; `trade insert tr[2; 0D09:00]; .rdb.shedTo[2026.01.05; 4]; (count trade; .rdb.q.shed)}; (2; 4)];

.ut.feature "several cuts";
two:{[] reset[]; `trade insert tr[3; 0D09:00]; `quote insert qr[1; 0D09:00]; .rdb.cut[2026.01.05; 10]; `trade insert tr[2; 0D10:00]; `quote insert qr[2; 0D10:00]; .rdb.cut[2026.01.05; 20]; `trade insert tr[1; 0D11:00];};
.ut.match["two cuts are both pending, each with the counts at its own point"; {two[]; (.rdb.q.cuts 10; .rdb.q.cuts 20)}; (`trade`quote!3 1; `trade`quote!5 3)];
.ut.match["the first confirmed: its rows go, and the later cut's counts are reduced by what was dropped"; {.rdb.shedTo[2026.01.05; 10]; (count trade; count quote; key .rdb.q.cuts; .rdb.q.cuts 20)}; (3; 2; enlist 20; `trade`quote!2 2)];
.ut.match["then the second: only the rows after it remain"; {.rdb.shedTo[2026.01.05; 20]; (exec time from trade; count quote; count .rdb.q.cuts; .rdb.q.shed)}; (enlist 0D11:00; 0; 0; 20)];
.ut.match["the SECOND confirmed first (the saver flushed a wider range): everything up to it goes, the first cut is forgotten"; {two[]; .rdb.shedTo[2026.01.05; 20]; (exec time from trade; count quote; count .rdb.q.cuts; .rdb.q.shed)}; (enlist 0D11:00; 0; 0; 20)];
.ut.match["... and the first cut's late confirmation drops nothing, is not counted as unknown, and does not move the shed point back"; {LOGS::(); .rdb.shedTo[2026.01.05; 10]; (count trade; .rdb.q.unknown; .rdb.q.shed; count LOGS)}; (1; 0; 20; 0)];

.ut.feature "a shed for a cut this RDB never recorded";
.ut.match["below the shed point: nothing dropped, nothing counted, silent"; {reset[]; .rdb.q.shed:50; `trade insert tr[3; 0D09:00]; .rdb.shedTo[2026.01.05; 40]; (count trade; .rdb.q.unknown; .rdb.q.shed; count LOGS)}; (3; 0; 50; 0)];
.ut.match["above the shed point (the saver's registration relay after a recovery): nothing dropped, counted, warned; the shed point stays"; {.rdb.shedTo[2026.01.05; 60]; (count trade; .rdb.q.unknown; .rdb.q.shed; logged "Shed to index 60 of 2026.01.05, but this RDB recorded no cut there (shed point 50)")}; (3; 1; 50; 1b)];
.ut.match["... the next cut this RDB knows takes those rows with it"; {.rdb.cut[2026.01.05; 70]; .rdb.shedTo[2026.01.05; 70]; (count trade; .rdb.q.shed)}; (0; 70)];

.ut.feature "the counting replay: flushed messages never enter memory, pending cuts are recorded at the right message";
.ut.match["W from the TP (the flush point), no cut pending: messages below W are skipped, every logged message counts whatever its table"; {reset[]; .rdb.tpInfo::info[3; (); ()]; replay 6; (count trade; count quote; count ref; .rdb.q.shed; count .rdb.q.cuts; .rdb.replayOk)}; (4; 2; 0; 3; 0; 1b)];
.ut.match["... the rows held are those of messages 3, 4 and 5, in arrival order"; {(exec time from trade; exec time from quote)}; (0D09:03 0D09:05 0D09:06 0D09:07; 0D09:04 0D09:05)];
.ut.match["the core upd is restored after the replay: a live message is inserted and not counted"; {n:.rdb.q.i.n; upd[`trade; tr[1; 0D12:00]]; (count trade; .rdb.q.i.n=n)}; (5; 1b)];
.ut.match["W=0 (nothing flushed): the whole log is held"; {reset[]; .rdb.tpInfo::info[0; (); ()]; replay 6; (count trade; count quote; count ref; .rdb.q.shed)}; (6; 3; 1; 0)];
.ut.match["a pending cut at index 5 is recorded after message 4: what messages W..4 put in memory"; {reset[]; .rdb.tpInfo::info[3; 5; ()]; replay 6; (.rdb.q.cuts 5; count trade; count quote)}; (`trade`quote!1 2; 4; 2)];
.ut.match["... its confirmation then drops exactly those rows"; {.rdb.shedTo[2026.01.05; 5]; (exec time from trade; count quote; .rdb.q.shed)}; (0D09:05 0D09:06 0D09:07; 0; 5)];
.ut.match["two pending cuts, one of them at the very end of the log (the stream is exactly there)"; {reset[]; .rdb.tpInfo::info[1; 4 6; ()]; replay 6; (.rdb.q.cuts 4; .rdb.q.cuts 6)}; (`trade`quote!1 1; `trade`quote!4 3)];
.ut.match["a pending cut at W itself is recorded with nothing in memory"; {reset[]; .rdb.tpInfo::info[3; 3; ()]; replay 6; .rdb.q.cuts 3}; `trade`quote!0 0];
.ut.match["a reconnect starts again: the earlier cuts are forgotten, the tables refilled from W"; {.rdb.q.cuts[99]:`trade`quote!9 9; .rdb.tpInfo::info[5; (); ()]; replay 6; (count trade; key .rdb.q.cuts; .rdb.q.shed)}; (3; `long$(); 5)];
.ut.match["W equal to the log's count: nothing is held, not a desync"; {reset[]; .rdb.tpInfo::info[6; (); ()]; replay 6; (count trade; count quote; .rdb.q.shed; .rdb.q.desync)}; (0; 0; 6; 0b)];
.ut.match["a TP without .u.subInfo (.rdb.tpInfo is ()) and no staging: nothing is skipped"; {reset[]; .rdb.tpInfo::(); .rdb.tpDate::2026.01.09; replay 6; .rdb.tpDate::2026.01.05; (count trade; .rdb.q.shed)}; (6; 0)];
.ut.match["an unreadable log: the core replay warns and is not ok; the wrapper restores upd and records nothing"; {reset[]; .rdb.tpInfo::info[0; (); ()]; .u.rep[schemas[]; (3; hsym `$tmp,"/nolog")]; system"cd ",home; upd[`trade; tr[1; 0D12:00]]; (.rdb.replayOk; count trade; logged "tplog replay skipped")}; (0b; 1; 1b)];

.ut.feature "the flush point from the staging names when the TP has forgotten it";
stage[2026.01.05; ("0000000000_0_2"; "0000000001_2_4"; "notapartition"; "0000000002_x_9"; "wip")];
.ut.match["W is the largest <hi> among <seq>_<lo>_<hi>[_end] under <idbDir>/stage/<date>/; names that do not parse are ignored"; {.rdb.q.stageW 2026.01.05}; 4];
.ut.match["a date with no staging, and a null date, read 0"; {(.rdb.q.stageW 2026.01.09; .rdb.q.stageW 0Nd)}; 0 0];
.ut.match["with 12 partitions the highest <hi> wins, not the last name (numeric, never by symbol order)"; {stage[2026.01.06; {("0" sv 2#enlist ""),(-10#"000000000",string x),"_",string[10*x],"_",string 10*x+1} each til 12]; .rdb.q.stageW 2026.01.06}; 120];
.ut.match["an _end partition counts"; {stage[2026.01.07; ("0000000000_0_7"; "0000000001_7_9_end")]; .rdb.q.stageW 2026.01.07}; 9];
.ut.match["the TP reports no flush point (it restarted): the replay takes W from the names, so the day is not counted twice"; {reset[]; .rdb.tpInfo::info[0N; (); ()]; replay 6; (count trade; count quote; .rdb.q.shed)}; (3; 2; 4)];
// S2-4: this assertion used to read "the TP's flush point wins when it has one" (shed point 1 with partitions up to 4 on disk). That held the rows of a partition the idb tier already serves: the larger of the two is the flush point
.ut.match["the TP's flush point is BEHIND the names (the WDB committed a partition and died before reporting it): the names win, the rows already on the idb tier are not held"; {reset[]; .rdb.tpInfo::info[1; (); ()]; replay 6; (count trade; count quote; .rdb.q.shed)}; (3; 2; 4)];
.ut.match["... and the shed the TP relays for that index when the WDB registers again is silent: nothing dropped, not an unknown cut"; {.rdb.shedTo[2026.01.05; 4]; (count trade; count quote; .rdb.q.unknown; .rdb.q.shed; logged "recorded no cut there")}; (3; 2; 0; 4; 0b)];
// (N1: the load was a synchronous call, (`.idb.load; d; i) through .rdb.q.idbSync; it is now asynchronous with a confirmation, see the N1 feature below)
.ut.match["after such a replay the IDB is told to load the partitions below the flush point, after the date, with a token for its confirmation: rows this RDB did not take are on the idb tier even if the WDB died before loading them there"; {reset[]; .rdb.tpInfo::info[1; (); ()]; replay 6; .rdb.hooks.afterReplay[`query][]; id:.rdb.q.idbSeq; (IDB~((`.idb.setDate; 2026.01.05); (`.idb.loadAckTo; `.rdb.idbAck; 2026.01.05; 4; id)); id>0; (.rdb.q.idbWait`id`date`idx)~(id; 2026.01.05; 4))}; 111b];
.ut.match["nothing flushed (shed point 0), or a desync: the IDB is not asked to load"; {reset[]; .rdb.tpDate::2026.01.09; .rdb.tpInfo::(); replay 6; .rdb.hooks.afterReplay[`query][]; a:loads[]; .rdb.tpDate::2026.01.05; reset[]; .rdb.tpInfo::info[9; (); ()]; replay 6; .rdb.hooks.afterReplay[`query][]; (a; loads[]; .rdb.q.desync)}; ((); (); 1b)];
.ut.match["an IDB that is down is a warning, not an error: it loads what is committed when it starts"; {reset[]; .rdb.tpInfo::info[1; (); ()]; replay 6; IDBDOWN::1b; .rdb.hooks.afterReplay[`query][]; IDBDOWN::0b; (logged "Could not have the IDB load the int-partitions of 2026.01.05 up to index 4"; count ERRS)}; (1b; 0)];
.ut.match["the TP's flush point is AHEAD of the names (a listing read before the rename landed): the TP wins"; {reset[]; .rdb.tpInfo::info[5; (); ()]; replay 6; (count trade; .rdb.q.shed)}; (3; 5)];

.ut.feature "desync: a flush point beyond the log's message count";
.ut.match["an error; every row is kept; the shed point is 0"; {reset[]; .rdb.tpInfo::info[9; (); ()]; replay 6; (.rdb.q.desync; count trade; count quote; .rdb.q.shed; erred "The flush point (index 9 of 2026.01.05) is beyond the tickerplant log's 6 message(s)")}; (1b; 6; 3; 0; 1b)];
.ut.match["sheds are ignored while desynchronised: nothing is hidden"; {.rdb.cut[2026.01.05; 12]; .rdb.shedTo[2026.01.05; 12]; (count trade; .rdb.q.shed)}; (6; 0)];
.ut.match["the next connect with a sane flush point clears it"; {.rdb.tpInfo::info[5; (); ()]; replay 6; (.rdb.q.desync; count trade; .rdb.q.shed)}; (0b; 3; 5)];
.ut.match["end of day clears it too"; {reset[]; .rdb.tpInfo::info[9; (); ()]; replay 6; .u.endAs[2026.01.05; 0b]; (.rdb.q.desync; .rdb.q.shed)}; (0b; 0)];

.ut.feature "-noPersist: no log, nothing replayed";
.ut.match["W is the TP's flush point; pending cuts are recorded with nothing in memory"; {reset[]; `trade insert tr[2; 0D09:00]; .rdb.tpInfo::info[40; 55; ()]; .u.rep[schemas[]; (0N; `)]; (count trade; .rdb.q.shed; .rdb.q.cuts 55; .rdb.q.desync; .rdb.replayOk)}; (0; 40; `trade`quote!0 0; 0b; 1b)];
.ut.match["with no flush point known it is 0, never read from a log count"; {reset[]; .rdb.tpDate::2026.01.09; .rdb.tpInfo::`date`idx`flushed`pending`closed`saver!(2026.01.09; 0N; 0N; `long$(); `date$(); 0b); .u.rep[schemas[]; (0N; `)]; .rdb.tpDate::2026.01.05; (.rdb.q.shed; .rdb.q.desync)}; (0; 0b)];
.ut.match["end of day under -noPersist clears the tail: nothing is held"; {reset[]; NO_PERSIST::1b; `trade insert tr[3; 0D09:00]; .u.endAs[2026.01.05; 0b]; NO_PERSIST::0b; (count trade; count .rdb.held)}; (0; 0)];

.ut.feature "end of day on a query RDB: the tail is held, the cut table emptied, the IDB told the new day";
.ut.match["(.u.endAs; d; 0b): the un-flushed tail is held under the date, the live tables emptied, the date advanced"; {reset[]; `trade insert tr[3; 0D09:00]; .rdb.cut[2026.01.05; 10]; .rdb.q.shed:4; .u.endAs[2026.01.05; 0b]; (count .rdb.held[2026.01.05;`trade]; count trade; .rdb.tpDate; MAIN_FLAG)}; (3; 0; 2026.01.06; 0b)];
.ut.match["the cut table is emptied and the shed point back to 0 for the new day"; {(count .rdb.q.cuts; .rdb.q.shed)}; (0; 0)];
.ut.match["the IDB is told the new day, once"; {IDB}; enlist (`.idb.setDate; 2026.01.06)];
.ut.match["a shed for the closed day arriving after that is dropped by its date"; {`trade insert tr[2; 0D00:01]; .rdb.shedTo[2026.01.05; 10]; (count trade; .rdb.q.shed)}; (2; 0)];
.ut.match["the TP's confirmation releases the hold"; {.u.eodConfirmed 2026.01.05; count .rdb.held}; 0];
.ut.match["an end of day for an OLDER date (run by hand) leaves the current day's cuts alone"; {reset[]; .rdb.tpDate::2026.01.07; `trade insert tr[2; 0D09:00]; .rdb.cut[2026.01.07; 10]; .rdb.q.shed:3; .u.endAs[2026.01.05; 0b]; (key .rdb.q.cuts; .rdb.q.shed; .rdb.tpDate; last IDB)}; (enlist 10; 3; 2026.01.07; (`.idb.setDate; 2026.01.07))];
.ut.match["an IDB that is down is a warning, never a failed end of day"; {reset[]; IDBDOWN::1b; `trade insert tr[3; 0D09:00]; .u.endAs[2026.01.05; 0b]; (count .rdb.held[2026.01.05;`trade]; .rdb.tpDate; logged "Could not tell the IDB the day is 2026.01.06: conn refused"; count ERRS)}; (3; 2026.01.06; 1b; 0)];
.ut.match["a null date is not sent"; {reset[]; .rdb.q.tellIdb 0Nd; count IDB}; 0];
// (N1: the sender was a one-shot connection per message; it is one kept connection, opened with a timeout, and nothing in the file calls the IDB synchronously)
.ut.true["the real sender opens -idbHost/-idbPort with a connect timeout, and no synchronous call to the IDB is left in the file"; {l:read0 hsym `$EXT;
    (any l like ".rdb.q.idbOpen:{?? hopen (.tls.dial?.rdb.q.idbHost; .rdb.q.idbPort?; .rdb.q.idbConnectMs)};") and (not `idbSync in key `.rdb.q) and (-7h=type .rdb.q.idbConnectMs) and not any l like "*idbSync:*"}];

// ── N1 ────────────────────────────────────────────────────────────────────
// .rdb.q.loadIdb was a SYNCHRONOUS call made from the afterReplay hook, i.e. inside the
// tickerplant connect handshake: an IDB that is slow (a large .idb.load) or hung after it took
// the connection held every query RDB there, and the rdb tier stopped serving. The real
// two-process checks (a slow load, a stopped IDB) are components/intraday-writedown/tests/unit/
// rdb-idb-live-test.q; here the state machine around the asynchronous load.
.ut.feature "N1: the IDB is told, never waited for — the load after a replay is asynchronous and confirmed";
flushed4:{[] reset[]; .rdb.tpInfo::info[1; (); ()]; replay 6; .rdb.hooks.afterReplay[`query][];};
.ut.match["the hook returns with the load only SENT: nothing was received from the IDB, the load waits for its confirmation with a deadline a sixth of WDB_SAVER_TIMEOUT_MS away"; {
    flushed4[]; w:.rdb.q.idbWait; (count loads[]; w`date`idx`late; w[`deadline]-NOWQ; .rdb.q.idbAckMs; .rdb.q.idbStale)}; (1; (2026.01.05; 4; 0b); 0D00:00:05; 5000; 0b)];
.ut.match["the IDB's confirmation (.rdb.idbAck, async on the kept connection) ends the wait; one for another token is ignored"; {
    id:.rdb.q.idbWait`id; .rdb.idbAck[id+7; `ok]; a:count .rdb.q.idbWait; .rdb.idbAck[id; `ok]; (a>0; .rdb.q.idbWait; .rdb.q.idbLate; count ERRS)}; (1b; (); 0; 0)];
.ut.match["an IDB that does not confirm in time (hung, or a long load) is a warning and a count, once — this RDB is not waiting, it serves on; the connection is kept, so the load happens when the IDB resumes"; {
    flushed4[]; NOWQ::NOWQ+0D00:00:04; .rdb.q.idbTick[]; a:(.rdb.q.idbLate; logged "has not confirmed the load");
    NOWQ::NOWQ+0D00:00:01; .rdb.q.idbTick[]; NOWQ::NOWQ+0D00:01; .rdb.q.idbTick[];
    (a; .rdb.q.idbLate; `long$sum 0<count each LOGS ss\: "has not confirmed the load of 2026.01.05 up to index 4 within 5000 ms"; (.rdb.q.idbWait)`late; count loads[]; .rdb.q.idbStale)}; ((0; 0b); 1; 1; 1b; 1; 0b)];
.ut.match["... and its late confirmation is taken and said"; {.rdb.idbAck[.rdb.q.idbWait`id; `ok]; (.rdb.q.idbWait; logged "The IDB has now loaded the int-partitions of 2026.01.05 up to index 4")}; ((); 1b)];
.ut.match["a confirmation that is not `ok (the IDB could not read the sym file, or is on a later day) is a warning"; {
    flushed4[]; .rdb.idbAck[.rdb.q.idbWait`id; `symStale]; (.rdb.q.idbWait; logged "The IDB answered `symStale to the load of 2026.01.05 up to index 4"; count ERRS)}; ((); 1b; 0)];
.ut.match["an IDB that cannot be reached after a replay is remembered: nothing waits, and it is told the day and the load again from the timer, once per WDB_SAVER_TIMEOUT_MS, until a send goes through"; {
    reset[]; .rdb.tpInfo::info[1; (); ()]; replay 6; IDBDOWN::1b; .rdb.hooks.afterReplay[`query][];
    a:(.rdb.q.idbStale; .rdb.q.idbWait; count IDB);
    NOWQ::NOWQ+0D00:00:29; .rdb.q.idbTick[]; b:count IDB;                         / too soon
    NOWQ::NOWQ+0D00:00:01; .rdb.q.idbTick[]; c:(count IDB; .rdb.q.idbStale);      / due, the IDB is still down
    IDBDOWN::0b; NOWQ::NOWQ+0D00:00:29; .rdb.q.idbTick[]; d:count IDB;
    NOWQ::NOWQ+0D00:00:01; .rdb.q.idbTick[];
    (a; b; c; d; IDB[;0]; .rdb.q.idbStale; .rdb.q.idbWait`date`idx; logged "The IDB was told the day (2026.01.05) and what is flushed (index 4) again")};
    ((1b; (); 0); 0; (0; 1b); 0; `.idb.setDate`.idb.loadAckTo; 0b; (2026.01.05; 4); 1b)];
.ut.match["the IDB's connection closing under a load it had not confirmed (it died): asked again when it is back, never waited for"; {
    flushed4[]; .rdb.q.idbH:42i; .hooks.pc[`rdbIdb] 7i; a:(count .rdb.q.idbWait; .rdb.q.idbH); .hooks.pc[`rdbIdb] 42i;
    (a; .rdb.q.idbWait; .rdb.q.idbH; .rdb.q.idbStale)}; ((5; 42i); (); 0Ni; 1b)];
.ut.match["an end of day stops the wait for a load of the closed day; a desync asks for no load when the IDB is told again"; {
    flushed4[]; `trade insert tr[1; 0D09:00]; .u.endAs[2026.01.05; 0b]; a:.rdb.q.idbWait;
    reset[]; .rdb.q.desync:1b; .rdb.q.shed:4; .rdb.q.idbStale:1b; .rdb.q.idbTick[]; (a; IDB; .rdb.q.idbStale)}; ((); enlist (`.idb.setDate; 2026.01.05); 0b)];
// The bounds above are kept by the TIMER, and the RDB's housekeeping period is 60 s (core/src/rdb.q): live, a load was reported late 62 s
// into a hang (bound 5 s) and an IDB that was back was told again a whole tick later (bound 30 s). The unit checks above call .rdb.q.idbTick
// by hand, which hid it. While there is something to time the extension lowers the period, and hands it back afterwards — next to the
// core's own lowering of the same timer while the tickerplant is down (the REAL .rdb.i.tpFastOn / .rdb.i.tpFastOff are loaded here; only
// their `system "t"` is pointed at PERIOD).
.ut.feature "N1: the timer comes round when the IDB's bounds are due, not at the next 60 s housekeeping tick";
.ut.loadDefs["core/src/rdb.q"; `.rdb.tpReconnectMs`.rdb.i.tpTimerSaved`.rdb.i.tpFastOn`.rdb.i.tpFastOff];
// the core's two functions with their timer period read and set through PERIOD (the same text otherwise)
coreFast:{[f] value ssr[ssr[string f; "system\"t \",string "; "PERIOD::"]; "system\"t\""; "PERIOD"]};
.rdb.i.tpFastOn:coreFast .rdb.i.tpFastOn; .rdb.i.tpFastOff:coreFast .rdb.i.tpFastOff;
TP_H:5i;                                                              / the tickerplant is connected, until a check says otherwise
.ut.match["(the core's lowering works through PERIOD here: 60000 -> TP_RECONNECT_MS -> 60000)"; {
    reset[]; .rdb.i.tpFastOn[]; a:(PERIOD; .rdb.i.tpTimerSaved); .rdb.i.tpFastOff[]; (a; PERIOD; .rdb.i.tpTimerSaved; .rdb.tpReconnectMs)}; ((2000; 60000); 60000; 0N; 2000)];
.ut.match["the pace is a second, never above the load's bound nor above the core's reconnect cadence"; {(.rdb.q.idbPaceMs; .rdb.q.idbPaceMs<=.rdb.q.idbAckMs; .rdb.q.idbPaceMs<=.rdb.tpReconnectMs)}; (1000; 1b; 1b)];
.ut.match["a load is asked after a replay: the period drops from 60 s to the pace at once, so the timer is there when the 5 s bound is due"; {
    flushed4[]; (PERIOD; .rdb.q.i.paceBase; .rdb.q.i.idbBusy[])}; (1000; 60000; 1b)];
.ut.match["... it stays there while the confirmation is awaited, and once the load is reported late there is nothing left to time: the housekeeping period is back"; {
    NOWQ::NOWQ+0D00:00:04; .rdb.q.idbTick[]; a:(PERIOD; .rdb.q.idbLate);
    NOWQ::NOWQ+0D00:00:01; .rdb.q.idbTick[]; (a; PERIOD; .rdb.q.idbLate; .rdb.q.i.paceBase; .rdb.q.i.idbBusy[])}; ((1000; 0); 60000; 1; 0N; 0b)];
.ut.match["a confirmation in time: the period is handed back at the next tick"; {
    flushed4[]; a:PERIOD; .rdb.idbAck[.rdb.q.idbWait`id; `ok]; .rdb.q.idbTick[]; (a; PERIOD; .rdb.q.idbLate)}; (1000; 60000; 0)];
.ut.match["an IDB that could not be told: the period stays at the pace for as long as it is to be told again (so the 30 s retry is due to the second), and goes back when a send went through and its load is confirmed"; {
    reset[]; .rdb.tpInfo::info[1; (); ()]; replay 6; IDBDOWN::1b; .rdb.hooks.afterReplay[`query][]; a:(PERIOD; .rdb.q.idbStale);
    NOWQ::NOWQ+0D00:00:29; .rdb.q.idbTick[]; b:PERIOD;
    IDBDOWN::0b; NOWQ::NOWQ+0D00:00:01; .rdb.q.idbTick[]; c:(PERIOD; .rdb.q.idbStale; count .rdb.q.idbWait);      / told again: a load awaits its confirmation
    .rdb.idbAck[.rdb.q.idbWait`id; `ok]; .rdb.q.idbTick[];
    (a; b; c; PERIOD; .rdb.q.i.paceBase)}; ((1000; 1b); 1000; (1000; 0b; 5); 60000; 0N)];
.ut.match["the IDB's connection closing under an unconfirmed load lowers the period again (it is to be told again)"; {
    reset[]; .rdb.q.idbH:42i; .rdb.q.idbWait:`id`date`idx`deadline`late!(1; 2026.01.05; 4; NOWQ; 1b); a:(.rdb.q.i.idbBusy[]; PERIOD);
    .hooks.pc[`rdbIdb] 42i; (a; PERIOD; .rdb.q.idbStale)}; ((0b; 60000); 1000; 1b)];
.ut.match["a period already at or below the pace is left alone, and nothing is handed back that was not lowered here"; {
    reset[]; PERIOD::200; .rdb.q.loadIdb[2026.01.05; 4]; a:(PERIOD; .rdb.q.i.paceBase); .rdb.idbAck[.rdb.q.idbWait`id; `ok]; .rdb.q.idbTick[]; (a; PERIOD)}; ((200; 0N); 200)];
.ut.match["the load after the FIRST connect, before the core has set any period (it sets 60 s after that connect, only when none is set): the pace now, the core's default when it is handed back"; {
    reset[]; PERIOD::0; .rdb.q.loadIdb[2026.01.05; 4]; a:(PERIOD; .rdb.q.i.paceBase); .rdb.idbAck[.rdb.q.idbWait`id; `ok]; .rdb.q.idbTick[]; (a; PERIOD; .rdb.q.housekeepingMs)}; ((1000; 60000); 60000; 60000)];
.ut.match["with the core: the tickerplant goes while the pace is on — the core leaves a period below its own alone; handed back, the period is the housekeeping one and the core is asked again: its reconnect cadence, which it restores itself"; {
    flushed4[]; TP_H::0Ni; .rdb.i.tpFastOn[]; a:(PERIOD; .rdb.i.tpTimerSaved);
    .rdb.idbAck[.rdb.q.idbWait`id; `ok]; .rdb.q.idbTick[]; b:(PERIOD; .rdb.i.tpTimerSaved; .rdb.q.i.paceBase);
    TP_H::5i; .rdb.i.tpFastOff[]; (a; b; PERIOD; .rdb.i.tpTimerSaved)}; ((1000; 0N); (2000; 60000; 0N); 60000; 0N)];
.ut.match["with the core: the pace starts while the core runs at its reconnect cadence — below it now; the tickerplant comes back and the core restores 60 s, and the same tick lowers it again while the load is awaited; then 60 s"; {
    reset[]; TP_H::0Ni; .rdb.i.tpFastOn[]; .rdb.q.i.idbMissed[]; a:(PERIOD; .rdb.q.i.paceBase; .rdb.i.tpTimerSaved);
    TP_H::5i; .rdb.tpInfo::info[1; (); ()]; replay 6; .rdb.hooks.afterReplay[`query][]; .rdb.i.tpFastOff[]; b:PERIOD;       / the reconnect, from the timer: connect + replay, then the core's restore
    .rdb.q.idbTick[]; c:(PERIOD; .rdb.q.i.idbBusy[]);                                                                     / ... and this extension's entry, later in the same tick
    NOWQ::NOWQ+0D00:00:30; .rdb.q.idbTick[]; .rdb.idbAck[.rdb.q.idbWait`id; `ok]; .rdb.q.idbTick[];                       / told again when due, confirmed
    (a; b; c; PERIOD; .rdb.q.i.paceBase; .rdb.i.tpTimerSaved)};
    ((1000; 60000; 60000); 60000; (1000; 1b); 60000; 0N; 0N)];
.ut.match["with the core: nothing left to time while the tickerplant is still down — the period goes to the core's reconnect cadence, not to 60 s, and the core restores 60 s on reconnect"; {
    reset[]; TP_H::0Ni; .rdb.i.tpFastOn[]; .rdb.q.loadIdb[2026.01.05; 4]; a:PERIOD; .rdb.idbAck[.rdb.q.idbWait`id; `ok]; .rdb.q.idbTick[]; b:(PERIOD; .rdb.i.tpTimerSaved);
    TP_H::5i; .rdb.i.tpFastOff[]; (a; b; PERIOD)}; (1000; (2000; 60000); 60000)];
.ut.match["the file's own two timer calls are system \"t\" and nothing else"; {string each PERIODFN}; ("{[] `long$system\"t\"}"; "{[ms] system\"t \",string ms;}")];
reset[]; TP_H:0Ni;

.ut.feature "N1: the file's own sender — one kept connection, a bounded connect, and no second wait while the IDB does not answer";
OPENS:0; OPENERR:""; SENTH:(); .rdb.q.idbOpen:{[] OPENS+::1; if[count OPENERR; 'OPENERR]; 0Ni};
.ut.match["a connect that fails (the IDB does not answer the handshake: timeout) is signalled and remembered"; {
    reset[]; OPENS::0; OPENERR::"timeout"; r:@[REALSEND; (`.idb.setDate; 2026.01.05); {x}]; (r; OPENS; .rdb.q.idbFailed~NOWQ; .rdb.q.idbH)}; ("timeout"; 1; 1b; 0Ni)];
.ut.match["for .rdb.q.idbBackoffMs after it the next message fails AT ONCE, without another connect: one replay costs one connect timeout, not one per message"; {
    NOWQ::NOWQ+0D00:00:09; r:@[REALSEND; (`.idb.loadAckTo; `.rdb.idbAck; 2026.01.05; 4; 1); {x}]; (.ut.like[r; "the IDB did not answer a connect 9000 ms ago*"]; OPENS; .rdb.q.idbBackoffMs; .rdb.q.idbConnectMs)}; (1b; 1; 10000; 2000)];
.ut.match["after it the connect is tried again"; {NOWQ::NOWQ+0D00:00:01; r:@[REALSEND; (`.idb.setDate; 2026.01.05); {x}]; (r; OPENS)}; ("timeout"; 2)];
.ut.match["tellIdb and loadIdb through the real sender against such an IDB: two warnings, one connect, the IDB marked to be told again, no error"; {
    reset[]; OPENS::0; keep:.rdb.q.idbSend; .rdb.q.idbSend:REALSEND; .rdb.q.shed:4;
    .rdb.q.tellIdb 2026.01.05; .rdb.q.loadIdb[2026.01.05; 4]; .rdb.q.idbSend:keep; OPENERR::"";
    (OPENS; .rdb.q.idbStale; .rdb.q.idbWait; logged "Could not tell the IDB the day is 2026.01.05: timeout"; logged "Could not have the IDB load the int-partitions of 2026.01.05 up to index 4"; count ERRS)}; (1; 1b; (); 1b; 1b; 0)];

.ut.feature "after every connect and replay: held days the WDB has closed are released, the IDB is told the day";
.ut.match["a date in the TP's closed list is released; one that is not stays held"; {reset[]; .rdb.tpDate::2026.01.07; .rdb.held[2026.01.05]:enlist[`trade]!enlist tr[3; 0D09:00]; .rdb.held[2026.01.06]:enlist[`trade]!enlist tr[2; 0D09:00]; .rdb.heldSince[2026.01.05 2026.01.06]:2#.z.p; .rdb.tpInfo::`date`idx`flushed`pending`closed`saver!(2026.01.07; 0; 0; `long$(); 2026.01.04 2026.01.05; 1b); .rdb.hooks.afterReplay[`query][]; (key .rdb.held; key .rdb.heldSince; IDB)}; (enlist 2026.01.06; enlist 2026.01.06; enlist (`.idb.setDate; 2026.01.07))];
.ut.match["a TP that returned nothing (.rdb.tpInfo is ()) releases nothing and the IDB is still told"; {reset[]; .rdb.held[2026.01.04]:enlist[`trade]!enlist tr[1; 0D09:00]; .rdb.heldSince[2026.01.04]:.z.p; .rdb.tpInfo::(); .rdb.hooks.afterReplay[`query][]; (key .rdb.held; IDB)}; (enlist 2026.01.04; enlist (`.idb.setDate; 2026.01.05))];

.ut.feature "the capped end-of-day hold";
sz:{[t] -22!t};
CAP:0; .rdb.q.capBytes:{[] CAP};
.ut.match["under the cap: the whole tail is held, nothing shed, no error"; {reset[]; CAP::10*sz tr[100; 0D09:00]; `trade insert tr[100; 0D09:00]; .u.endAs[2026.01.05; 0b]; (count .rdb.held[2026.01.05;`trade]; .rdb.q.holdShed; count ERRS; .rdb.q.holdBytes[]=sz tr[100; 0D09:00])}; (100; 0; 0; 1b)];
.ut.match["two days held and over the cap: the WHOLE oldest day is shed first, the newer one kept entire"; {reset[]; CAP::10+(sz tr[100; 0D09:00])+sz qr[10; 0D09:00]; `trade insert tr[100; 0D09:00]; `quote insert qr[10; 0D09:00]; .u.endAs[2026.01.05; 0b]; a:(key .rdb.held; .rdb.q.holdShed); `trade insert tr[100; 0D09:00]; .u.endAs[2026.01.06; 0b]; (a; key .rdb.held; key .rdb.heldSince; count .rdb.held[2026.01.06;`trade]; .rdb.q.holdShed)}; ((enlist 2026.01.05; 0); enlist 2026.01.06; enlist 2026.01.06; 100; 110)];
.ut.true["... loudly: an error naming the date and the rows dropped per table"; {erred["110 held row(s) of 2026.01.05 shed"] and erred["quote:10, trade:100"] and erred "RDB_EOD_HOLD_MAX_MB"}];
// the cap is strict: the proportional share floor((cap%size)*count) ignores each table's fixed serialisation overhead (it measured 53 bytes over a 1 MB cap live), so the share is reduced until what is kept measures at or below the cap
.ut.match["a single held day over the cap is trimmed from the HEAD: the newest rows of each table are kept, at most the proportional share, and what is kept is AT OR BELOW the cap"; {reset[]; t:tr[100; 0D09:00]; q:qr[40; 0D09:00]; CAP::(sz[t]+sz q) div 3; f:CAP%sz[t]+sz q; `trade insert t; `quote insert q; .u.endAs[2026.01.05; 0b]; h:.rdb.held 2026.01.05; KT::count h`trade; KQ::count h`quote; (KT within 20,floor f*100; KQ within 8,floor f*40; (h`trade)~neg[KT]#t; (h`quote)~neg[KQ]#q; .rdb.q.holdShed=140-KT+KQ; .rdb.q.holdBytes[]<=CAP; .rdb.q.holdBytes[]>CAP div 2)}; 1111111b];
.ut.true["... with one error naming the date and the rows dropped per table"; {(1=nerred "End-of-day hold over its cap") and erred "held row(s) of 2026.01.05 shed (quote:",string[40-KQ],", trade:",string[100-KT],")"}];
.ut.match["strict at every cap from the empty tables' size up: never a byte over, and rows are kept as soon as some fit"; {t:tr[100; 0D09:00]; q:qr[40; 0D09:00]; r:{[t;q;c] reset[]; CAP::c; `trade insert t; `quote insert q; .u.endAs[2026.01.05; 0b]; (.rdb.q.holdBytes[]<=c; 140-.rdb.q.holdShed)}[t;q] each (sz[0#t]+sz 0#q)+25*til 60; (all r[;0]; 0<last r[;1]; all 0<=1_deltas r[;1])}; 111b];
.ut.match["a cap below the size of the empty tables themselves cannot hold the day at all: the date is dropped, loudly"; {reset[]; t:tr[100; 0D09:00]; CAP::(sz 0#t)-1; `trade insert t; .u.endAs[2026.01.05; 0b]; (count .rdb.held; count .rdb.heldSince; .rdb.q.holdShed; .rdb.q.holdBytes[]; 1=nerred "End-of-day hold over its cap")}; (0; 0; 100; 0; 1b)];
.ut.match["a 200000-row tail under a 1 MB cap (the live case): the newest rows, at or below 1048576 bytes"; {reset[]; t:([] time:200000#0D09:00; sym:200000#`BIG1`BIG2; price:200000#1f); CAP::1048576; `trade insert t; .u.endAs[2026.01.05; 0b]; h:.rdb.held[2026.01.05;`trade]; (.rdb.q.holdBytes[]<=1048576; count[h]>41000; .rdb.q.holdShed=200000-count h; 1=nerred "End-of-day hold over its cap")}; 1111b];
.ut.match["a cap of 0 holds nothing: the tail is shed at once, loudly, and the date is not held"; {reset[]; CAP::0; `trade insert tr[5; 0D09:00]; .u.endAs[2026.01.05; 0b]; (count .rdb.held; count .rdb.heldSince; .rdb.q.holdShed; count trade; erred "the cap is 0: nothing is held")}; (0; 0; 5; 0; 1b)];
.ut.match["three days: the two oldest go, oldest first, until the rest fits"; {reset[]; CAP::(sz tr[50; 0D09:00])+10; {`trade insert tr[50; 0D09:00]; .u.endAs[x; 0b]} each 2026.01.05 2026.01.06 2026.01.07; (key .rdb.held; .rdb.q.holdShed; nerred "End-of-day hold over its cap")}; (enlist 2026.01.07; 100; 2)];
.ut.match["the same date held twice keeps the first snapshot (the core rule) and the cap is still applied"; {reset[]; CAP::1000000; `trade insert tr[3; 0D09:00]; .u.endAs[2026.01.05; 0b]; `trade insert tr[1; 0D10:00]; .u.endAs[2026.01.05; 0b]; (count .rdb.held[2026.01.05;`trade]; .rdb.q.holdShed)}; (3; 0)];
.ut.true["the cap lives in the component, not in rdb.q (a follower's hold under query-scaling alone is the failover copy of a whole day)"; {not any read0[hsym `$home,"/core/src/rdb.q"] like "*RDB_EOD_HOLD_MAX_MB*"}];

.ut.feature "the metrics";
mv:{[] m:.metrics.collectors[`rdbQuery][]; (m`mname)!m`mval};
.ut.match["hold bytes and cap, shed rows, pending cuts, shed index, unknown cuts, desync"; {reset[]; CAP::4096; `trade insert tr[3; 0D09:00]; .rdb.cut[2026.01.05; 10]; .rdb.cut[2026.01.05; 20]; .rdb.q.shed:7; .rdb.q.unknown:2; .rdb.q.holdShed:9; .rdb.q.desync:1b; m:mv[]; (key m; m`rdb_eod_hold_bytes; m`rdb_eod_hold_max_bytes; m`rdb_eod_hold_shed_rows_total; m`rdb_cut_pending; m`rdb_shed_index; m`rdb_unknown_cuts_total; m`rdb_cut_desync)}; (`rdb_eod_hold_bytes`rdb_eod_hold_max_bytes`rdb_eod_hold_shed_rows_total`rdb_cut_pending`rdb_shed_index`rdb_unknown_cuts_total`rdb_idb_load_late_total`rdb_idb_stale`rdb_cut_desync; 0; 4096; 9; 2; 7; 2; 1b)];
.ut.match["the IDB's two: loads not confirmed in time, and whether it is to be told again"; {reset[]; .rdb.q.idbLate:3; .rdb.q.idbStale:1b; m:mv[]; r:m`rdb_idb_load_late_total`rdb_idb_stale; reset[]; r}; (3; 1b)];

// ── S2-8 ──────────────────────────────────────────────────────────────────
// The WDB commits int-partitions that end where no cut was issued: one per chunk when it replays
// the day's log after a restart, and what it held when it lost the tickerplant under -noPersist.
// It reports them as flushed once the IDB has loaded them. This RDB used to ignore such a shed
// (no cut recorded there) and kept the rows until the next cut it knew: served by the rdb and
// the idb tier at once, up to FLUSH_INTV_MIN long.
.ut.feature "S2-8: a shed to an index with no cut is dropped by the row counts of the int-partitions that cover it";
PD:2026.01.12;
// an int-partition as the WDB commits it: <name>/<table>/ splays with n rows each (0 rows: no directory)
ipart:{[d;name;nt;nq;nr]
    p:tmp,"/idb/stage/",string[d],"/",name;
    system"mkdir -p ",p;
    if[nt>0; (hsym `$p,"/trade/") set ([] time:nt#0D; price:nt#0f)];
    if[nq>0; (hsym `$p,"/quote/") set ([] time:nq#0D; bid:nq#0f)];
    if[nr>0; (hsym `$p,"/ref/") set ([] time:nr#0D; v:nr#0)];
 };
wipeP:{[] system"rm -rf ",tmp,"/idb/stage/",string PD;};
// this RDB shed up to message 10 and has held everything since: 7 trade rows, 3 quote rows, 2 ref rows
held:{[] reset[]; .rdb.tpDate::PD; .rdb.q.shed:10; `trade insert tr[7; 0D09:00]; `quote insert qr[3; 0D09:00]; `ref insert rr 2;};
wipeP[]; ipart[PD; "0000000002_4_10"; 9; 9; 0]; ipart[PD; "0000000003_10_14"; 3; 1; 1]; ipart[PD; "0000000004_14_20"; 2; 0; 0];
.ut.match["the rows of the partitions that cover shed point .. i exactly: summed per persisted table, a table a partition does not hold counts 0, a table this RDB does not shed is left out"; {held[]; .rdb.q.partRows[PD; 10; 20]}; `trade`quote!5 1];
.ut.match["two replay chunks 10..14 and 14..20, reported as flushed to 20: those rows go from the head of each table, the later ones stay, in order"; {held[]; .rdb.shedTo[PD; 20]; (exec time from trade; exec time from quote; count ref)}; (0D09:05 0D09:06; 0D09:01 0D09:02; 2)];
.ut.match["... it is not an unknown cut, nothing is warned, the shed point is the index and `g#sym is kept"; {(.rdb.q.unknown; .rdb.q.shed; logged "recorded no cut there"; logged "Shed to index 20 of 2026.01.12 by the int-partitions that cover messages 10 to 19"; attr trade`sym)}; (0; 20; 0b; 1b; `g)];
.ut.match["the same shed again (a second relay) drops nothing"; {.rdb.shedTo[PD; 20]; (count trade; count quote; .rdb.q.unknown)}; (2; 2; 0)];
.ut.match["a shed to the end of the first chunk only takes the first chunk"; {held[]; .rdb.shedTo[PD; 14]; (count trade; count quote; .rdb.q.shed)}; (4; 2; 14)];
.ut.match["cuts this RDB did record: one inside the range is forgotten, a later one is reduced by what was dropped — its own confirmation then takes exactly the rest"; {
    held[]; .rdb.cut[PD; 15]; `trade insert tr[2; 0D11:00]; .rdb.cut[PD; 30]; `trade insert tr[1; 0D12:00];
    .rdb.shedTo[PD; 20]; a:(key .rdb.q.cuts; .rdb.q.cuts 30);
    .rdb.shedTo[PD; 30]; (a; exec time from trade; count quote; .rdb.q.shed)}; ((enlist 30; `trade`quote!4 2); enlist 0D12:00; 0; 30)];
.ut.match["a partition this RDB knows a cut for is still dropped by the recorded counts (the cut wins)"; {held[]; .rdb.q.cuts[20]:`trade`quote!1 0; .rdb.shedTo[PD; 20]; (count trade; count quote)}; (6; 3)];
.ut.match["under -noPersist: the partition the WDB wrote when it lost the tickerplant ([W, W+m), not a cut) is dropped the same way after the WDB reports it"; {
    wipeP[]; ipart[PD; "0000000000_0_40"; 5; 5; 0]; ipart[PD; "0000000001_40_43"; 3; 0; 0];
    reset[]; .rdb.tpDate::PD; NO_PERSIST::1b; .rdb.q.shed:40; `trade insert tr[4; 0D09:00]; .rdb.shedTo[PD; 43]; NO_PERSIST::0b;
    (exec time from trade; .rdb.q.shed; .rdb.q.unknown)}; (enlist 0D09:03; 43; 0)];
.ut.match["an _end partition closes a chain like any other; names that are not int-partitions are ignored"; {
    wipeP[]; ipart[PD; "0000000001_10_12"; 1; 0; 0]; ipart[PD; "0000000002_12_13_end"; 1; 1; 0]; ipart[PD; "junk"; 9; 9; 0]; ipart[PD; "5_10_x"; 9; 9; 0];
    held[]; .rdb.shedTo[PD; 13]; (count trade; count quote; .rdb.q.shed)}; (5; 2; 13)];

.ut.feature "S2-8: when the partitions do not cover the range exactly, nothing is dropped (never a row on neither tier)";
nochain:{[names] wipeP[]; {ipart[PD; x; 3; 1; 0]} each names; held[]; .rdb.shedTo[PD; 20]; (count trade; count quote; .rdb.q.shed; .rdb.q.unknown; logged "recorded no cut there (shed point 10) and the staged int-partitions do not cover that range")};
.ut.match["no staging at all for the date"; {nochain ()}; (7; 3; 10; 1; 1b)];
.ut.match["the first partition starts AFTER the shed point (messages 10 and 11 are in no partition)"; {nochain enlist "0000000003_12_20"}; (7; 3; 10; 1; 1b)];
.ut.match["the first partition starts BEFORE the shed point (it holds rows this RDB shed already, or never had)"; {nochain ("0000000003_8_14"; "0000000004_14_20")}; (7; 3; 10; 1; 1b)];
.ut.match["a gap between two partitions"; {nochain ("0000000003_10_14"; "0000000004_16_20")}; (7; 3; 10; 1; 1b)];
.ut.match["the partitions stop short of the index"; {nochain enlist "0000000003_10_14"}; (7; 3; 10; 1; 1b)];
.ut.match["two partitions over the same range (a second WDB wrote here)"; {nochain ("0000000003_10_20"; "0000000004_10_20")}; (7; 3; 10; 1; 1b)];
.ut.match["... those rows then go with the next cut this RDB knows, as before"; {.rdb.cut[PD; 25]; .rdb.shedTo[PD; 25]; (count trade; count quote; .rdb.q.shed)}; (0; 0; 25)];
.ut.match["an index at or below the shed point is silent whatever is staged"; {wipeP[]; ipart[PD; "0000000003_4_10"; 3; 1; 0]; held[]; .rdb.shedTo[PD; 10]; .rdb.shedTo[PD; 6]; (count trade; .rdb.q.unknown; count LOGS)}; (7; 0; 0)];
.ut.match["while desynchronised nothing is dropped, covered or not"; {wipeP[]; ipart[PD; "0000000003_10_20"; 3; 1; 0]; held[]; .rdb.q.desync:1b; .rdb.shedTo[PD; 20]; (count trade; .rdb.q.shed)}; (7; 10)];
.ut.match["a shed for another date is ignored, covered or not"; {held[]; .rdb.shedTo[PD-1; 20]; (count trade; .rdb.q.shed)}; (7; 10)];
.ut.match["a staging directory that cannot be listed is 'not covered', never an error"; {held[]; keep:.rdb.q.idbDir; .rdb.q.idbDir:tmp,"/nosuchdir"; .rdb.shedTo[PD; 20]; .rdb.q.idbDir:keep; (count trade; .rdb.q.unknown)}; (7; 1)];

.ut.feature "S2-8: without a log this RDB holds only what arrived after it subscribed, so that index is its shed point";
.ut.match["-noPersist, the TP at message 60 when this RDB subscribed, the flush point at 40: the shed point is 60 (it holds nothing of 40..59)"; {
    reset[]; .rdb.tpDate::PD; .rdb.tpInfo::`date`idx`flushed`pending`closed`saver!(PD; 60; 40; `long$(); `date$(); 1b); .u.rep[schemas[]; (0N; `)]; (.rdb.q.shed; .rdb.q.desync; count trade)}; (60; 0b; 0)];
.ut.match["... so a partition that begins below it (rows this RDB never had) is NOT dropped by its row count: the rows that arrived since stay"; {
    wipeP[]; ipart[PD; "0000000001_40_65"; 3; 1; 0]; `trade insert tr[2; 0D09:00];
    .rdb.shedTo[PD; 65]; (count trade; .rdb.q.shed; .rdb.q.unknown)}; (2; 60; 1)];
.ut.match["with a log the index of the subscription changes nothing: the replay holds everything from the flush point"; {reset[]; .rdb.tpInfo::`date`idx`flushed`pending`closed`saver!(2026.01.05; 6; 5; `long$(); `date$(); 1b); replay 6; (.rdb.q.shed; count trade)}; (5; 3)];
wipeP[];
