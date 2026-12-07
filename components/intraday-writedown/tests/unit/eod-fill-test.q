// components/intraday-writedown/tests/unit/eod-fill-test.q — the WDB's end-of-day merge
// (src/wdb.q, .wdb.mergeDay) against an HDB root another writer already wrote to: after the
// merge every date partition carries every catalog-partitioned table (the merge skips a table
// with no rows that day; a foreign date holds a table the merge never writes), so the mounted
// root queries every table on every date: the B1 "./<date>/<table>. OS reports: No such file"
// case, now through core/utils/part.q (.part.end stubs the new date before its one rename,
// .part.fill back-fills the others) instead of the former .rdb.fillPartitions. Real: the
// catalog fixture plus this component's catalog-ext.q, part.q, the disk. Faked: the TP, IDB
// and HDB calls.
// Run through: q tests/unit/run-unit.q -suite eod-fill -q
tmp:.ut.tmpdir[];
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb"; root:hsym `$hdbDir;
system"mkdir -p ",idbDir," ",hdbDir;
.ra.home:.ut.home; .ra.procName:"WDB"; .ra.fatal:{[m] 'm};
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x}; .log.error:{[x] LOGS,:enlist x}; .log.debug:{[x]};
.timer.funcs:()!(); .hooks.pc:()!(); .metrics.collectors:()!(); .metrics.g:{[nm;hlp;v] enlist `mname`mval!(nm;v)}; .metrics.c:.metrics.g;
.tls.dial:{[h;p] `$":",h,":",p};
setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/catalog.q"];
system"l ",.ut.home,"/core/utils/catalog.q";
system"l ",.ut.home,"/components/intraday-writedown/src/catalog-ext.q";
.catalog.placement[`news]:enlist `hdb; .catalog.partitioned,:`news;          / another writer's table
.catalog.validate[];
system"l ",.ut.home,"/core/utils/part.q";
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
CLI_ARGS:`tpPort`hdbDir`idbDir`idbPort`flushIntvMin`hdbPort!(enlist "1"; enlist hdbDir; enlist idbDir; enlist "2"; enlist "5"; enlist "5012");
.wdb.i.lib:1b;
system"l ",.ut.home,"/components/intraday-writedown/src/wdb.q";
.wdb.tables:`trade`quote; .wdb.i.migrated:1b;
.part.setRole `wdb; .part.ensureSym root;
.wdb.i.tpSend:{[m]}; .wdb.i.idbSend:{[m]};
.wdb.epoch:1; .wdb.i.leaseTake 1;               / ... and the saver lease, generation 1 (wdb.q: nothing is written without it)
.wdb.i.writeSaver `registered;                  / this process holds the saver role, as after a claim the TP accepted: without it nothing is committed or merged
HDB:(); .wdb.i.hdbSync:{[t;m] HDB,:enlist t; 0};
// A sealed day: one int-partition holding `data`, then merged
day:{[d;data] .wdb.commitPart[d; 0; 1; 1b; data]; .wdb.mergeDay[d; 1b; ""]};
tab:{[d;t] get ` sv root,(`$string d),t,`};

// Another writer (a document-ingest date) holds only `news on 2026.01.02; `quote has no rows today
(` sv root,`2026.01.02,`news,`) set .Q.en[root] ([] time:enlist 0D08:00; sym:enlist `X; headline:enlist "hello");

.ut.feature "the merge leaves no partition incomplete";
.ut.match["the day closes: trade is written, the HDB is told to reload"; {r:day[2026.01.05; (enlist `trade)!enlist ([] time:0D09:00 0D09:01; sym:`B`A; price:1 2f)]; (r; count tab[2026.01.05;`trade]; count HDB)}; (`closed; 2; 1)];
.ut.match["quote had no rows today: no dir of its own, and none invented (no date holds it)"; {(()~key ` sv root,`2026.01.05,`quote; ()~key ` sv root,`2026.01.02,`quote)}; (1b; 1b)];
.ut.match["today's partition came in with an empty news stub (another writer's table), marked .stub"; {(count tab[2026.01.05;`news]; .part.isStub[root;2026.01.05;`news])}; (0; 1b)];
.ut.match["the foreign date got an empty trade stub"; {(count tab[2026.01.02;`trade]; .part.isStub[root;2026.01.02;`trade])}; (0; 1b)];
.ut.match["the foreign writer's rows are untouched, and its directory carries no marker of ours"; {(count tab[2026.01.02;`news]; count .part.owner[root;2026.01.02;`news]; .part.isStub[root;2026.01.02;`news])}; (1; 0; 0b)];
.ut.match["the stubs were in place before the HDB reload signal (the closure record is written after the fill)"; {.part.complete[root;2026.01.05]}; 1b];
.ut.match["a later day with quote rows writes quote and back-fills the earlier dates with stubs"; {
    day[2026.01.06; (enlist `quote)!enlist ([] time:enlist 0D09:00; sym:enlist `A; bid:enlist 1f)];
    (count tab[2026.01.06;`quote]; count tab[2026.01.05;`quote]; count tab[2026.01.02;`quote]; count tab[2026.01.06;`trade])}; (1; 0; 0; 0)];
.ut.match["the owner's later write replaces a stub of its own table (a stub is nobody's data)"; {
    system"rm -rf '",hdbDir,"/closed$/2026.01.02'";
    r:day[2026.01.02; (enlist `trade)!enlist ([] time:enlist 0D07:00; sym:enlist `Z; price:enlist 9f)];
    (r; count tab[2026.01.02;`trade]; .part.isStub[root;2026.01.02;`trade]; (.part.owner[root;2026.01.02;`trade])`role; count tab[2026.01.02;`news])}; (`closed; 1; 0b; "wdb"; 1)];
.ut.match["a day with no rows at all writes no partition and still closes"; {r:day[2026.01.07; ()!()]; (r; ()~key ` sv root,`2026.01.07; .part.complete[root;2026.01.07])}; (`closed; 1b; 1b)];

.ut.feature "the mounted root queries every table on every date";
system"l ",hdbDir;
.ut.match["counts across all dates"; {(count trade; count quote; count news)}; (3; 1; 1)];
.ut.match["a query touching a stub date works"; {(count select from news where date=2026.01.05; count select from quote where date=2026.01.02; count select from trade where date=2026.01.06)}; (0; 0; 0)];
.ut.match["every partitioned table is in the HDB's table list"; {asc .Q.pt}; `news`quote`trade];
.ut.match["the build area and the closure records are not loaded as tables or namespaces"; {(`closed in key `; any (string tables[]) like "*stage*")}; (0b; 0b)];
