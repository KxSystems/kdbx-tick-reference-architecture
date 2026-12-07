// components/intraday-writedown/tests/unit/fixtures/live-tp.q — a stand-in tickerplant for
// wdb-live-test.q (a helper, never run as a suite): the REAL src/tp-ext.q (the saver registry,
// the cut relay, the end of day) over the real core/src/u.q subscription table and the real
// core/utils/hooks.q close chain, with real connections (.z.w, hclose). What is not here is
// tick.q itself: no log (.u.l is 0, so the message index is the count kept by the extension),
// no timer publish, and `pubRows` stands for .u.upd.
//
// q live-tp.q -p 0W -home <repo> -out <dir> [-port <n>] -q     writes <out>/tp.port when it is ready
a:.Q.opt .z.x;
home:first a`home; out:first a`out;
LOGS:(); lg:{[l;m] LOGS,:enlist (l; $[10h=type m; m; .Q.s1 m]);};
.log.info:lg[`info]; .log.warn:lg[`warn]; .log.error:lg[`error]; .log.debug:{[m]};
.timer.funcs:()!();
.metrics.collectors:()!(); .metrics.g:{[nm;hlp;v] enlist `mname`mval!(nm;v)}; .metrics.c:.metrics.g;
system"l ",home,"/core/utils/hooks.q";
system"l ",home,"/core/src/u.q";
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
.u.init[];
.u.d:2026.01.06; .u.i:0; .u.j:0; .u.l:0; .u.L:`;
NO_PERSIST:0b;
system"l ",home,"/components/intraday-writedown/src/tp-ext.q";
// one published message: to every subscriber of the table, counted as the extension counts them
pubRows:{[t;x] .u.pub[t;x]; .u.wdb.n+:1; .u.wdb.m:.u.wdb.n; {neg[x][]} each .u.w[t;;0];};
// the end of day as tick.q runs it: the extension's .u.end, then the date moves on
endOfDay:{[] .u.end .u.d; .u.d+:1;};
.z.ps:{value x};
// -port <n>: listen there instead of the port the system picked (a RESTARTED tickerplant comes
// back on the port its savers dial: wdb-lease-live-test.q)
if[`port in key a; system"p ",first a`port];
(hsym `$out,"/tp.port") 0: enlist string system"p";
