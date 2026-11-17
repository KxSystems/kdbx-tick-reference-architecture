// components/intraday-writedown/tests/unit/writedown-test.q — the writedown data path without
// a stack: rdb-chained.q (watermark read and its staleness check, shed, EOD clear through the
// core's .rdb.eodClear, never a saver), rdb-writedown.q (end-of-day priority 0 unless pinned,
// atomic watermark, periodic flush into int-partitions only while leader, the staging date
// stamp, EOD merge into a sorted `p#sym date partition, a stale staging dir moved aside, a
// held day written from memory beside newer staging, -noPersist), the IDB's reload of the
// staged int-partitions (idb.q, by definition), the TP relay (tp-ext.q) and the role / CLI
// guards. Disk I/O goes to the suite's scratch dir; the TP and IDB handles, the timer and the
// core bootstrap are stubbed; .rdb.eodClear / .rdb.i.gTables come from core/src/rdb.q.
// Run through: q tests/unit/run-unit.q -suite writedown -q
tmp:.ut.tmpdir[];
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb";
system"mkdir -p ",idbDir," ",hdbDir;
.ra.fatal:{[m] 'm};
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x}; .log.error:{[x] LOGS,:enlist x}; .log.debug:{[x]};
// a logged tuple formatted like kx.printf would (%s / %d in order), so assertions can quote lines
fmt:{[m] {[s;v] i:first s ss "%"; $[null i; s; (i#s),($[10h=type v; v; -11h=type v; string v; .Q.s1 v]),(i+2)_s]}/[first m; 1_m]};
msg:{[x] $[10h=type x; x; 0h=type x; fmt x; ""]};
.catalog.persisted:{[] `trade`quote};
.rdb.hooks.afterReplay:()!();
.timer.funcs:()!();
.metrics.collectors:()!(); .metrics.g:{[nm;hlp;v] enlist `mname`mval!(nm;v)};
.tls.dial:{[h;p] `$"::",p}; .cli.host:{[n] "localhost"};
TP_H:0Ni; NO_PERSIST:0b;
.ut.loadDefs["core/src/rdb.q"; `.rdb.i.gTables`.rdb.eodClear];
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
.ut.err["requires -role chained or follower (the writedown role is refused)"; {system"l ",src "rdb-chained.q"}; "rdb-chained.q requires -role chained or -role follower (got writedown)"];
.rdb.role:`leader;
.ut.err["... and the core leader role too"; {system"l ",src "rdb-chained.q"}; "rdb-chained.q requires -role chained or -role follower (got leader)"];
.rdb.role:`chained; CLI_ARGS:()!();
.ut.err["requires -idbDir"; {system"l ",src "rdb-chained.q"}; "rdb-chained.q requires -idbDir"];

.ut.feature "rdb-chained.q on a query-scaling replica (-role follower): sheds, never a saver";
.rdb.role:`follower; .rdb.i.priorityPinned:0b; .rdb.eodPriority:100j; CLI_ARGS:(enlist `idbDir)!enlist enlist idbDir;
n0:count LOGS; system"l ",src "rdb-chained.q";
.ut.null["a follower that sheds registers ineligible: its role default 100 becomes null"; {.rdb.eodPriority}];
.ut.false["and asks for no leader flag"; {MAIN_FLAG}];
.ut.false["no pin, no warning"; {any (msg each n0 _ LOGS) like "End-of-day priority pinned*"}];
.ut.match["a pinned priority (RDB_EOD_PRIORITY) is kept but warned about"; {.rdb.i.priorityPinned:1b; .rdb.eodPriority:50j; n:count LOGS; system"l ",src "rdb-chained.q"; r:(.rdb.eodPriority; any (msg each n _ LOGS) like "End-of-day priority pinned at 50 on a shedding RDB*"); .rdb.i.priorityPinned:0b; r}; (50j; 1b)];
.ut.true["the shed hooks are installed for a follower as for the chained RDB"; {(`shed in key .rdb.hooks.afterReplay) and `rdbShed in key .timer.funcs}];

.ut.feature "rdb-chained.q";
.rdb.role:`chained; CLI_ARGS:(enlist `idbDir)!enlist enlist idbDir;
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
.ut.err["the leader action REFUSES: a shedding RDB holds only the tail and never saves a day (the core's .rdb.i.runEod then reports a failed save and keeps the rows)"; {loadRows[`quote; ([] time:0D09:00 0D09:03; sym:`A`B; bid:1 2f)]; .rdb.eod 2026.01.05}; "a shedding RDB (role chained) holds only the un-flushed tail of 2026.01.05 and cannot save it*"];
.ut.match["... the rows are untouched by the refusal"; {(0<count trade; count quote)}; (1b; 2)];
.ut.match["the follower action (the core's .rdb.eodClear, what .u.end runs here) clears memory and keeps g#"; {.rdb.eodClear[]; (count trade; count quote; attr trade`sym)}; (0; 0; `g)];
.ut.match["a watermark whose staging stamp is older than the TP's day is ignored (it belongs to a day this RDB must not shed)"; {.rdb.watermarkFile set 0D09:02; (hsym `$idbDir,"/.today-date") set 2026.01.04; .rdb.tpDate:2026.01.05; r:.rdb.readWatermark[]; .rdb.tpDate:2026.01.04; (r; .rdb.readWatermark[])}; (0Nn; 0D09:02)];
.ut.match["... no stamp (staging written before stamps) and no TP date both keep the watermark"; {system"rm -f ",idbDir,"/.today-date"; a:.rdb.readWatermark[]; .rdb.tpDate:0Nd; (a; .rdb.readWatermark[])}; (0D09:02; 0D09:02)];
.ut.null["the chained RDB has no end-of-day priority (a component role defaults to null: never elected)"; {.rdb.role:`chained; CLI_ARGS:(enlist `idbDir)!enlist enlist idbDir; .ra.procName:"CHAINED_RDB"; .ut.loadDefs["core/src/rdb.q"; `.rdb.i.priorityPinned`.rdb.eodPriority]; .rdb.eodPriority}];
system"rm -f ",idbDir,"/.watermark ",idbDir,"/.today-date";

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
.ut.true["the writedown RDB asks to be the TP leader"; {MAIN_FLAG}];
.ut.match["... at end-of-day priority 0 (the core default for its role is null)"; {.rdb.eodPriority}; 0j];
.ut.match["... unless the operator pinned one"; {.rdb.i.priorityPinned:1b; .rdb.eodPriority:7j; system"l ",src "rdb-writedown.q"; r:.rdb.eodPriority; .rdb.i.priorityPinned:0b; system"l ",src "rdb-writedown.q"; (r; .rdb.eodPriority)}; (7j; 0j)];
.ut.match["the staging stamp lives beside the watermark, outside today/"; {.rdb.stampFile}; hsym `$idbDir,"/.today-date"];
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
.rdb.tpDate:2026.01.05;                            / the TP's day (from the handshake): what the staging is stamped with
now:"n"$.z.P;                                      / the local time of day: the TP's clock, which the cutoff is on (never UTC .z.p / .z.n)
old1:now-0D01:00; old2:now-0D00:30; fut:now+0D01:00;
loadRows[`trade; ([] time:old1,old2,fut; sym:`B`A`B; price:1 2 3f)];
.ut.match["a non-leader does not flush (staging nobody merges): nothing written, rows kept"; {MAIN_FLAG::0b; .rdb.flush[]; MAIN_FLAG::1b; (()~key .rdb.tmp; count trade; .rdb.stagingDate[])}; (1b; 3; 0Nd)];
.ut.match["rows older than now - flushIntv go to int-partition 0; newer rows stay"; {.rdb.flush[]; (asc key .rdb.tmp; exec time from trade)}; (enlist `$"0"; enlist fut)];
.ut.match["the staging is stamped with the TP's day"; {.rdb.stagingDate[]}; 2026.01.05];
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
.ut.match["so is the staging stamp"; {.rdb.stagingDate[]}; 0Nd];
.ut.match["and the final-flush mark the merge set before staging the tail"; {()~key .rdb.finalFile}; 1b];
.ut.match["g# is restored on the emptied tables"; {attr trade`sym}; `g];
.ut.match["a staging dir of an EARLIER day (this RDB was down at that end of day) is moved aside with its watermark, loudly, and today's rows are written on fresh staging"; {loadRows[`trade; ([] time:enlist old1; sym:enlist `A; price:enlist 1f)]; .rdb.flush[]; .rdb.stampFile set 2026.01.06; .rdb.tpDate:2026.01.07; n:count LOGS; loadRows[`trade; ([] time:old1,fut; sym:`B`A; price:5 6f)]; .rdb.eod 2026.01.07;
    (asc exec price from get hsym `$hdbDir,"/2026.01.07/trade/"; count get hsym `$idbDir,"/stale-2026.01.06/today/0/trade/"; -16h=type get hsym `$idbDir,"/stale-2026.01.06/.watermark"; ()~key .rdb.tmp; .rdb.stagingDate[]; any .ut.like[;"Staging dir * is stamped 2026.01.06 but the day in hand is 2026.01.07*"] each msg each n _ LOGS)}; (`s#5 6f; 1; 1b; 1b; 0Nd; 1b)];
.ut.match["the flush itself moves a stale staging dir aside before writing"; {loadRows[`trade; ([] time:enlist old1; sym:enlist `A; price:enlist 1f)]; .rdb.flush[]; .rdb.stampFile set 2026.01.06; .rdb.tpDate:2026.01.08; loadRows[`trade; ([] time:enlist old1; sym:enlist `B; price:enlist 9f)]; .rdb.flush[]; (.rdb.stagingDate[]; exec price from get hsym `$idbDir,"/today/0/trade/"; 1=count get hsym `$idbDir,"/stale-2026.01.06/today/0/trade/")}; (2026.01.08; enlist 9f; 1b)];
.ut.match["a staging dir of a LATER day (saving a held day while already flushing the next) is left alone: the held day goes straight to its partition"; {.rdb.stampFile set 2026.01.09; .rdb.tpDate:2026.01.09; loadRows[`trade; ([] time:old1,old2; sym:`B`A; price:7 8f)]; .rdb.eod 2026.01.08; (asc exec price from get hsym `$hdbDir,"/2026.01.08/trade/"; attr (get hsym `$hdbDir,"/2026.01.08/trade/")`sym; .rdb.stagingDate[]; exec price from get hsym `$idbDir,"/today/0/trade/"; count trade; any (msg each LOGS) like "Running EOD for 2026.01.08 from memory only*")}; (`s#7 8f; `p; 2026.01.09; enlist 9f; 0; 1b)];
.ut.match["... and that newer day's own end of day merges its staging as usual"; {loadRows[`trade; ([] time:enlist old2; sym:enlist `B; price:enlist 11f)]; .rdb.eod 2026.01.09; (asc exec price from get hsym `$hdbDir,"/2026.01.09/trade/"; .rdb.stagingDate[]; ()~key .rdb.tmp)}; (`s#9 11f; 0Nd; 1b)];
.ut.match["a day that closed before this RDB connected (.rdb.eodPast): its staging still under today/ is merged into the partition, memory untouched, staging cleared"; {.rdb.tpDate:2026.01.11; loadRows[`trade; ([] time:enlist old1; sym:enlist `A; price:enlist 20f)]; .rdb.flush[]; .rdb.stampFile set 2026.01.10; .rdb.tpDate:2026.01.11; loadRows[`trade; ([] time:enlist old2; sym:enlist `B; price:enlist 21f)]; r:.rdb.eodPast 2026.01.10; (r; asc exec price from get hsym `$hdbDir,"/2026.01.10/trade/"; exec price from trade; ()~key .rdb.tmp; .rdb.stagingDate[]; any (msg each LOGS) like "Saving 2026.01.10 from its 1 staged int-partition(s)*")}; (1b; `s#enlist 20f; enlist 21f; 1b; 0Nd; 1b)];
.ut.match["... or from stale-<date>/ when a flush of the new day already moved it aside; the stash is then removed"; {loadRows[`trade; ([] time:enlist old1; sym:enlist `A; price:enlist 30f)]; .rdb.flush[]; .rdb.stampFile set 2026.01.12; .rdb.tpDate:2026.01.13; loadRows[`trade; ([] time:enlist old1; sym:enlist `B; price:enlist 31f)]; .rdb.flush[]; r:.rdb.eodPast 2026.01.12; (r; asc exec price from get hsym `$hdbDir,"/2026.01.12/trade/"; ()~key hsym `$idbDir,"/stale-2026.01.12"; exec price from get hsym `$idbDir,"/today/0/trade/"; .rdb.stagingDate[])}; (1b; `s#enlist 30f; 1b; enlist 31f; 2026.01.13)];
.ut.match["... and 0b, loudly, when nothing of that day is here (no staging, no -tplogDir)"; {n:count LOGS; r:.rdb.eodPast 2026.01.01; (r; any (msg each n _ LOGS) like "*neither staged int-partitions nor a TP log of 2026.01.01*"; any (msg each n _ LOGS) like "No TP log of 2026.01.01 under -tplogDir (not set)*")}; (0b; 1b; 1b)];

.ut.feature ".rdb.eodPast recovers the un-flushed tail of a closed day from its TP log";
// a TP log as tick.q writes it: one (`upd; table; rows) message per publish, rows as column
// vectors, as a table, or as one row of atoms
upd:{[t;x]};                                       / the core's subscriber hook, swapped out during the replay
logDir:tmp,"/tplogs"; system "mkdir -p ",logDir; setenv[`TPLOG_NAME; "tpLog"];
CLI_ARGS[`tplogDir]:enlist logDir;
writeLog:{[d;msgs] f:hsym `$logDir,"/tpLog",string d; f set (); h:hopen f; {[h;m] h enlist m}[h] each msgs; hclose h; f};
.ut.match["the closed day's log is <tplogDir>/<TPLOG_NAME><date>, ` when absent"; {(.rdb.i.tplogOf 2026.01.14; .rdb.i.tplogOf 2026.01.13)}; (`; `)];
.ut.match["staging + log: the staged int-partitions and the log rows at or after the watermark are merged; rows below it (already staged) and other tables are ignored; the live (new) day is untouched";
    {.rdb.tpDate:2026.01.14; loadRows[`trade; ([] time:enlist old1; sym:enlist `A; price:enlist 40f)]; .rdb.flush[]; w:.rdb.readWatermark[];
     writeLog[2026.01.14; ((`upd;`trade;(enlist old1; enlist `A; enlist 39f)); (`upd;`trade;(enlist now; enlist `B; enlist 42f)); (`upd;`quote;([] time:enlist fut; sym:enlist `A; bid:enlist 5f)); (`upd;`other;(enlist fut; enlist `Z)); (`upd;`trade;(fut;`C;43f)))];
     .rdb.tpDate:2026.01.15; loadRows[`trade; ([] time:enlist now; sym:enlist `B; price:enlist 41f)]; n:count LOGS;
     r:.rdb.eodPast 2026.01.14;
     (r; w>old1; asc exec price from get hsym `$hdbDir,"/2026.01.14/trade/"; exec bid from get hsym `$hdbDir,"/2026.01.14/quote/"; exec price from trade; ()~key .rdb.tmp; .rdb.stagingDate[]; ()~key .rdb.finalFile;
      any (msg each n _ LOGS) like "Recovered 3 un-flushed row(s) of 2026.01.14 from its TP log *";
      any .ut.like[;"Saving 2026.01.14 from its 1 staged int-partition(s) under * and 3 recovered row(s)*"] each msg each n _ LOGS)};
    (1b; 1b; `s#40 42 43f; enlist 5f; enlist 41f; 1b; 0Nd; 1b; 1b; 1b)];
.ut.match["the replay swapped `upd back"; {upd ~ {[t;x]}}; 1b];
.ut.match["no staging at all but a log: the whole day comes from the log (nothing was flushed)"; {.rdb.tpDate:2026.01.18; writeLog[2026.01.17; ((`upd;`trade;(old1,now; `A`B; 60 61f)); (`upd;`quote;(enlist fut; enlist `A; enlist 6f)))]; n:count LOGS; r:.rdb.eodPast 2026.01.17; (r; asc exec price from get hsym `$hdbDir,"/2026.01.17/trade/"; count get hsym `$hdbDir,"/2026.01.17/quote/"; any (msg each n _ LOGS) like "*rows with time >= the start of the day*")}; (1b; `s#60 61f; 1; 1b)];
.ut.match["the final-flush mark: a merge that died after staging its tail is recovered WITHOUT replaying the tail (no duplicate), through the stale-<date> stash the next day's flush moved it to, mark included";
    {.rdb.tpDate:2026.01.16; loadRows[`trade; ([] time:enlist old1; sym:enlist `A; price:enlist 50f)]; .rdb.flush[];
     .rdb.i.setMark[.rdb.finalFile; 2026.01.16];
     writeLog[2026.01.16; enlist (`upd;`trade;(enlist now; enlist `B; enlist 52f))];
     .rdb.tpDate:2026.01.17; loadRows[`trade; ([] time:enlist old1; sym:enlist `B; price:enlist 53f)]; .rdb.flush[];   / the new day's flush moves 2026.01.16 aside
     stashed:(not ()~key hsym `$idbDir,"/stale-2026.01.16/.final-flushed"; ()~key .rdb.finalFile);
     n:count LOGS; r:.rdb.eodPast 2026.01.16;
     (stashed; r; asc exec price from get hsym `$hdbDir,"/2026.01.16/trade/"; ()~key hsym `$idbDir,"/stale-2026.01.16"; any (msg each n _ LOGS) like "*had already staged its tail (final-flush mark)*"; exec price from get hsym `$idbDir,"/today/0/trade/")};
    ((1b; 1b); 1b; `s#enlist 50f; 1b; 1b; enlist 53f)];
.ut.match["a corrupt or unreadable log keeps what was read and says so (never fails the save)"; {.rdb.tpDate:2026.01.20; f:writeLog[2026.01.19; enlist (`upd;`trade;(enlist now; enlist `A; enlist 70f))]; h:hopen f; h "garbage"; hclose h; n:count LOGS; r:.rdb.eodPast 2026.01.19; (r; asc exec price from get hsym `$hdbDir,"/2026.01.19/trade/"; any (msg each n _ LOGS) like "Replay of the closed day's TP log failed*")}; (1b; `s#enlist 70f; 1b)];
.ut.match["an unreadable int-partition (a flush that died mid-write) is skipped, loudly, not fatal"; {d:hsym `$idbDir,"/today/9/trade"; system "mkdir -p ",1_string d; (` sv d,`.d) set `time`sym`price; n:count LOGS; r:.rdb.get ` sv d,`; system "rm -rf ",1_string d; (r; any (msg each n _ LOGS) like "Skipping unreadable int-partition *")}; ((); 1b)];
system "rm -rf ",logDir; CLI_ARGS:`tplogDir _ CLI_ARGS;
.ut.match["-noPersist EOD discards and warns"; {NO_PERSIST::1b; loadRows[`trade; ([] time:enlist old1; sym:enlist `A; price:enlist 1f)]; n:count LOGS; .rdb.eod 2026.01.06; NO_PERSIST::0b; (count trade; count[LOGS]>n; ()~key hsym `$hdbDir,"/2026.01.06")}; (0; 1b; 1b)];

// ── the cutoff on the TP's local clock (stubbed) ──────────────────────────
// The TP's day rolls at local midnight and the feeds stamp `time` with the local time of day
// (.z.N), so the cutoff must be a local time of day too: a UTC one ("n"$.z.p) wrapped at UTC
// midnight in the middle of the TP's day on a non-UTC host, after which rows stamped 23:59
// counted as newer than a 00:01 cutoff — the flush wrote the wrong rows (the oldest n for a
// count of newer ones) and the watermark shed rows that were never written.
.ut.feature ".rdb.i.cutoff and a flush with the clock injected (.rdb.i.flushAt)";
system "rm -rf ",idbDir,"/today"; .rdb.i.clearMarks[]; .rdb.tpDate:2026.01.21; @[`.;`trade`quote;0#];
.ut.match["the cutoff is the local time of day minus the flush interval"; {.rdb.i.cutoff 2026.01.21D10:00:00}; 0D09:55:00];
.ut.match["... to the nanosecond"; {.rdb.i.cutoff 2026.01.21D10:00:00.000000123}; 0D09:55:00.000000123];
.ut.match["in the first interval after midnight it is floored at 0D00:00, never yesterday's 0D23:5x"; {.rdb.i.cutoff each 2026.01.21D00:00:00 2026.01.21D00:02:00 2026.01.21D00:05:00}; 3#0D00:00];
.ut.match["and from one interval past midnight it grows again"; {.rdb.i.cutoff 2026.01.21D00:05:00.5}; 0D00:00:00.5];
.ut.true["the periodic flush reads the local clock (.z.P, the TP's), never UTC .z.p"; {(string .rdb.flush) like "*.rdb.i.flushAt .z.P*"}];
loadRows[`trade; ([] time:0D00:00:30 0D00:04:00; sym:`A`B; price:1 2f)];
.ut.match["a flush 2 min into the day writes nothing (no row is older than the interval): no staging, no watermark, rows kept"; {SIG::0b; .rdb.i.flushAt 2026.01.21D00:02:00; (()~key .rdb.tmp; .rdb.readWatermark[]; count trade; SIG)}; (1b; 0Nn; 2; 0b)];
.ut.match["a flush 7 min into the day writes the row older than 00:02 and sets the watermark to 00:02"; {.rdb.i.flushAt 2026.01.21D00:07:00; (exec price from get hsym `$idbDir,"/today/0/trade/"; .rdb.readWatermark[]; exec time from trade; .rdb.stagingDate[])}; (enlist 1f; 0D00:02; enlist 0D00:04; 2026.01.21)];
.ut.match["the next flush writes the 00:04 row too (it was above the watermark, so it was not shed unwritten): nothing of the day is lost"; {.rdb.i.flushAt 2026.01.21D00:12:00; (exec price from get hsym `$idbDir,"/today/1/trade/"; .rdb.readWatermark[]; count trade)}; (enlist 2f; 0D00:07; 0)];
.ut.match["a row of the closing day that landed in the new TP day (stamped 23:59:59) is never older than a cutoff: held in memory for the end of day, not flushed or shed (nothing written, so the watermark stays)"; {loadRows[`trade; ([] time:enlist 0D23:59:59; sym:enlist `A; price:enlist 3f)]; .rdb.i.flushAt 2026.01.21D00:17:00; (count key .rdb.tmp; .rdb.readWatermark[]; exec price from trade)}; (2; 0D00:07; enlist 3f)];
.ut.match["... and the end of day writes it with the flushed rows"; {.rdb.eod 2026.01.21; (asc exec price from get hsym `$hdbDir,"/2026.01.21/trade/"; .rdb.readWatermark[]; ()~key .rdb.tmp)}; (`s#1 2 3f; 0Nn; 1b)];

// ── tp-ext.q ──────────────────────────────────────────────────────────────
.ut.feature "tp-ext.q";
.u.broadcast:{[f;args;hs] BC::(f;args;hs)}; .hooks.pc:()!();
system"l ",src "tp-ext.q";
.ut.match["no shed subscribers at start"; {.u.shedSubs}; `int$()];
.ut.match["regShed registers the caller (.z.w) once"; {.u.regShed[]; .u.regShed[]; .u.shedSubs}; enlist .z.w];
.ut.match["broadcastWatermark relays .rdb.shedTo with the cutoff to the subscribers"; {.u.broadcastWatermark 0D09:30; BC}; (`.rdb.shedTo; enlist 0D09:30; enlist .z.w)];
.ut.match["a closed handle is dropped through the .hooks.pc chain"; {.u.shedSubs:1 2 3i; .hooks.pc[`uShedSubs] 2i; .u.shedSubs}; 1 3i];
.ut.match["the metrics collector reports the subscriber count"; {(.metrics.collectors[`tpShed][])`mval}; enlist 2];
