// components/intraday-writedown/tests/unit/writedown-test.q — the writedown data path without
// a stack: rdb-chained.q (watermark read, shed, EOD clear), rdb-writedown.q (atomic watermark,
// periodic flush into int-partitions, EOD merge into a sorted `p#sym date partition, -noPersist),
// the IDB's reload of the staged int-partitions (idb.q, by definition), the TP relay
// (tp-ext.q) and the role / CLI guards. Disk I/O goes to the suite's scratch dir; the TP and
// IDB handles, the timer and the core bootstrap are stubbed.
// Run through: q tests/unit/run-unit.q -suite writedown -q
tmp:.ut.tmpdir[];
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb";
system"mkdir -p ",idbDir," ",hdbDir;
.ra.fatal:{[m] 'm};
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x}; .log.error:{[x] LOGS,:enlist x};
.catalog.persisted:{[] `trade`quote};
.rdb.hooks.afterReplay:()!();
.timer.funcs:()!();
.metrics.collectors:()!(); .metrics.g:{[nm;hlp;v] enlist `mname`mval!(nm;v)};
.tls.dial:{[h;p] `$"::",p}; .cli.host:{[n] "localhost"};
TP_H:0Ni; NO_PERSIST:0b;
src:{[f] .ut.home,"/components/intraday-writedown/src/",f};
// Persisted tables (catalog) and one that is not
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
other:([] time:`timespan$(); sym:`symbol$());
rows:{[n;t0] ([] time:t0+0D00:01*til n; sym:n#`B`A; price:`float$til n)};
loadRows:{[t;r] @[`.;t;:;r]; @[t;`sym;`g#];};

// ── rdb-chained.q ─────────────────────────────────────────────────────────
.ut.feature "rdb-chained.q guards";
.rdb.role:`writedown; CLI_ARGS:(enlist `idbDir)!enlist enlist idbDir;
.ut.err["requires -role chained"; {system"l ",src "rdb-chained.q"}; "rdb-chained.q requires -role chained (got writedown)"];
.rdb.role:`chained; CLI_ARGS:()!();
.ut.err["requires -idbDir"; {system"l ",src "rdb-chained.q"}; "rdb-chained.q requires -idbDir"];

.ut.feature "rdb-chained.q";
CLI_ARGS:(enlist `idbDir)!enlist enlist idbDir;
system"l ",src "rdb-chained.q";
.ut.false["the chained RDB is not the TP leader"; {MAIN_FLAG}];
.ut.match["the watermark file lives beside today/, not inside it"; {.rdb.watermarkFile}; hsym `$idbDir,"/.watermark"];
.ut.match["persisted tables are the catalog's that exist here"; {.rdb.persistedTables[]}; `trade`quote];
.ut.match["no watermark yet -> null timespan"; {.rdb.readWatermark[]}; 0Nn];
.ut.match["a null watermark sheds nothing"; {loadRows[`trade; rows[6; 0D09:00]]; .rdb.shedBelow 0Nn; count trade}; 6];
.ut.match["shedBelow drops the rows older than the watermark from every persisted table"; {loadRows[`quote; ([] time:0D09:00 0D09:03; sym:`A`B; bid:1 2f)]; .rdb.shedBelow 0D09:03; (exec time from trade; exec time from quote)}; (0D09:03 0D09:04 0D09:05; enlist 0D09:03)];
.ut.match["and keeps the g# attribute on sym"; {attr trade`sym}; `g];
.ut.match["a non-persisted table is left alone"; {loadRows[`other; ([] time:0D08:00 0D08:01; sym:`A`B)]; .rdb.shedBelow 0D09:04; count other}; 2];
.ut.match["shedTo (the TP push) is shedBelow"; {.rdb.shedTo 0D09:05; exec time from trade}; enlist 0D09:05];
.ut.match["applyWatermark re-reads the file (the backstop)"; {loadRows[`trade; rows[6; 0D09:00]]; .rdb.watermarkFile set 0D09:02; .rdb.applyWatermark[]; exec time from trade}; 0D09:02 0D09:03 0D09:04 0D09:05];
.ut.match["the afterReplay hook registers with the TP and sheds"; {TP_H::{[q] REG::q; `ok}; loadRows[`trade; rows[6; 0D09:00]]; .rdb.hooks.afterReplay[`shed][]; (REG; count trade)}; (".u.regShed[]"; 4)];
.ut.match["a failed TP registration is logged, not fatal"; {TP_H::{[q] '"closed"}; n:count LOGS; .rdb.hooks.afterReplay[`shed][]; TP_H::0Ni; count[LOGS]>n}; 1b];
.ut.true["the shed backstop is on the shared timer"; {`rdbShed in key .timer.funcs}];
.ut.match["EOD clears memory and keeps g#"; {loadRows[`quote; ([] time:0D09:00 0D09:03; sym:`A`B; bid:1 2f)]; .rdb.eod 2026.01.05; (count trade; count quote; attr trade`sym)}; (0; 0; `g)];
system"rm -f ",idbDir,"/.watermark";

// ── rdb-writedown.q ───────────────────────────────────────────────────────
.ut.feature "rdb-writedown.q guards";
.rdb.role:`chained;
.ut.err["requires -role writedown"; {system"l ",src "rdb-writedown.q"}; "rdb-writedown.q requires -role writedown (got chained)"];
.rdb.role:`writedown; CLI_ARGS:`idbDir`idbPort!(enlist idbDir; enlist "5999");
.ut.err["requires -flushIntvMin"; {system"l ",src "rdb-writedown.q"}; "rdb-writedown.q requires -flushIntvMin"];

.ut.feature "rdb-writedown.q configuration";
.rdb.hdbDir:hdbDir; .rdb.hdbHosts:();
CLI_ARGS:`idbDir`idbPort`flushIntvMin`hdbPort!(enlist idbDir; enlist "5999"; enlist "0"; ());
system"l ",src "rdb-writedown.q";
.ut.match["the flush interval is floored at one minute"; {.rdb.flushIntv}; 1];
CLI_ARGS[`flushIntvMin]:enlist "5";
system"l ",src "rdb-writedown.q";
.ut.match["-flushIntvMin 5"; {.rdb.flushIntv}; 5];
.ut.true["the writedown RDB is the TP leader"; {MAIN_FLAG}];
.ut.match["staging root is <idbDir>/today"; {.rdb.tmp}; hsym `$idbDir,"/today"];
.ut.match["the IDB endpoint comes from -idbPort through .tls.dial"; {.rdb.idb}; `::5999];
.ut.match["the HDB root is the sym enumeration domain"; {.rdb.hdb}; hsym `$hdbDir];
.ut.true["the flush is on the timer and the watermark hook on afterReplay"; {(`rdbFlush in key .timer.funcs) and `watermark in key .rdb.hooks.afterReplay}];
.ut.match["the metrics collector reports interval, partitions and a null watermark before any flush"; {r:.rdb.readWatermark[]; .rdb.watermarkFile set 0Nn; c:.metrics.collectors[`rdbWritedown][]; system"rm -f ",idbDir,"/.watermark"; (c`mname; c[`mval] 0 1; null c[`mval] 2)}; (`rdb_flush_interval_minutes`rdb_int_partitions`rdb_watermark_seconds; 5 0; 1b)];

.ut.feature "the watermark file";
.ut.match["setWatermark writes atomically and readWatermark reads it back"; {.rdb.setWatermark 0D09:30; (.rdb.readWatermark[]; ()~key hsym `$idbDir,"/.watermark.tmp")}; (0D09:30; 1b)];
.ut.match["a later value replaces it"; {.rdb.setWatermark 0D09:45; .rdb.readWatermark[]}; 0D09:45];
system"rm -f ",idbDir,"/.watermark";

.ut.feature ".rdb.flush";
SIG:0b; .rdb.sigIDB:{[] SIG::1b};
now:"n"$.z.p;
old1:now-0D01:00; old2:now-0D00:30; fut:now+0D01:00;
loadRows[`trade; ([] time:old1,old2,fut; sym:`B`A`B; price:1 2 3f)];
.ut.match["rows older than now - flushIntv go to int-partition 0; newer rows stay"; {.rdb.flush[]; (asc key .rdb.tmp; exec time from trade)}; (enlist `$"0"; enlist fut)];
.ut.match["the IDB was signalled"; {SIG}; 1b];
.ut.match["the watermark is the cutoff (now - 5 min, to the second)"; {w:.rdb.readWatermark[]; (w>old2) and w<fut}; 1b];
.ut.match["the int-partition holds the flushed rows, sym-enumerated against the HDB"; {sym::get hsym `$hdbDir,"/sym"; t:get hsym `$idbDir,"/today/0/trade/"; (count t; type exec sym from t; value exec sym from t)}; (2; 20h; `B`A)];
.ut.match["an empty persisted table writes nothing"; {()~key hsym `$idbDir,"/today/0/quote"}; 1b];
.ut.match["the flush is logged"; {any {$[0h=type x; (first x) like "Intraday flush complete*"; 0b]} each LOGS}; 1b];
.ut.match["a flush with nothing old enough adds no partition and leaves the watermark"; {SIG::0b; w:.rdb.readWatermark[]; .rdb.flush[]; (count key .rdb.tmp; w~.rdb.readWatermark[]; SIG)}; (1; 1b; 0b)];
.ut.match["rows older than the watermark are shed, not re-flushed (they are already on disk)"; {loadRows[`trade; ([] time:old1,old2,fut; sym:`B`A`B; price:1 2 3f)]; .rdb.flush[]; (count key .rdb.tmp; exec price from trade)}; (1; enlist 3f)];
.ut.match["a lowered watermark lets older rows flush into the next int-partition"; {.rdb.setWatermark now-0D02:00; loadRows[`trade; ([] time:old1,fut; sym:`A`B; price:9 3f)]; .rdb.flush[]; (string asc key .rdb.tmp; exec price from trade; `#value exec sym from get hsym `$idbDir,"/today/1/trade/")}; ((enlist "0";enlist "1"); enlist 3f; enlist `A)];
.ut.skip["the TP relays the watermark when connected"; "needs a real IPC handle for (neg TP_H): the relay message is checked in the tp-ext.q section, the wire path by the component e2e"];
.ut.match["applyWatermark after a replay sheds what is already on disk"; {loadRows[`trade; ([] time:old1,old2,fut; sym:`B`A`B; price:1 2 3f)]; .rdb.hooks.afterReplay[`watermark][]; exec time from trade}; enlist fut];
.ut.match["-noPersist skips the flush entirely"; {n:count key .rdb.tmp; w:.rdb.readWatermark[]; NO_PERSIST::1b; loadRows[`trade; ([] time:enlist old1; sym:enlist `A; price:enlist 1f)]; .rdb.flush[]; NO_PERSIST::0b; (n=count key .rdb.tmp; w~.rdb.readWatermark[]; count trade)}; (1b; 1b; 1)];

.ut.feature "idb.q reload of the staged int-partitions";
.ut.loadDefs["components/intraday-writedown/src/idb.q"; `.idb.get`.idb.reload];
.idb.dir:hsym `$idbDir,"/today"; .idb.tables:{[] `trade`quote};
.ut.match["get: a missing splay is ()"; {.idb.get hsym `$idbDir,"/today/0/quote/"}; ()];
.ut.match["reload loads every int-partition of every persisted table"; {r:.idb.reload[]; (r; count trade; count quote; exec price from trade)}; (`ok; 3; 0; 1 2 9f)];
.ut.match["and sets g# on sym"; {attr trade`sym}; `g];
.ut.match["a reload with an empty staging dir leaves empty tables"; {d:.idb.dir; .idb.dir:hsym `$tmp,"/nostaging"; r:.idb.reload[]; .idb.dir:d; (r; count trade)}; (`ok; 0)];

.ut.feature ".rdb.eod";
loadRows[`trade; ([] time:old1,fut; sym:`B`A; price:7 8f)];
loadRows[`quote; ([] time:enlist old1; sym:enlist `A; bid:enlist 1f)];
.ut.match["EOD merges every int-partition into the HDB date partition and clears staging"; {SIG::0b; .rdb.eod 2026.01.05; (()~key .rdb.tmp; SIG; count trade; count quote)}; (1b; 1b; 0; 0)];
.ut.match["the date partition holds every flushed row plus the final flush"; {sym::get hsym `$hdbDir,"/sym"; t:get hsym `$hdbDir,"/2026.01.05/trade/"; (count t; asc exec price from t)}; (5; `s#1 2 7 8 9f)];
.ut.match["sorted by sym with the parted attribute"; {t:get hsym `$hdbDir,"/2026.01.05/trade/"; s:value exec sym from t; (attr t`sym; s~asc s)}; (`p; 1b)];
.ut.match["quote got its own partition"; {count get hsym `$hdbDir,"/2026.01.05/quote/"}; 1];
.ut.match["the watermark is gone"; {.rdb.readWatermark[]}; 0Nn];
.ut.match["g# is restored on the emptied tables"; {attr trade`sym}; `g];
.ut.match["-noPersist EOD discards and warns"; {NO_PERSIST::1b; loadRows[`trade; ([] time:enlist old1; sym:enlist `A; price:enlist 1f)]; n:count LOGS; .rdb.eod 2026.01.06; NO_PERSIST::0b; (count trade; count[LOGS]>n; ()~key hsym `$hdbDir,"/2026.01.06")}; (0; 1b; 1b)];

// ── tp-ext.q ──────────────────────────────────────────────────────────────
.ut.feature "tp-ext.q";
.u.broadcast:{[f;args;hs] BC::(f;args;hs)}; .hooks.pc:()!();
system"l ",src "tp-ext.q";
.ut.match["no shed subscribers at start"; {.u.shedSubs}; `int$()];
.ut.match["regShed registers the caller (.z.w) once"; {.u.regShed[]; .u.regShed[]; .u.shedSubs}; enlist .z.w];
.ut.match["broadcastWatermark relays .rdb.shedTo with the cutoff to the subscribers"; {.u.broadcastWatermark 0D09:30; BC}; (`.rdb.shedTo; enlist 0D09:30; enlist .z.w)];
.ut.match["a closed handle is dropped through the .hooks.pc chain"; {.u.shedSubs:1 2 3i; .hooks.pc[`uShedSubs] 2i; .u.shedSubs}; 1 3i];
.ut.match["the metrics collector reports the subscriber count"; {(.metrics.collectors[`tpShed][])`mval}; enlist 2];
