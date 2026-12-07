// components/intraday-writedown/src/rdb-query.q — RDB extension for the QUERY roles: -role query
// (the core RDB when this component is attached) and -role follower (a query-scaling replica
// RDB_i, which this component's hooks give this file through -ext when both are attached)
//
// Loaded by the core RDB at its extension point. With this component attached the WDB
// (src/wdb.q) is the only saver; every RDB serves `rdb-tier queries and holds only the rows the
// WDB has not flushed yet. The boundary between the `rdb and `idb tiers is a MESSAGE INDEX into
// the day's tickerplant log, relayed in-stream by the TP (src/tp-ext.q), never a time:
//
//   cut    (.rdb.cut; date; i)     the TP marks index i in the stream: this RDB records how many
//                                  rows each persisted table holds at that point (everything in
//                                  memory came from the messages shed .. i-1)
//   shed   (.rdb.shedTo; date; i)  the WDB has committed every message below i: this RDB drops
//                                  the rows it recorded for that cut, from the head of each
//                                  table. Rows that arrive out of time order are dropped with
//                                  the cut they arrived before, which a time watermark could
//                                  not do.
//
// A shed whose index is NOT one of this RDB's cuts. The WDB also commits int-partitions that end
// where no cut was issued: one per chunk when it replays the day's log after a restart, and,
// under -noPersist, what it held when it lost the tickerplant. It reports them once the IDB has
// loaded them, and from then on those rows are served by the idb tier. This RDB then drops them
// by the partitions themselves: when the committed int-partitions under <idbDir>/stage/<date>/
// cover exactly the messages from its shed point up to the index (a contiguous chain of
// <seq>_<lo>_<hi> names), the rows to drop are those partitions' row counts, table by table, from
// the head of each table — the WDB wrote exactly the rows of those messages, in the order this
// RDB received them. With no such chain (the names do not start at the shed point, a gap, a
// staging moved aside) nothing is dropped, the shed is counted (rdb_unknown_cuts_total) and the
// rows go with the next cut this RDB does know: on both tiers meanwhile, never on neither.
//
// Replay. On every connect the core replays the day's log; this file wraps .u.rep so that
// messages below the flush point W never enter memory (the log is still read: -11! cannot
// seek) and the cuts still pending are recorded at the right message. W comes from the TP
// (`.rdb.tpInfo`, the handshake's sixth element) or, when a restarted TP has forgotten it, from
// the names of the staged int-partitions under <idbDir>/stage/<date>/ (<seq>_<lo>_<hi>[_end]).
// A W beyond the log's message count (a truncated log) is a desync: an error, every row is
// kept and sheds are ignored until the next connect or end of day — the `all tier may double
// count, nothing is hidden.
//
// End of day. A query RDB never saves: MAIN_FLAG is 0b, the end-of-day priority is null (a
// pinned one is fatal) and .rdb.eod refuses. The TP sends (.u.endAs; d; 0b): the un-flushed tail
// is held under the date (the core's .rdb.eodHold) until the TP relays the WDB's confirmation;
// under -noPersist it is cleared. The hold is CAPPED here (RDB_EOD_HOLD_MAX_MB, default 1024;
// 0 holds nothing; strict: what is kept measures at or below it): over the cap the oldest held days are shed, then the head of the last one,
// loudly (an error per shed and the rdb_eod_hold_shed_rows_total metric). With the day's
// tickerplant log present the WDB rebuilds the day from the log, so a shed loses nothing; held
// rows are not served to queries, they are a last in-memory copy an operator can read
// (.rdb.held[date]). The cap lives here, not in rdb.q: under query-scaling alone a follower's
// hold is the failover copy of a whole day and must not be shed.
//
// The IDB serves the current day only, so this RDB tells it the date after every replay and at
// every end of day (.idb.setDate): it stops serving the closed day at once even when the WDB is
// down at midnight. After a replay it also has the IDB load the int-partitions below the flush
// point (.idb.loadAckTo), so rows this RDB left out of memory are on the idb tier even when the
// WDB died between committing a partition and loading it there. The IDB is never waited for:
// every message to it is asynchronous on a kept connection (see "The IDB: told, never waited
// for"), so an IDB that is slow or hung cannot hold this RDB in its connect handshake.
//
// Extra CLI args: -idbDir <dir> (the staging root, for W), -idbPort <port> [-idbHost <host>]

