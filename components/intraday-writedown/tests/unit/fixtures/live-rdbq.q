// components/intraday-writedown/tests/unit/fixtures/live-rdbq.q — the REAL src/rdb-query.q as a
// process for rdb-idb-live-test.q (a helper, never run as a suite). What the extension builds on
// in core/src/rdb.q is stubbed (the role, the replay, the hold, the hook tables); everything
// between this process and the IDB is the file's own: its sender, its kept connection, its
// timer entry, its close handler (through the real core/utils/hooks.q), the clock.
//
// q live-rdbq.q -p 0W -home <repo> -out <dir> -idbDir <dir> -idbPort <p> -q     writes <out>/rdb.port
a:.Q.opt .z.x;
home:first a`home; out:first a`out;
.ra.home:home; .ra.procName:"RDB"; .ra.fatal:{[m] 'm};
LOGS:(); fmt:{[m] {[s;v] i:first s ss "%"; $[null i; s; (i#s),($[10h=type v; v; -11h=type v; string v; .Q.s1 v]),(i+2)_s]}/[first m; 1_m]};
lg:{[l;m] LOGS,:enlist (l; $[10h=type m; m; 0h=type m; fmt m; .Q.s1 m]);};
.log.info:lg[`info]; .log.warn:lg[`warn]; .log.error:lg[`error]; .log.debug:{[m]};
logged:{[l;pat] any (LOGS[;1] where LOGS[;0]=l) like pat};
.timer.funcs:()!();
system"l ",home,"/core/utils/hooks.q";
.metrics.collectors:()!(); .metrics.g:{[n;hlp;v] enlist `mname`mval!(n;v)}; .metrics.c:.metrics.g;
.tls.dial:{[h;p] `$":",h,":",p};
.cli.host:{[k] "localhost"};
.catalog.persisted:{[] `trade`quote};
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
@[;`sym;`g#] each `trade`quote;
.rdb.role:`query; .rdb.i.priorityPinned:0b; .rdb.tpDate:2026.01.06; .rdb.tpInfo:();
// the core's timer state the extension reads: the tickerplant is connected, the core is not at its reconnect cadence
TP_H:5i; .rdb.tpReconnectMs:2000; .rdb.i.tpTimerSaved:0N; .rdb.i.tpFastOn:{[]};
.rdb.held:(`date$())!(); .rdb.heldSince:(`date$())!`timestamp$();
.rdb.eodConfirmed:{[d]}; .rdb.eodHold:{[x]}; .rdb.hooks.afterReplay:()!(); .rdb.hooks.eod:()!();
.u.rep:{[x;y]};
MAIN_FLAG:1b;
CLI_ARGS:`idbDir`idbPort#a;
system"l ",home,"/components/intraday-writedown/src/rdb-query.q";
// what the core RDB does after a connect and its replay, with the flush point this RDB found
afterReplay:{[shed] .rdb.q.shed:shed; .rdb.hooks.afterReplay[`query][];};
.z.ts:{{[k] @[.timer.funcs k; (::); {[e] lg[`error; "timer: ",e]}]} each key .timer.funcs;};
.z.ps:{value x};
(hsym `$out,"/rdb.port") 0: enlist string system"p";
// The timer as core/src/rdb.q leaves it: the 60 s housekeeping period. (This was 200 ms, which hid
// that the IDB bounds — a late load after a sixth of WDB_SAVER_TIMEOUT_MS, the IDB told again
// once per WDB_SAVER_TIMEOUT_MS — were only looked at once a minute in a real RDB.) The
// extension lowers the period itself while it has something to time.
system"t 60000";
