// components/intraday-writedown/tests/unit/fixtures/live-idb.q — the REAL src/idb.q as a process
// for wdb-live-test.q, wdb-lease-live-test.q and rdb-idb-live-test.q (a helper, never run as a suite): idb.q loaded as a library over the
// suite's staging and HDB directories, the real .z.ps and the real reply on the caller's
// connection. The suite stops it with SIGSTOP to make a hung (not dead) IDB.
//
// q live-idb.q -p 0W -home <repo> -out <dir> -idbDir <dir> -hdbDir <dir> -q    writes <out>/idb.port
a:.Q.opt .z.x;
home:first a`home; out:first a`out;
.ra.home:home; .ra.procName:"IDB"; .ra.fatal:{[m] 'm};
LOGS:(); lg:{[l;m] LOGS,:enlist (l; $[10h=type m; m; .Q.s1 m]);};
.log.info:lg[`info]; .log.warn:lg[`warn]; .log.error:lg[`error]; .log.debug:{[m]};
.metrics.collectors:()!(); .metrics.i.schema:([] mname:`symbol$(); mval:());
.metrics.g:{[nm;hlp;v] enlist `mname`mval!(nm;v)}; .metrics.gl:{[nm;hlp;lbl;v] enlist `mname`mval!(nm;v)};
.catalog.persisted:{[] `trade`quote};
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
@[;`sym;`g#] each `trade`quote;
CLI_ARGS:`idbDir`hdbDir#a;
.idb.i.lib:1b;
system"l ",home,"/components/intraday-writedown/src/idb.q";
// a slow load, for rdb-idb-live-test.q: with SLOW (ms) above 0 every .idb.load takes that long first
SLOW:0; .idb.i.loadCore:.idb.load;
.idb.load:{[d;lim] if[SLOW>0; system "sleep ",string SLOW%1000]; .idb.i.loadCore[d;lim]};
(hsym `$out,"/idb.port") 0: enlist string system"p";