if[not .rdb.role in `query`follower; .ra.fatal["rdb-query.q requires -role query or -role follower (got ",string[.rdb.role],")"]];
if[not `idbDir in key CLI_ARGS; .ra.fatal["rdb-query.q requires -idbDir"]];
if[not `idbPort in key CLI_ARGS; .ra.fatal["rdb-query.q requires -idbPort"]];

MAIN_FLAG:0b;

// A query RDB is never a saver: the end-of-day priority is null, and a pinned one is fatal — a
// pin says "this RDB may be told to save the day", which it cannot (it holds only the tail).
if[@[value; `.rdb.i.priorityPinned; 0b];
    .ra.fatal["rdb-query.q: an end-of-day priority is pinned on ",.ra.procName," (-eodPriority, RDB_EOD_PRIORITY_",.ra.procName," or RDB_EOD_PRIORITY): with intraday-writedown attached the WDB is the only saver and no RDB is ever elected — remove the pin"]];
.rdb.eodPriority:0Nj;

.rdb.q.idbDir:first CLI_ARGS`idbDir;
.rdb.q.idbHost:.cli.host`idbHost;
.rdb.q.idbPort:first CLI_ARGS`idbPort;

// @desc Cap on the held tails of this RDB, MB (RDB_EOD_HOLD_MAX_MB, default 1024; 0 holds
// nothing).
.rdb.q.holdMaxMb:{v:"J"$getenv`RDB_EOD_HOLD_MAX_MB; $[null v; 1024; 0|v]}[];

.rdb.q.shed:0;                 / messages below this index are not held here
.rdb.q.cuts:(`long$())!();     / cut index -> (table!row count at that cut)
.rdb.q.desync:0b;              / 1b: the flush point was beyond the log; nothing is shed
.rdb.q.unknown:0;              / sheds for a cut this RDB never recorded, above its shed point
.rdb.q.holdShed:0;             / held rows dropped by the cap, total
.rdb.q.tables:{[] .catalog.persisted[] inter tables`.};

// @desc The leader action — refused. A query RDB holds only the un-flushed tail of the day, so
// a save from here would write a partial partition and pass for a complete one. The signal
// makes the core's .rdb.i.runEod report END OF DAY SAVE FAILED and keep the rows. Reached only
// when an operator ran .u.endAs[date;1b] on this process by mistake: the TP never tells a query
// RDB to save.
.rdb.eod:{[x]
    '"a query RDB (role ",string[.rdb.role],") holds only the un-flushed tail of ",string[x]," and never saves: the WDB owns the persisted tables — it closes the day from its staging and the tickerplant log (see .wdb.status[] and .wdb.closeDay on the WDB)"
 };

// ── Cuts and sheds ───────────────────────────────────────────────────────
.rdb.q.counts:{[] t:.rdb.q.tables[]; t!count each value each t};
.rdb.q.record:{[i] .rdb.q.cuts[i]:.rdb.q.counts[];};

// @desc The TP marks message index `i` of `date` in the stream: remember what is in memory.
.rdb.cut:{[date;i] if[date=.rdb.tpDate; .rdb.q.record i];};

// @desc Parse an int-partition name <seq>_<lo>_<hi>[_end] into (seq; lo; hi); () for anything else
.rdb.q.parseName:{[nm]
    p:"_" vs string nm;
    if[not count[p] in 3 4; :()];
    if[not all {(0<count x) and all x in .Q.n} each 3#p; :()];
    if[(4=count p) and not "end"~p 3; :()];
    "J"$3#p
 };

// @desc The rows, per persisted table, of the committed int-partitions of `d` that cover exactly
// the messages lo .. hi-1: the partitions named within that range, in seq order, must start at
// `lo`, each begin where the previous one ended, and end at `hi`. () when they do not (nothing
// can then be said about which rows of this RDB those messages are). A table a partition does
// not hold counts 0.
.rdb.q.partRows:{[d;lo;hi]
    dir:.rdb.q.idbDir,"/stage/",string d;
    ents:@[key; hsym `$dir; {()}];
    if[(0=count ents) or not 11h=type ents; :()];
    r:.rdb.q.parseName each ents;
    ok:where 0<count each r;
    if[0=count ok; :()];
    p:`seq xasc ([] name:ents ok; seq:r[ok;0]; plo:r[ok;1]; phi:r[ok;2]);
    p:p where (p[`plo]>=lo) and p[`phi]<=hi;
    if[0=count p; :()];
    if[not (lo=first p`plo) and (hi=last p`phi) and all (1_p`plo)=-1_p`phi; :()];
    t:.rdb.q.tables[];
    t!{[dir;names;t] sum {[dir;t;n] @[{count get x}; hsym `$dir,"/",string[n],"/",string[t],"/"; 0]}[dir;t] each names}[dir;p`name] each t
 };

// @desc Drop `d` (table!rows) from the head of each table, make `i` the shed point, forget the
// cuts at or below it and reduce the later ones by what was dropped.
.rdb.q.drop:{[i;d]
    {[t;n] if[n>0; @[`.;t;n _]; @[t;`sym;`g#]]}'[key d; value d];
    later:key[.rdb.q.cuts] where key[.rdb.q.cuts]>i;
    .rdb.q.cuts:$[count later; later!{[d;k] 0|.rdb.q.cuts[k]-d}[d] each later; (`long$())!()];
    .rdb.q.shed:i|.rdb.q.shed;
 };

// @desc The WDB has committed every message of `date` below `i`, and the IDB serves them: drop
// the rows recorded for that cut from the head of each table. Ignored for another date (a shed
// for the closed day arriving after end of day) and while desynchronised. For an index this RDB
// recorded no cut at: at or below the shed point nothing is held of it (silent); above it, the
// rows are dropped by the row counts of the int-partitions that cover shed point .. i
// (.rdb.q.partRows; see the header) and, when no chain of partitions covers that range, nothing
// is dropped, the shed is counted and warned about, and the rows go with the next cut this RDB
// does know (on both tiers meanwhile, never on neither).
.rdb.shedTo:{[date;i]
    if[(not date=.rdb.tpDate) or .rdb.q.desync; :()];
    if[i in key .rdb.q.cuts; :.rdb.q.drop[i; .rdb.q.cuts i]];
    if[not i>.rdb.q.shed; :()];
    d:@[.rdb.q.partRows[date; .rdb.q.shed]; i; {[e] ()}];
    if[()~d;
        .rdb.q.unknown+:1;
        .log.warn[("Shed to index %d of %s, but this RDB recorded no cut there (shed point %d) and the staged int-partitions do not cover that range: nothing dropped, the rows go with the next cut"; i; string date; .rdb.q.shed)];
        :()];
    .log.info[("Shed to index %d of %s by the int-partitions that cover messages %d to %d (no cut was issued there: a replay chunk or a partition the WDB wrote without the tickerplant): %s"; i; string date; .rdb.q.shed; i-1; ", " sv {string[x],":",string y}'[key d; value d])];
    .rdb.q.drop[i; d];
 };

// ── Replay ───────────────────────────────────────────────────────────────
// @desc The flush point read from the staged int-partitions of `d`: the largest <hi> among the
// names <seq>_<lo>_<hi>[_end] under <idbDir>/stage/<d>/; 0 when there is none. Names that do
// not parse are ignored.
.rdb.q.stageW:{[d]
    if[null d; :0];
    ents:@[key; hsym `$.rdb.q.idbDir,"/stage/",string d; {()}];
    if[not 11h=type ents; :0];
    hi:{p:"_" vs string x; if[3>count p; :0N]; v:"J"$3#p; $[any null v; 0N; v 2]} each ents;
    0|max 0,hi where not null hi
 };

// @desc The TP extension's view of this subscription, with defaults for a TP that has none.
.rdb.q.info:{[]
    d:`date`idx`flushed`pending`closed`saver!(.rdb.tpDate; 0N; 0N; `long$(); `date$(); 0b);
    $[99h=type .rdb.tpInfo; d,.rdb.tpInfo; d]
 };

// The counting upd installed for the length of a replay: a message below W is not inserted; a
// pending cut is recorded when the count reaches it. Every logged message counts, whatever its
// table.
.rdb.q.i.n:0; .rdb.q.i.W:0; .rdb.q.i.pend:`long$(); .rdb.q.i.upd:{[t;x]};
.rdb.q.i.count:{[t;x]
    if[(.rdb.q.i.n>=.rdb.q.i.W) and .rdb.q.i.n in .rdb.q.i.pend; .rdb.q.record .rdb.q.i.n];
    if[.rdb.q.i.n>=.rdb.q.i.W; .rdb.q.i.upd[t;x]];
    .rdb.q.i.n+:1;
 };

// @desc The core replay (.u.rep), wrapped: see the header. `x` is the schema list, `y` the
// (message count; log file) pair of the handshake; .rdb.tpInfo was set just before.
if[not `repCore in key `.rdb.q; .rdb.q.repCore:.u.rep];        / kept once: loading this file twice must not wrap the wrapper
.u.rep:{[x;y]
    info:.rdb.q.info[];
    hasLog:not null first y;
    // The larger of the two: the TP learns the flush point from the WDB's report, the names are
    // moved by the rename that publishes a partition. A WDB that died between the rename and the
    // report leaves the TP behind the disk, and the rows of that partition are on the idb tier
    // already; a TP that restarted has forgotten it altogether (null).
    W:(0^info`flushed)|.rdb.q.stageW info`date;
    .rdb.q.cuts:(`long$())!();
    .rdb.q.desync:0b;
    // `and` does not short-circuit, and without a log (-noPersist) `first y` is not a number
    if[$[hasLog; W>first y; 0b];
        .log.error[("The flush point (index %d of %s) is beyond the tickerplant log's %d message(s) (a truncated log?): this RDB keeps every row and sheds nothing until its next connect or end of day — the all tier may double count; see .wdb.resetDay on the WDB";
            W; string info`date; first y)];
        .rdb.q.desync:1b; W:0];
    // Without a log nothing is replayed: this RDB holds only the messages from the index it
    // subscribed at, so that index (when the TP gives one) is its shed point. A partition that
    // begins below it holds rows this RDB never had and must not be dropped by its row count.
    if[not hasLog; W:W|0^info`idx];
    .rdb.q.i.n:0; .rdb.q.i.W:W; .rdb.q.i.pend:asc distinct `long$(),info`pending;
    .rdb.q.i.upd:upd;
    `upd set .rdb.q.i.count;
    r:.[{[x;y] .rdb.q.repCore[x;y]; 1b}; (x;y); {x}];
    `upd set .rdb.q.i.upd;
    if[not r~1b; 'r];
    // cuts at or beyond the end of the replay (the stream is exactly there now)
    {if[not x in key .rdb.q.cuts; .rdb.q.record x]} each .rdb.q.i.pend where .rdb.q.i.pend>=W;
    .rdb.q.shed:W;
    .log.info[("Replay: %d message(s) read, the first %d already flushed and not held; %d cut(s) pending%s"; .rdb.q.i.n; W&.rdb.q.i.n; count .rdb.q.cuts; $[.rdb.q.desync; " (DESYNC)"; ""])];
 };

// ── The capped end-of-day hold ───────────────────────────────────────────
.rdb.q.holdBytes:{[] $[count .rdb.held; sum {sum -22!'value x} each value .rdb.held; 0]};
// @desc The cap in bytes (a function, so the unit suite can set one smaller than a megabyte).
.rdb.q.capBytes:{[] 1048576*.rdb.q.holdMaxMb};

// @desc Drop rows of held date `d`: `keep` is table!rows to keep (the newest), or (::) to drop
// the whole date. Each shed is an error naming the date and the rows dropped per table.
.rdb.q.shedHeld:{[d;keep;why]
    h:.rdb.held d; t:key h;
    n:count each value h;
    k:$[keep~(::); count[t]#0; n&keep t];
    dropped:n-k;
    $[0=sum k;
        [.rdb.held:.rdb.held _ d; .rdb.heldSince:.rdb.heldSince _ d];
        .rdb.held[d]:t!{[r;k] neg[k]#r}'[value h; k]];
    .rdb.q.holdShed+:sum dropped;
    .log.error[("End-of-day hold over its cap (%s; RDB_EOD_HOLD_MAX_MB=%d): %d held row(s) of %s shed (%s) — the WDB rebuilds that day from its tickerplant log; if that log is missing these rows are gone";
        why; .rdb.q.holdMaxMb; sum dropped; string d; ", " sv {string[x],":",string y}'[t; dropped])];
 };

// @desc Bytes the newest `k` rows of each table of held day `h` would take (the measure of
// .rdb.q.holdBytes, fixed serialisation overhead of each table included).
.rdb.q.i.keptBytes:{[h;k] sum {[r;k] -22!neg[k]#r}'[value h; k]};

// @desc Rows of each table of held day `h` to keep so that the day fits in `cap` bytes: the
// proportional share floor (cap%size)*count first, then reduced until what is kept measures at
// or below the cap (the share alone ignores each table's fixed overhead and could land a few
// bytes over). All zeros when even the empty tables do not fit: the date is then dropped.
.rdb.q.i.fit:{[h;cap]
    k:count each value h;
    while[(0<sum k) and cap<size:.rdb.q.i.keptBytes[h;k];
        j:floor (cap%size)*k;
        if[j~k; j:@[k; first idesc k; -; 1]];        / the floor made no progress: one row off the largest
        k:j];
    $[cap<.rdb.q.i.keptBytes[h;k]; count[k]#0; k]
 };

// @desc Keep the held tails under the cap, strictly: whole held dates go first, oldest first,
// while more than one is held; if the last one is still over, the newest rows of each of its
// tables are kept, as many as fit (.rdb.q.i.fit). A cap of 0 holds nothing.
.rdb.q.capHold:{[]
    cap:.rdb.q.capBytes[];
    if[0=cap; {.rdb.q.shedHeld[x; ::; "the cap is 0: nothing is held"]} each asc key .rdb.held; :()];
    while[(1<count .rdb.held) and cap<.rdb.q.holdBytes[];
        .rdb.q.shedHeld[min key .rdb.held; ::; string[.rdb.q.holdBytes[]]," bytes held over ",string[count .rdb.held]," day(s)"]];
    if[(1=count .rdb.held) and cap<size:.rdb.q.holdBytes[];
        d:first key .rdb.held; h:.rdb.held d;
        .rdb.q.shedHeld[d; key[h]!.rdb.q.i.fit[h;cap]; string[size]," bytes held"]];
 };

if[not `holdCore in key `.rdb.q; .rdb.q.holdCore:.rdb.eodHold];
.rdb.eodHold:{[x] .rdb.q.holdCore x; .rdb.q.capHold[];};

// ── The IDB: told, never waited for ──────────────────────────────────────
// Every message to the IDB is ASYNCHRONOUS on one kept connection, opened with a timeout, as on
// the WDB (wdb.q). q has no client-side call timeout, so a synchronous call to an IDB that is
// slow (a large .idb.load) or hung after it accepted the connection would hold this RDB inside
// its tickerplant connect handshake for as long as the IDB takes — the rdb tier would stop
// serving because the idb tier is unwell. What bounds this RDB now is the connect alone
// (.rdb.q.idbConnectMs), paid at most once per .rdb.q.idbBackoffMs while the IDB does not
// answer the connect handshake; a refused connection costs nothing.
.rdb.q.idbH:0Ni;                       / the kept connection; null while there is none
.rdb.q.idbConnectMs:2000;              / bound on the connect
.rdb.q.idbBackoffMs:10000;             / after a failed connect no other is attempted for this long (the send fails at once)
// @desc How often an IDB that missed something is told again, ms (WDB_SAVER_TIMEOUT_MS, as the
// WDB's resync; default 30000), and how long a load may stay unconfirmed before it is reported
// (a sixth of it, as the WDB's bound).
.rdb.q.idbRetryMs:{v:"J"$getenv`WDB_SAVER_TIMEOUT_MS; $[null v; 30000; 1000|v]}[];
.rdb.q.idbAckMs:250|.rdb.q.idbRetryMs div 6;
.rdb.q.idbStale:0b;                    / 1b: a message was not delivered; the IDB is told the day and the load again (.rdb.q.idbTick)
.rdb.q.idbTried:0Np;                   / when the IDB was last told again, or a message last failed
.rdb.q.idbFailed:0Np;                  / when a connect last failed
.rdb.q.idbWait:();                     / the load awaiting its confirmation: `id`date`idx`deadline`late, () when none
.rdb.q.idbSeq:0;
.rdb.q.idbLate:0;                      / loads the IDB did not confirm in time, total
.rdb.q.now:{[] .z.p};                  / a seam
// @desc Open the connection to the IDB (a seam): bounded by .rdb.q.idbConnectMs.
.rdb.q.idbOpen:{[] hopen (.tls.dial[.rdb.q.idbHost; .rdb.q.idbPort]; .rdb.q.idbConnectMs)};
.rdb.q.idbDrop:{[] if[not null .rdb.q.idbH; @[hclose; .rdb.q.idbH; {}]]; .rdb.q.idbH:0Ni;};

// @desc One ASYNC message to the IDB on the kept connection, handed to the kernel before this
// returns (the seam the unit suite stubs). Signals when the IDB cannot be reached within the
// connect timeout, when a connect failed less than .rdb.q.idbBackoffMs ago (no second wait), or
// when the send fails (the connection is then forgotten).
.rdb.q.idbSend:{[msg]
    if[null .rdb.q.idbH;
        now:.rdb.q.now[];
        if[(not null .rdb.q.idbFailed) and now<.rdb.q.idbFailed+1000000*.rdb.q.idbBackoffMs;
            '"the IDB did not answer a connect ",string[`long$(now-.rdb.q.idbFailed)%1000000]," ms ago; not waiting for it again yet"];
        h:@[.rdb.q.idbOpen; (::); {[e] e}];
        if[10h=type h; .rdb.q.idbFailed:now; 'h];
        .rdb.q.idbFailed:0Np;
        .rdb.q.idbH:h];
    r:@[{neg[.rdb.q.idbH] x; neg[.rdb.q.idbH][]; 1b}; msg; {[e] e}];
    if[not r~1b; .rdb.q.idbDrop[]; 'r];
 };
.rdb.q.i.idbMissed:{[] .rdb.q.idbStale:1b; .rdb.q.idbTried:.rdb.q.now[]; .rdb.q.i.pace[];};

// ── The timer period while the IDB owes this RDB something ───────────────
// .rdb.q.idbTick runs from the RDB's one timer, and the core's housekeeping period is 60 s
// (core/src/rdb.q): at that period a load is reported late up to a minute after its bound
// (.rdb.q.idbAckMs, 5 s) and an IDB that is back is told again up to a minute after it is due
// (.rdb.q.idbRetryMs, 30 s). So while there is something to time — a load whose confirmation
// is awaited and not yet reported late, or an IDB to be told again — the period is lowered to
// .rdb.q.idbPaceMs, and handed back when there is nothing left. The core does the same for the
// tickerplant (.rdb.i.tpFastOn / .rdb.i.tpFastOff, TP_RECONNECT_MS), and q has one timer, so
// the two are kept apart:
//   - the pace is never above the core's reconnect cadence, so the core never lowers the
//     period under this extension (its .rdb.i.tpFastOn leaves a period at or below its own alone);
//   - the period handed back is the one the core would have it at: its reconnect cadence while
//     it runs at that (it restores the housekeeping period itself), else the housekeeping
//     period — and when the tickerplant is down by then, the core is asked to lower it again;
//   - the housekeeping period is the one found at the first lowering (the one the core saved
//     when it runs at its reconnect cadence). Before the core has set any (the load after the
//     FIRST connect: rdb.q sets its period after it, and only when none is set) it is
//     .rdb.q.housekeepingMs, the core's default.
// The other timer entries run at the pace meanwhile, as they do at the reconnect cadence.
.rdb.q.idbPaceMs:250|min (1000; .rdb.q.idbAckMs; @[value; `.rdb.tpReconnectMs; 2000]);
.rdb.q.housekeepingMs:60000;
.rdb.q.i.paceBase:0N;                  / the housekeeping period this extension lowered; null while it has not
.rdb.q.i.period:{[] `long$system"t"};  / seams
.rdb.q.i.setPeriod:{[ms] system"t ",string ms;};
// @desc 1b while the timer has something of the IDB's to time
.rdb.q.i.idbBusy:{[] .rdb.q.idbStale or $[count .rdb.q.idbWait; not .rdb.q.idbWait`late; 0b]};
// @desc Lower the timer period while .rdb.q.i.idbBusy, hand it back when not (see above).
// Called whenever that changes for the worse and at the end of every .rdb.q.idbTick.
.rdb.q.i.pace:{[]
    cur:.rdb.q.i.period[];
    core:@[value; `.rdb.i.tpTimerSaved; 0N];          / not null: the core runs at its reconnect cadence and restores this period itself
    if[.rdb.q.i.idbBusy[];
        if[(0<cur) and cur<=.rdb.q.idbPaceMs; :()];
        if[null .rdb.q.i.paceBase; .rdb.q.i.paceBase:$[not null core; core; 0<cur; cur; .rdb.q.housekeepingMs]];
        .rdb.q.i.setPeriod .rdb.q.idbPaceMs;
        :()];
    if[null .rdb.q.i.paceBase; :()];
    base:.rdb.q.i.paceBase; .rdb.q.i.paceBase:0N;
    if[not null core; .rdb.q.i.setPeriod @[value; `.rdb.tpReconnectMs; 2000]; :()];
    .rdb.q.i.setPeriod base;
    if[null @[value; `TP_H; 0i]; @[value; (`.rdb.i.tpFastOn; ::); {[e]}]];
 };

// @desc Tell the IDB the current day is `d` (it serves that day's flushed rows only and
// ignores a date at or before its own). An IDB that cannot be told is a warning: it finds the
// day itself when it starts, and is told again from the timer when it answers.
.rdb.q.tellIdb:{[d]
    if[null d; :()];
    @[.rdb.q.idbSend; (`.idb.setDate; d); {[d;e] .rdb.q.i.idbMissed[]; .log.warn[("Could not tell the IDB the day is %s: %s"; string d; e)]}[d]];
 };

// @desc Have the IDB load every committed int-partition of `d` that ends at or below index `i`
// (idempotent there), and confirm it: (`.idb.loadAckTo; `.rdb.idbAck; d; i; id), asynchronous.
// This RDB has just decided NOT to hold the messages below `i` because the names on disk say
// they are flushed; the WDB normally loads a partition into the IDB itself right after the
// rename, but one that died between the two (or whose TP restarted) has not, and those rows
// would be on neither tier until it returns. NOT waited for: this runs inside the tickerplant
// connect handshake, and the rdb tier must go on serving whatever the IDB does. Until the IDB
// has loaded them (milliseconds when it is well; .rdb.idbAck confirms it) those rows are on no
// tier — only in the cases above, where the IDB did not have them already. A load that is not
// confirmed within .rdb.q.idbAckMs is a warning and a count; an IDB that cannot be reached is a
// warning and is asked again from the timer.
.rdb.q.loadIdb:{[d;i]
    if[(null d) or not i>0; :()];
    id:.rdb.q.idbSeq+:1;
    r:@[{.rdb.q.idbSend x; 1b}; (`.idb.loadAckTo; `.rdb.idbAck; d; i; id); {[e] e}];
    if[not r~1b;
        .rdb.q.idbWait:();
        .rdb.q.i.idbMissed[];
        .log.warn[("Could not have the IDB load the int-partitions of %s up to index %d (it loads them when it starts, and is asked again when it answers): %s"; string d; i; r)];
        :()];
    .rdb.q.idbWait:`id`date`idx`deadline`late!(id; d; i; .rdb.q.now[]+1000000*.rdb.q.idbAckMs; 0b);
    .rdb.q.i.pace[];                                  / the timer must come round at the deadline, not at the next housekeeping tick
 };

// @desc The IDB's confirmation of a load (async, from .idb.loadAckTo): `r` is what .idb.load
// returned there. A confirmation of a load that is no longer the one waited for is ignored.
.rdb.idbAck:{[id;r]
    if[(0=count .rdb.q.idbWait) or not id~.rdb.q.idbWait`id; :()];
    w:.rdb.q.idbWait; .rdb.q.idbWait:();
    $[r~`ok;
        if[w`late; .log.info[("The IDB has now loaded the int-partitions of %s up to index %d"; string w`date; w`idx)]];
        .log.warn[("The IDB answered %s to the load of %s up to index %d: the idb tier is behind until its next load"; .Q.s1 r; string w`date; w`idx)]];
 };

// @desc From the timer. A load the IDB has not confirmed within .rdb.q.idbAckMs is reported
// once (the connection is kept: a hung IDB processes the message when it resumes). An IDB that
// missed a message (it could not be reached, or the connection closed under a load) is told the
// day and the load again, once per .rdb.q.idbRetryMs. Both bounds hold to within
// .rdb.q.idbPaceMs: the timer runs at that period while either is pending (.rdb.q.i.pace).
.rdb.q.idbTick:{[] .rdb.q.i.idbWork[]; .rdb.q.i.pace[];};
.rdb.q.i.idbWork:{[]
    now:.rdb.q.now[];
    if[count w:.rdb.q.idbWait;
        if[(not w`late) and now>=w`deadline;
            .rdb.q.idbWait[`late]:1b; .rdb.q.idbLate+:1;
            .log.warn[("The IDB has not confirmed the load of %s up to index %d within %d ms (hung, or busy): this RDB serves on; the rows below that index it does not have yet are on no tier until it answers"; string w`date; w`idx; .rdb.q.idbAckMs)]]];
    if[(not .rdb.q.idbStale) or null .rdb.tpDate; :()];
    if[(not null .rdb.q.idbTried) and now<.rdb.q.idbTried+1000000*.rdb.q.idbRetryMs; :()];
    .rdb.q.idbTried:now;
    r:@[{.rdb.q.idbSend x; 1b}; (`.idb.setDate; .rdb.tpDate); {[e] e}];
    if[not r~1b; :()];
    .rdb.q.idbStale:0b;
    if[not .rdb.q.desync; .rdb.q.loadIdb[.rdb.tpDate; .rdb.q.shed]];
    .log.info[("The IDB was told the day (%s) and what is flushed (index %d) again"; string .rdb.tpDate; .rdb.q.shed)];
 };
.timer.funcs[`rdbIdb]:.rdb.q.idbTick;
// The IDB's connection closing: a load it had not confirmed is asked again when it is back.
.hooks.pc[`rdbIdb]:{[h]
    if[not h~.rdb.q.idbH; :()];
    .rdb.q.idbH:0Ni;
    if[count .rdb.q.idbWait; .rdb.q.idbWait:(); .rdb.q.i.idbMissed[]];
 };

// After every connect + replay: release the held days the WDB has closed meanwhile, tell the
// IDB the day, and make sure it serves what this RDB did not take into memory. Neither is
// waited for.
.rdb.hooks.afterReplay[`query]:{[]
    closed:`date$(),.rdb.q.info[]`closed;
    .rdb.eodConfirmed each asc key[.rdb.held] inter closed;
    .rdb.q.idbWait:();
    .rdb.q.tellIdb .rdb.tpDate;
    .rdb.q.loadIdb[.rdb.tpDate; .rdb.q.shed];
 };

// After the hold (or the clear): the cut table belongs to the closed day. An end of day for an
// older date (a hold saved or released by hand) leaves the current day's cuts alone.
.rdb.hooks.eod[`query]:{[x]
    if[.rdb.tpDate=x+1;
        .rdb.q.cuts:(`long$())!(); .rdb.q.shed:0; .rdb.q.desync:0b;
        .rdb.q.idbWait:()];                       / a load of the closed day is not waited for any more
    .rdb.q.tellIdb .rdb.tpDate;
 };

.metrics.collectors[`rdbQuery]:{[]
    raze (
        .metrics.g[`rdb_eod_hold_bytes;      "Bytes held in memory across the closed days awaiting the WDB's confirmation.";.rdb.q.holdBytes[]];
        .metrics.g[`rdb_eod_hold_max_bytes;  "Cap on those held tails (RDB_EOD_HOLD_MAX_MB).";.rdb.q.capBytes[]];
        .metrics.c[`rdb_eod_hold_shed_rows_total; "Held rows dropped because the hold was over its cap.";.rdb.q.holdShed];
        .metrics.g[`rdb_cut_pending;         "Cuts recorded and not yet confirmed by the WDB.";count .rdb.q.cuts];
        .metrics.g[`rdb_shed_index;          "Message index below which this RDB holds nothing of the current day.";.rdb.q.shed];
        .metrics.c[`rdb_unknown_cuts_total;  "Sheds for a cut this RDB never recorded, above its shed point.";.rdb.q.unknown];
        .metrics.c[`rdb_idb_load_late_total; "Loads this RDB asked of the IDB that were not confirmed in time.";.rdb.q.idbLate];
        .metrics.g[`rdb_idb_stale;           "1 while the IDB missed a message from this RDB and is to be told again.";.rdb.q.idbStale];
        .metrics.g[`rdb_cut_desync;          "1 if the flush point was beyond the tickerplant log at the last replay (nothing is shed).";.rdb.q.desync]
    )
 };

.log.info[("Query role [%s] | sheds by message index on the WDB's cuts | end-of-day hold capped at %d MB | never a saver"; string .rdb.role; .rdb.q.holdMaxMb)];
