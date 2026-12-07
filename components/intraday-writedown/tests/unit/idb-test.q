// components/intraday-writedown/tests/unit/idb-test.q — the IDB (src/idb.q) without a stack.
//
// idb.q is loaded as a library (.idb.i.lib: definitions only). Real: the staging layout under
// the suite's scratch dir (<IDB_DIR>/stage/<date>/<seq>_<lo>_<hi>[_end]/<table>/, enumerated
// against <HDB_DIR>/sym as the WDB writes it). Stubbed: the core bootstrap, the logger, the
// metrics helpers. Covers D6 (the current day only), the cold-start date, incremental loads
// bound by `hi`, numeric partition order (F4), the full reload when a name disappears, wip/ and
// malformed names never read, and a failed sym read keeping the tables.
// Run through: q tests/unit/run-unit.q -suite idb-test -q
tmp:.ut.tmpdir[];
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb";
system"mkdir -p ",idbDir," ",hdbDir;
idb:hsym `$idbDir; hdb:hsym `$hdbDir;
.ra.home:.ut.home; .ra.procName:"IDB"; .ra.fatal:{[m] 'm};
LOGS:(); lg:{[l;x] LOGS,:enlist (l;x)};
.log.info:lg[`info]; .log.warn:lg[`warn]; .log.error:lg[`error]; .log.debug:{[x]};
msg:{[x] $[10h=type x; x; 0h=type x; first x; ""]};
logged:{[l;pat] any .ut.like[;pat] each msg each LOGS[;1] where LOGS[;0]=l};
.metrics.collectors:()!(); .metrics.i.schema:([] mname:`symbol$(); mval:());
.metrics.g:{[nm;hlp;v] enlist `mname`mval!(nm;v)}; .metrics.gl:{[nm;hlp;lbl;v] enlist `mname`mval!(nm;v)};
.catalog.persisted:{[] `trade`quote};
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
@[;`sym;`g#] each `trade`quote;
CLI_ARGS:`idbDir`hdbDir!(enlist idbDir; enlist hdbDir);
.idb.i.lib:1b;
system"l ",.ut.home,"/components/intraday-writedown/src/idb.q";

// An int-partition as the WDB commits it: trade rows priced lo .. hi-1
part:{[d;nm;prices]
    p:` sv idb,`stage,(`$string d),nm;
    system"mkdir -p ",1_string p;
    if[count prices; (` sv p,`trade,`) set .Q.en[hdb] ([] time:count[prices]#0D09:00; sym:count[prices]#`A`B; price:`float$prices)];
 };
wipe:{[] system"rm -rf ",idbDir,"/stage ",idbDir,"/wip"; .idb.date:0Nd; .idb.i.clear[]; LOGS::();};
D:2026.01.05;

.ut.feature "names";
.ut.match["an int-partition name parses to seq, lo, hi, end"; {(.idb.i.parseName `$"0000000012_25_40_end")`seq`lo`hi`end}; (12;25;40;1b)];
.ut.match["anything else does not"; {(.idb.i.parseName each `$("today";"1_2";"a_2_3";"1_2_3_fin"))[;`ok]}; 0000b];

.ut.feature "the day served on a cold start (D6)";
wipe[];
.ut.match["nothing staged: the calendar"; {.idb.i.coldDate[]}; .z.D];
.ut.match["the newest staged date when it is not sealed"; {part[D-1; `$"0000000000_0_2"; 0 1]; part[D; `$"0000000000_0_3"; 0 1 2]; .idb.i.coldDate[]}; D];
.ut.match["the day after it when it is sealed: a closed day is the WDB's to merge, not the IDB's to serve"; {part[D; `$"0000000001_3_3_end"; ()]; .idb.i.coldDate[]}; D+1];
.ut.match["entries of stage/ that are not dates are ignored"; {system"mkdir -p ",idbDir,"/stage/junk"; .idb.i.coldDate[]}; D+1];
// S2-3: the staging alone cannot tell a day that closed while the WDB was down (it is not sealed) from the current one
.ut.match["without -tpPort the tickerplant is not asked"; {ASKED::0; .idb.i.tpAsk:{[] ASKED::ASKED+1; D+5}; r:.idb.i.tpDate[]; (r; ASKED)}; (0Nd; 0)];
CLI_ARGS[`tpPort]:enlist "5010";
.ut.match["IDB restarted after a midnight the WDB missed: the closing day is staged and NOT sealed, the tickerplant is on the next day -> the next day is served, the closed day's rows are not loaded"; {wipe[]; part[D; `$"0000000000_0_3"; 0 1 2]; .idb.i.tpAsk:{[] D+1}; d:.idb.i.coldDate[]; .idb.date:d; .idb.load[d; 0W]; (.idb.i.stagedDate[]; d; count trade; count .idb.loaded)}; (D; D+1; 0; 0)];
.ut.match["the tickerplant on the staged day: that day, loaded"; {wipe[]; part[D; `$"0000000000_0_3"; 0 1 2]; .idb.i.tpAsk:{[] D}; d:.idb.i.coldDate[]; .idb.date:d; .idb.load[d; 0W]; (d; count trade)}; (D; 3)];
.ut.match["the tickerplant not up (a stack start: the IDB is launched first): the staging decides, and the reason is logged"; {wipe[]; part[D; `$"0000000000_0_3"; 0 1 2]; .idb.i.tpAsk:{[] '"conn refused"}; d:.idb.i.coldDate[]; (d; logged[`info; "*did not give its date (conn refused)*"])}; (D; 1b)];
.ut.match["an answer that is not a date (a tickerplant without the extension) is not taken"; {.idb.i.tpAsk:{[] `nope}; t:.idb.i.tpDate[]; (t; .idb.i.coldDate[])}; (0Nd; D)];
.ut.true["the real ask is one synchronous (.u.wdb.date; ::) over a one-shot connection with a connect timeout"; {l:read0 hsym `$.ut.home,"/components/intraday-writedown/src/idb.q"; (any l like "*hopen (.tls.dial?.cli.host`tpHost; first CLI_ARGS`tpPort?; 1000);*") and any l like "*(`.u.wdb.date; ::)*"}];
CLI_ARGS:`idbDir`hdbDir!(enlist idbDir; enlist hdbDir);

.ut.feature ".idb.setDate is monotonic and empties the tables";
wipe[];
part[D; `$"0000000000_0_3"; 0 1 2];
.idb.date:D; .idb.load[D; 0W];
.ut.match["the day's rows are served"; {(count trade; .idb.loaded)}; (3; enlist `$"0000000000_0_3")];
.ut.match["the same day: nothing happens"; {r:.idb.setDate D; (r; count trade; .idb.date)}; (`same; 3; D)];
.ut.match["an earlier day: nothing happens (never back)"; {r:.idb.setDate D-1; (r; count trade; .idb.date)}; (`same; 3; D)];
.ut.match["a later day: the tables are emptied and the loaded names forgotten"; {r:.idb.setDate D+1; (r; count trade; .idb.loaded; .idb.date; attr trade`sym)}; (`ok; 0; `symbol$(); D+1; `g)];
.ut.match["the closed day is not served again: a load for it is refused as stale"; {r:.idb.load[D; 0W]; (r; count trade; .idb.date)}; (`stale; 0; D+1)];
.ut.match["a load for a later day moves the IDB to it first"; {part[D+2; `$"0000000000_0_1"; enlist 7]; r:.idb.load[D+2; 0W]; (r; .idb.date; exec price from trade)}; (`ok; D+2; enlist 7f)];

.ut.feature "incremental load, bound by hi";
wipe[];
part[D; `$"0000000000_0_3"; 0 1 2]; part[D; `$"0000000001_3_5"; 3 4]; part[D; `$"0000000002_5_9"; 5 6 7 8];
.idb.date:D;
.ut.match["only the partitions that end at or below the index the WDB names are loaded"; {.idb.load[D; 5]; (exec price from trade; .idb.loaded)}; (0 1 2 3 4f; `$("0000000000_0_3";"0000000001_3_5"))];
.ut.match["the next load reads only what is new, appended after what is there"; {
    READS::0; core:.idb.i.read; .idb.i.read:{[d;nm;t] READS::READS+1; CORE[d;nm;t]}; CORE::core;
    .idb.load[D; 9]; .idb.i.read:core;
    (exec price from trade; READS; attr trade`sym)}; (`float$til 9; 2; `g)];
.ut.match["a load with nothing new is a no-op"; {.idb.load[D; 9]; count trade}; 9];
.ut.match["symbols are served as plain symbols, not as enumerations"; {type trade`sym}; 11h];
.ut.match[".idb.reload[] loads everything committed for the day served"; {part[D; `$"0000000003_9_10"; enlist 9]; .idb.reload[]; count trade}; 10];

.ut.feature "numeric order (F4)";
wipe[];
{part[D; `$string[x],"_",string[x],"_",string x+1; enlist x]} each til 12;       / unpadded seq: 10 and 11 sort before 2 by name
.idb.date:D;
.ut.match["12 partitions load in seq order, not name order"; {.idb.load[D; 0W]; exec price from trade}; `float$til 12];

.ut.feature "a loaded name that has gone means a full reload";
wipe[];
part[D; `$"0000000000_0_3"; 0 1 2]; part[D; `$"0000000001_3_5"; 3 4];
.idb.date:D; .idb.load[D; 0W];
.ut.match["the staging was replaced (.wdb.resetDay): the day is reloaded from what is there now"; {
    system"rm -rf ",idbDir,"/stage/",string D; part[D; `$"0000000000_0_2"; 10 11];
    .idb.load[D; 0W]; (exec price from trade; .idb.loaded; logged[`warn; "IDB: 2 loaded int-partition(s) are gone*"])}; (10 11f; enlist `$"0000000000_0_2"; 1b)];

.ut.feature "wip/ and malformed names are never read";
wipe[];
part[D; `$"0000000000_0_2"; 0 1];
part[D; `junk; 100 101];
system"mkdir -p ",idbDir,"/wip/WDB-h-1-1-1/0000000001_2_4/trade";
(hsym `$idbDir,"/wip/WDB-h-1-1-1/0000000001_2_4/trade/") set .Q.en[hdb] ([] time:2#0D; sym:`A`B; price:200 201f);
.idb.date:D;
.ut.match["only the committed, well-formed partition is loaded"; {.idb.load[D; 0W]; (exec price from trade; .idb.loaded)}; (0 1f; enlist `$"0000000000_0_2")];
.ut.match["the malformed name is logged once"; {.idb.load[D; 0W]; sum (msg each LOGS[;1]) like "Ignoring 1 staging entry*"}; 1i];
.ut.match["an empty _end partition loads as nothing"; {part[D; `$"0000000001_2_2_end"; ()]; r:.idb.load[D; 0W]; (r; count trade; count .idb.loaded)}; (`ok; 2; 2)];

.ut.feature "a failed sym read keeps the tables";
.ut.match["the previous rows stay, an error is logged, idb_sym_stale is 1 and nothing new is loaded"; {
    part[D; `$"0000000002_2_3"; enlist 2];
    system"mv ",hdbDir,"/sym ",hdbDir,"/sym.away";
    r:.idb.load[D; 0W];
    m:first exec mval from .metrics.collectors[`idb][] where mname=`idb_sym_stale;
    (r; count trade; m; logged[`error; "IDB: the sym file could not be read*"])}; (`symStale; 2; 1b; 1b)];
.ut.match["once the sym file reads again the load catches up and the flag clears"; {
    system"mv ",hdbDir,"/sym.away ",hdbDir,"/sym";
    r:.idb.load[D; 0W]; (r; count trade; .idb.symStale)}; (`ok; 3; 0b)];

.ut.feature "metrics";
.ut.match["idb_date is the day served as days since 2000.01.01; idb_int_partitions counts what is loaded"; {m:.metrics.collectors[`idb][]; (first exec mval from m where mname=`idb_date; first exec mval from m where mname=`idb_int_partitions)}; (`long$D; 3)];

// ── S2-7 ──────────────────────────────────────────────────────────────────
.ut.feature "S2-7: .idb.loadAck — the load the WDB does not wait for, confirmed on the caller's connection";
REPLY:(); REPLYDOWN:0b; .idb.i.reply:{[m] if[REPLYDOWN; '"closed"]; REPLY,:enlist m;};
wipe[];
part[D; `$"0000000000_0_3"; 0 1 2]; part[D; `$"0000000001_3_5"; 3 4];
.idb.date:D;
.ut.match["it loads as .idb.load does and sends (`.wdb.idbAck; id; `ok) back, with the caller's token"; {r:.idb.loadAck[D; 3; 17]; (r; exec price from trade; REPLY)}; (`ok; 0 1 2f; enlist (`.wdb.idbAck; 17; `ok))];
.ut.match["the confirmation follows the load: the rows are there when it is sent"; {REPLY::(); SEEN::(); .idb.i.reply:{[m] SEEN::count trade; REPLY,:enlist m;}; .idb.loadAck[D; 5; 18]; (SEEN; REPLY)}; (5; enlist (`.wdb.idbAck; 18; `ok))];
.idb.i.reply:{[m] if[REPLYDOWN; '"closed"]; REPLY,:enlist m;};
.ut.match["a load for a day already closed here is confirmed too, as `stale: the WDB must not wait for it"; {REPLY::(); .idb.setDate D+1; r:.idb.loadAck[D; 5; 19]; (r; REPLY)}; (`stale; enlist (`.wdb.idbAck; 19; `stale))];
.ut.match["a load that signals is confirmed with the error, and logged"; {REPLY::(); keep:.idb.load; .idb.load:{[d;lim] '"boom"}; r:.idb.loadAck[D+1; 5; 20]; .idb.load:keep; (r; REPLY; logged[`error; "IDB load failed: boom"])}; (`$"error: boom"; enlist (`.wdb.idbAck; 20; `$"error: boom"); 1b)];
.ut.match["N1: a query RDB asks the same way with its own callback (.idb.loadAckTo): the confirmation names it"; {REPLY::(); r:.idb.loadAckTo[`.rdb.idbAck; D+1; 0W; 33]; (r; REPLY; .idb.loadAck~{[d;lim;id] .idb.loadAckTo[`.wdb.idbAck; d; lim; id]})}; (`ok; enlist (`.rdb.idbAck; 33; `ok); 1b)];
.ut.match["a confirmation that cannot be sent (the WDB is gone) is a warning, never a failed load"; {REPLYDOWN::1b; r:.idb.loadAck[D+1; 0W; 21]; REPLYDOWN::0b; (r; logged[`warn; "IDB: the load confirmation could not be sent: closed"])}; (`ok; 1b)];
.ut.true["the real reply is async on the caller's handle and flushed"; {l:read0 hsym `$.ut.home,"/components/intraday-writedown/src/idb.q"; any l like ".idb.i.reply:{?m? neg?.z.w? m; neg?.z.w???;};"}];
