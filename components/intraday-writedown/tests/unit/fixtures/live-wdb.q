// components/intraday-writedown/tests/unit/fixtures/live-wdb.q — the REAL src/wdb.q as a process
// for wdb-live-test.q and wdb-lease-live-test.q (a helper, never run as a suite). wdb.q is loaded as a library, as in
// wdb-test.q, but nothing between it and its peers is faked: the tickerplant and the IDB are
// reached over real connections with the file's own senders, the clock is the clock, the timer
// runs .wdb.i.tick, and the close handler is the one .wdb.main installs. Only the bootstrap
// (main.q, the schema directory, the log files) is replaced. The suite drives it over its port.
//
// q live-wdb.q -p 0W -home <repo> -out <dir> -name <w1|w2> -tpPort <p> -idbPort <p>
//    -hdbDir <dir> -idbDir <dir> -tplogDir <dir> [-hostTag <x>] [-pauseAt <fault point>] -q
//    writes <out>/<name>.port
a:.Q.opt .z.x;
home:first a`home; out:first a`out; nm:first a`name;
.ra.home:home; .ra.procName:"WDB_",nm;
.ra.fatal:{[m] LOGS,:enlist (`fatal; m); (hsym `$out,"/",nm,".fatal") 0: enlist m; exit 1};
LOGS:(); fmt:{[m] {[s;v] i:first s ss "%"; $[null i; s; (i#s),($[10h=type v; v; -11h=type v; string v; .Q.s1 v]),(i+2)_s]}/[first m; 1_m]};
lg:{[l;m] LOGS,:enlist (l; $[10h=type m; m; 0h=type m; fmt m; .Q.s1 m]);};
.log.info:lg[`info]; .log.warn:lg[`warn]; .log.error:lg[`error]; .log.debug:{[m]}; .log.fatal:lg[`fatal];
logged:{[l;pat] any (LOGS[;1] where LOGS[;0]=l) like pat};
.timer.funcs:()!(); .hooks.pc:()!();
.metrics.collectors:()!(); .metrics.g:{[n;hlp;v] enlist `mname`mval!(n;v)}; .metrics.c:.metrics.g;
.tls.dial:{[h;p] `$":",h,":",p};
setenv[`CATALOG_FILE; home,"/tests/unit/fixtures/catalog.q"];
system"l ",home,"/core/utils/catalog.q";
system"l ",home,"/components/intraday-writedown/src/catalog-ext.q";
.catalog.validate[];
system"l ",home,"/core/utils/part.q";
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
@[;`sym;`g#] each `trade`quote;
CLI_ARGS:`tpPort`hdbDir`idbDir`idbPort`tplogDir`flushIntvMin#a,enlist[`flushIntvMin]!enlist enlist "60";
.wdb.i.lib:1b;
system"l ",home,"/components/intraday-writedown/src/wdb.q";
.wdb.tables:`trade`quote;
// -hostTag <x>: this process believes it runs on another host (or in another container): what
// .part.hostTag answers, which is all the same-host checks go by (wdb-lease-live-test.q).
if[`hostTag in key a; .part.hostTag:{[x;y] x}[first a`hostTag]];
// A saver that HANGS at a fault point instead of exiting there (hung, not dead: the process is
// alive and holds its connections). When PAUSEAT names the point reached, the process writes
// <out>/<name>.paused.<n> and does nothing at all until <out>/<name>.go.<n> appears; n counts
// the pauses. -pauseAt <point> arms the first one, pauseAt[<point>] over the port a later one.
PAUSEAT:$[`pauseAt in key a; first a`pauseAt; ""]; PAUSES:0;
pauseAt:{[p] PAUSEAT::p; p};
.wdb.i.fault:{[p]
    if[(0=count PAUSEAT) or not p~PAUSEAT; :()];
    PAUSEAT::""; PAUSES+::1;
    (hsym `$out,"/",nm,".paused.",string PAUSES) 0: enlist p;
    while[()~key hsym `$out,"/",nm,".go.",string PAUSES; system"sleep 0.05"];
 };
.part.setRole `wdb;
.part.ensureSym .wdb.hdb;
.wdb.epoch:.wdb.i.saverEpoch[];
// what .wdb.main installs
.z.pc:{[h] if[h~.wdb.h; .wdb.i.onDisconnect[]]; if[h~.wdb.idbH; .wdb.idbH:0Ni];};
.z.ts:{@[.wdb.i.tick; (::); {[e] lg[`error; "tick: ",e]}];};
(hsym `$out,"/",nm,".port") 0: enlist string system"p";
system"t 200";
