// components/intraday-writedown/tests/unit/eod-fill-test.q — the writedown EOD merge
// (rdb-writedown.q) against an HDB root another writer already wrote to: after .rdb.eod every
// date partition carries every catalog-partitioned table (the merge skips a table with no rows
// today; a foreign date holds a table the merge never writes), so the mounted root queries every
// table on every date — the B1 "./<date>/<table>. OS reports: No such file" case for the merge
// path. Also the flush timer entry's rate limit (one flush per interval however fast the timer
// ticks while the TP is unreachable). The core bootstrap, TP, IDB and HDB handles are stubbed;
// .rdb.fillPartitions comes from core/src/rdb.q through .ut.loadDefs.
// Run through: q tests/unit/run-unit.q -suite eod-fill -q
tmp:.ut.tmpdir[];
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb"; root:hsym `$hdbDir;
system"mkdir -p ",idbDir," ",hdbDir;
.ra.fatal:{[m] 'm};
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x}; .log.error:{[x] LOGS,:enlist x}; .log.debug:{[x] LOGS,:enlist x};
msg:{[x] $[10h=type x; x; 0h=type x; first x; ""]};
logged:{[pat] any .ut.like[;pat] each msg each LOGS};        / .ut.like: `like` rejects a*b*c
.catalog.persisted:{[] `trade`quote};
.catalog.partitioned:`trade`quote`news;
.rdb.hooks.afterReplay:()!();
.timer.funcs:()!();
.metrics.collectors:()!(); .metrics.g:{[nm;hlp;v] enlist `mname`mval!(nm;v)};
.tls.dial:{[h;p] `$"::",p}; .cli.host:{[n] "localhost"};
TP_H:0Ni; NO_PERSIST:0b;
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
news:([] time:`timespan$(); sym:`symbol$(); headline:());
loadRows:{[t;r] @[`.;t;:;r]; @[t;`sym;`g#];};
.ut.loadDefs["core/src/rdb.q"; `.rdb.fillPartitions];
.rdb.role:`writedown; .rdb.hdbDir:hdbDir; .rdb.hdbHosts:();
CLI_ARGS:`idbDir`idbPort`flushIntvMin`hdbPort!(enlist idbDir; enlist "5999"; enlist "5"; ());
system"l ",.ut.home,"/components/intraday-writedown/src/rdb-writedown.q";
SIG:0b; .rdb.sigIDB:{[] SIG::1b};

// Another writer (a document-ingest date) holds only `news on 2026.01.02; `quote has no rows today
(` sv root,`2026.01.02,`news,`) set .Q.en[root] ([] time:enlist 0D08:00; sym:enlist `X; headline:enlist "hello");
loadRows[`trade; ([] time:0D09:00 0D09:01; sym:`B`A; price:1 2f)];

.ut.feature ".rdb.eod fills the partitions it leaves incomplete";
LOGS:();
.ut.match["EOD merges trade into today's partition, signals the IDB and clears memory"; {.rdb.eod 2026.01.05; (count get ` sv root,`2026.01.05,`trade,`; SIG; count trade)}; (2; 1b; 0)];
.ut.match["quote had no rows today: no dir of its own, and none invented (no date holds it)"; {(()~key ` sv root,`2026.01.05,`quote; ()~key ` sv root,`2026.01.02,`quote)}; (1b; 1b)];
.ut.match["today's partition got an empty news stub (another writer's table)"; {count get ` sv root,`2026.01.05,`news,`}; 0];
.ut.match["the foreign date got an empty trade stub"; {count get ` sv root,`2026.01.02,`trade,`}; 0];
.ut.match["the foreign writer's rows are untouched"; {count get ` sv root,`2026.01.02,`news,`}; 1];
.ut.match["the fill is logged with its counts (the stubbed logger keeps the format tuple)"; {l:first LOGS where (msg each LOGS) like "fillPartitions: wrote*"; (l 1; l 2)}; (2; 2)];
.ut.match["the fill runs before the HDB reload signal"; {w:where (msg each LOGS) like "fillPartitions: wrote*"; e:where (msg each LOGS) like "EOD complete*"; (first w)<first e}; 1b];
.ut.match["a later day with quote rows writes quote and back-fills the earlier dates with stubs"; {loadRows[`quote; ([] time:enlist 0D09:00; sym:enlist `A; bid:enlist 1f)]; .rdb.eod 2026.01.06; (count get ` sv root,`2026.01.06,`quote,`; count get ` sv root,`2026.01.05,`quote,`; count get ` sv root,`2026.01.02,`quote,`)}; (1; 0; 0)];
.ut.match["-noPersist EOD writes nothing and fills nothing"; {NO_PERSIST::1b; loadRows[`trade; ([] time:enlist 0D09:00; sym:enlist `A; price:enlist 1f)]; .rdb.eod 2026.01.07; NO_PERSIST::0b; ()~key ` sv root,`2026.01.07}; 1b];

.ut.feature "the mounted root queries every table on every date";
system"l ",hdbDir;
.ut.match["counts across all dates"; {(count trade; count quote; count news)}; (2; 1; 1)];
.ut.match["a query touching a stub date works"; {(count select from news where date=2026.01.05; count select from trade where date=2026.01.02)}; (0; 0)];
.ut.match["every partitioned table is in the HDB's table list"; {asc .Q.pt}; `news`quote`trade];

.ut.feature "the flush timer entry rate-limits itself to one flush per interval";
.ut.true["due when nothing has flushed yet"; {.rdb.lastFlushTick:0Np; .rdb.i.flushDue .z.p}];
.ut.false["not due 2 s after a flush (the fast TP-reconnect cadence)"; {.rdb.lastFlushTick:.z.p; .rdb.i.flushDue .z.p+0D00:00:02}];
.ut.false["not due half-way through the interval"; {.rdb.lastFlushTick:.z.p; .rdb.i.flushDue .z.p+0D00:02:30}];
.ut.true["due one interval later, allowing 1 s of tick jitter"; {.rdb.lastFlushTick:.z.p; .rdb.i.flushDue .z.p+(.rdb.flushIntv*0D00:01)-0D00:00:00.5}];
.ut.match["the timer entry calls .rdb.flush once however many ticks arrive within the interval"; {FL::0; .rdb.flush:{[] FL::FL+1}; .rdb.lastFlushTick:0Np; .timer.funcs[`rdbFlush][]; .timer.funcs[`rdbFlush][]; .timer.funcs[`rdbFlush][]; FL}; 1];
.ut.match["and again once the interval has passed"; {.rdb.lastFlushTick:.z.p-0D00:06; .timer.funcs[`rdbFlush][]; FL}; 2];
system"t 0";
