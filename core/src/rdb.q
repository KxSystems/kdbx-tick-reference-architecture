// core/src/rdb.q - Realtime Database Process
//
// Subscribes to the Tickerplant (with exponential-backoff retry) for every table in the
// catalog's streaming list, holds today's data in memory, and writes it down to the HDB
// partition on `.u.end[date]`. If the TP is unreachable after all retries, schemas are loaded
// from -schemaDir so the process stays alive (empty tables) and reconnects on a 60s timer.
//
// Roles (-role, default leader):
//   leader    asks to own the end-of-day save: saves and tells every -hdbPort peer to reload
//             (MAIN_FLAG=1b)
//   follower  registers as non-leader; clears memory at EOD; a component's TP hook may
//             promote it by setting MAIN_FLAG
//   <other>   component-defined (e.g. writedown, chained) — the component's -ext file
//             reassigns .rdb.eod and registers its hooks
// The TP's registry (.u.RDB_CONNECTIONS) is authoritative: the connect handshake takes
// MAIN_FLAG from the flag the TP recorded, so a TP extension that keeps one leader per stack
// (query-scaling's tp-ext.q) can register a returning -role leader as a follower. Every RDB
// keeps the HDB reload list (-hdbPort, .rdb.addHdb) and announces it to the TP, so a promoted
// follower can be handed the union of every list and reload every HDB serving the root.
//
// q core/src/rdb.q -p $RDB_PORT -tpPort $TICK_PORT -hdbPort $HDB_PORT [$HDB_N_PORT ...] \
//                  -tplogDir $TPLOG_DIR -hdbDir $HDB_DIR [-role leader] [-noPersist 1] -procName RDB
//
// Extension points for components:
//   .rdb.eod                 the end-of-day action; reassign to replace the default save
//   .rdb.hooks.eod           name -> {[date] ...} run after .rdb.eod
//   .rdb.hooks.afterReplay   name -> {[] ...} run after every successful TP connect + replay
//   .rdb.fillPartitions[root] give every date partition every catalog-partitioned table (empty
//                            stubs where missing); a replacement .rdb.eod calls it after writing
//                            and before telling the HDBs to reload
//   .ra.extend[]             called after the definitions below, before the first TP connect
//
// TP_RECONNECT_MS (env, default 2000): reconnect cadence while the TP is unreachable — the
// housekeeping period is lowered to it on disconnect and restored on reconnect.

if[not "w"=first string .z.o;system "sleep 1"];

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing RDB"];

// @desc Role and the live leader flag (MAIN_FLAG may be flipped remotely by a failover hook)
.rdb.role:`$$[`role in key CLI_ARGS; first CLI_ARGS[`role]; "leader"];
MAIN_FLAG:.rdb.role=`leader;
.log.info[("RDB role [%s]"; string .rdb.role)];

// @desc Ephemeral realtime toggle (-noPersist 1): skip the end-of-day writedown
NO_PERSIST:(`noPersist in key CLI_ARGS) and 1=first "J"$CLI_ARGS[`noPersist];
if[NO_PERSIST; .log.warn["-noPersist set: RDB will NOT write down at EOD (ephemeral realtime)"]];

// @desc Peer addressing — bare ports from the CLI; hosts default to localhost
.rdb.tpHost:.cli.host`tpHost;
.rdb.hdbHosts:.cli.hostList[`hdbHost; count CLI_ARGS`hdbPort];
.u.x:(first CLI_ARGS[`tpPort]; first CLI_ARGS[`hdbPort]);
.rdb.hdbDir:first CLI_ARGS[`hdbDir];

// @desc Standard kdb-tick subscriber upd hook — append rows into the matching root table.
// Only catalog streaming tables are kept (staging tables are the RTE's business); a bad record
// is logged and skipped so one malformed row cannot kill a tplog replay.
//
// @param t       {symbol}    Target table name
// @param x       {table|*}   Rows to insert
upd:{[t;x]
    .log.debug[("[FLOW RDB] upd received | table=%s rows=%d"; string t; $[98h=type x;count x;count first x])];
    if[t in .catalog.streaming;
        @[t insert; x; {[t;e] .log.warn[("Insert failed for [%s]: %s"; string t; e)]}[t]]];
    };

// @desc Does a partition dir already exist on disk for this table/date?
.rdb.i.partExists:{[dt;t]
    p:hsym `$ .rdb.hdbDir,"/",(string dt),"/",string t;
    0<count @[key; p; {()}]
 };

// @desc Which tables the EOD writedown may touch: catalog persisted tables (streaming AND
// partitioned) that hold rows, or whose partition does not exist yet. An empty table is
// never written over a partition another writer (batch, document ingest) already created —
// that silently truncated it. Genuinely-empty realtime partitions are still created, as
// kdb-tick expects, so queries don't hit a missing table dir.
.rdb.i.eodTables:{[dt]
    cand:.catalog.persisted[] inter tables`.;
    keep:cand where {[dt;t] (0<count value t) or not .rdb.i.partExists[dt;t]}[dt] each cand;
    skipped:cand except keep;
    if[count skipped;
        .log.warn[("EOD: not writing %d empty table(s) over existing partitions: %s";
            count skipped; "," sv string skipped)]];
    keep
 };

// @desc Give every date partition under `root` every catalog-partitioned table that any
// partition already holds, writing an empty splay where one is missing — the catalog-aware form
// of .Q.chk. The HDB takes its table list from the LAST partition, so a date written by one
// writer only (a batch load of one table, a document-ingest date, an EOD that skipped an empty
// table) breaks every query on the missing tables with "./<date>/<table>. OS reports: No such
// file" as soon as another partition carries them. Existing table dirs are never touched (the
// intent of .rdb.i.eodTables: never truncate another writer's partition); a stub's schema is
// the latest partition's copy of that table. Table dirs the catalog does not list are left
// alone and reported. The sym file is not touched (stubs are empty, already-enumerated columns).
// Called by every EOD path after its own writes and before the HDBs are told to reload; one
// `key` per partition, so it is cheap at any partition count. Returns the (part; tab) pairs
// written. A segmented root (par.txt) is delegated to .Q.chk.
//
// @param root    {symbol|string}  HDB root (hsym or path)
.rdb.fillPartitions:{[root]
    root:$[-11h=type root; root; hsym `$root];
    none:([] part:`symbol$(); tab:`symbol$());
    ents:(),@[key; root; {`symbol$()}];
    if[`par.txt in ents; .log.warn["fillPartitions: segmented root (par.txt), delegating to .Q.chk"]; .Q.chk root; :none];
    dates:ents where not null "D"$string ents;
    dates:dates where 11h=type each key each ` sv/: root,/:dates;        / directories only
    if[0=count dates; :none];
    have:dates!{[root;d] (),key ` sv root,d}[root] each dates;
    seen:distinct raze value have;
    if[count stray:seen except .catalog.partitioned;
        .log.warn[("fillPartitions: %d non-catalog table dir(s) in partitions, not propagated: %s"; count stray; "," sv string stray)]];
    want:.catalog.partitioned inter seen;
    pairs:raze {[have;want;d] m:want except have d; flip `part`tab!(count[m]#d; m)}[have;want] each dates;
    if[0=count pairs; .log.debug["fillPartitions: every partition carries every partitioned table"]; :none];
    latest:desc dates;
    src:want!{[root;have;latest;t] d:first latest where t in/: have latest; 0!select from 0#get ` sv root,d,t,`}[root;have;latest] each want;
    {[root;src;p] (` sv root,p[`part],p[`tab],`) set src p`tab}[root;src] each pairs;
    .log.info[("fillPartitions: wrote %d empty table dir(s) across %d partition(s): %s"; count pairs;
        count distinct pairs`part; ", " sv {string[x`part],"/",string x`tab} each pairs)];
    pairs
 };

// @desc .Q.hdpf restricted to an explicit table list (largest first, dpft then clear, then fill
// the partitions the HDB will see, then tell the paired HDB to reload).
.rdb.i.hdpf:{[h;dir;pt;fld;tabs]
    tabs:tabs idesc count each value each tabs;
    {[dir;pt;fld;t] .Q.dpft[dir;pt;fld;t]; @[`.;t;0#]}[dir;pt;fld] each tabs;
    @[{.rdb.fillPartitions x}; dir; {.log.error["EOD: partition fill failed (HDB queries on this date may error until .Q.chk runs): ",x]}];
    if[h:@[hopen;h;0]; h"\\l ."; hclose h];
 };

// @desc Additional HDB peers (every -hdbPort after the first) to reload after the EOD save.
// Read live so .rdb.addHdb can widen the list at runtime.
.rdb.hdbPeers:{[] .tls.dial'[1_.rdb.hdbHosts; 1_CLI_ARGS[`hdbPort]]};

// @desc Add an HDB peer to the EOD reload list without a restart. Accepted on every RDB (the
// list is only USED by the leader at EOD, but a follower may be promoted later) and announced
// to the TP.
.rdb.addHdb:{[host;port]
    host:$[10h=abs type host; host; string host]; port:$[10h=abs type port; port; string port];
    if[(host;port) in flip (.rdb.hdbHosts; CLI_ARGS[`hdbPort]); :`exists];
    .rdb.hdbHosts,:enlist host;
    CLI_ARGS[`hdbPort]:CLI_ARGS[`hdbPort],enlist port;
    .log.info[("Added HDB peer %s:%s to the EOD reload list"; host; port)];
    .rdb.i.announceHdbs[];
    `ok
 };

// @desc Tell the TP which HDBs this RDB reloads at EOD, as (procName; hosts; ports). The TP
// consumes it through `.u.rdbHdbs[pn;hosts;ports]` when a component's TP extension defines it
// (query-scaling hands a promoted follower the union of every announced list); a core TP
// ignores the announcement. Async, so a TP without the hook costs nothing.
.rdb.i.announceHdbs:{[]
    if[null TP_H; :()];
    neg[TP_H] ({[pn;hs;ps] if[`rdbHdbs in key `.u; .u.rdbHdbs[pn;hs;ps]]}; .ra.procName; .rdb.hdbHosts; CLI_ARGS[`hdbPort]);
    neg[TP_H][];
 };

// @desc Date of the last end of day whose save failed (0Nd when none): the rows of that day
// are still in memory and must be saved by hand (fix the HDB root, then `.u.end[date]` on this
// RDB). Exposed as the rdb_eod_failed metric.
.rdb.eodFailed:0Nd;

// @desc The end-of-day action. Default: the leader saves `.rdb.i.eodTables` under the date
// partition, re-applies `g#sym`, and reloads every HDB peer; followers and ephemeral RDBs
// clear memory only. Components reassign this (intraday writedown flushes and merges).
//
// @param x       {date}      Partition date to write under
.rdb.eod:{[x]
    t:tables`.; t@:where `g=attr each t@\:`sym;
    $[MAIN_FLAG and not NO_PERSIST;
        [.log.info["Running EOD save"];
         .rdb.i.hdpf[.tls.dial[first .rdb.hdbHosts; .u.x 1]; `:.; x; `sym; .rdb.i.eodTables x];
         @[;`sym;`g#] each t;
         @[;"system \"l .\"";{[e] .log.warn["HDB peer reload failed: ",e]}] each .rdb.hdbPeers[]];
        @[`.;t;@[;`sym;`g#]0#]];
 };
.rdb.hooks.eod:()!();
.rdb.hooks.afterReplay:()!();

// @desc EOD entry point called by the TP — runs the role's action, then the hooks. A failed
// action is logged as an error with the rows it left in memory (they are NOT discarded: they
// are the only copy) and recorded in .rdb.eodFailed; the hooks still run.
.u.end:{[x]
    .log.info[("Running .u.end for %s"; string x)];
    ok:@[{.rdb.eod x; 1b}; x; {[x;e]
        held:tables[`.] where 0<count each value each tables`.;
        .log.error[("END OF DAY SAVE FAILED for %s: %s — %d row(s) of that day are still in memory (%s) and are not on disk; fix the HDB root and run .u.end[%s] on this RDB";
            string x; e; sum count each value each held; "," sv string held; string x)];
        .rdb.eodFailed::x; 0b}[x]];
    if[ok; .rdb.eodFailed::0Nd];
    .hooks.run[`rdb.eod; .rdb.hooks.eod; x];
    };

// @desc Replay the TP log into root tables, then `cd` into the HDB dir for save-down.
// Replay is trapped: a missing or unreadable tplog logs a warning and the RDB still
// subscribes for live updates (today's earlier rows are lost, the process stays alive).
.u.rep:{
    (.[;();:;].)each x;
    if[null first y;:()];
    @[-11!;y;{.log.warn["tplog replay skipped: ",x]}];
    system "cd ",.rdb.hdbDir
 };

// @desc Tickerplant handle — null until `.rdb.connectTP[]` succeeds; cleared on disconnect
TP_H:0N;

// @desc Connect to TP, register as leader/follower, subscribe to the streaming tables, replay
// the log, then run .rdb.hooks.afterReplay.
//
// @return        {boolean}   1b on success, 0b if the TP was unreachable
.rdb.connectTP:{[]
    h:@[hopen; .tls.dial[.rdb.tpHost; .u.x 0]; {.log.warn["Failed to connect to TP: ",x]; 0N}];
    if[null h; :0b];
    TP_H::h;
    / the TP's registry is authoritative for the leader flag: register with the role asked
    / for, take back the flag the TP recorded (a TP extension may demote a second leader)
    r:h ({[pn;ldr]
        .u.regRDB[pn;ldr];
        ((.u.sub[;`] each .u.t inter .catalog.streaming); `.u `i`L; .u.RDB_CONNECTIONS[.z.w;`leader])}; .ra.procName; MAIN_FLAG);
    if[not MAIN_FLAG~r 2;
        .log.warn[("TP registered this RDB as %s (asked for %s): another RDB already holds the leader role"; $[r 2;"leader";"follower"]; $[MAIN_FLAG;"leader";"follower"])];
        MAIN_FLAG::r 2];
    .u.rep . 2#r;
    .rdb.i.announceHdbs[];
    .hooks.run[`rdb.afterReplay; .rdb.hooks.afterReplay; ::];
    .log.info[("Connected to TP at port [%s]"; .u.x 0)];
    1b
    };

// @desc Open a TP connection with exponential backoff + jitter
.rdb.connectTPWithRetry:{[maxRetries]
    i:0;
    connected:0b;
    while[(i < maxRetries) and not connected;
        connected:.rdb.connectTP[];
        if[not connected;
            delay:(0.1 * 2 xexp i) + 0.1 * first 1?1f;
            .log.warn[("TP connect attempt %d/%d failed, retrying in %s ms";i+1;maxRetries;string`long$1000*delay)];
            system"sleep ",string delay;
        ];
        i+:1;
    ];
    connected
    };

// @desc TP reconnect cadence. While the TP handle is lost the housekeeping period (\t) is
// lowered to TP_RECONNECT_MS (default 2000, floor 250) and restored on reconnect, so a TP
// restart costs seconds rather than a 60 s tick. q has one timer: the other entries run at the
// fast cadence meanwhile (the log roller is idempotent, the writedown flush rate-limits itself).
// A period of 0 (timer off) and a period already at or below the cadence are left alone.
.rdb.tpReconnectMs:{v:"J"$getenv`TP_RECONNECT_MS; $[null v; 2000; 250|v]}[];
.rdb.i.tpTimerSaved:0N;
.rdb.i.tpFastOn:{[]
    if[not null .rdb.i.tpTimerSaved; :()];
    cur:system"t";
    if[(0=cur) or cur<=.rdb.tpReconnectMs; :()];
    .rdb.i.tpTimerSaved:cur;
    system"t ",string .rdb.tpReconnectMs;
    .log.info[("TP down: reconnecting every %d ms (housekeeping period %d ms restored on reconnect)"; .rdb.tpReconnectMs; cur)];
 };
.rdb.i.tpFastOff:{[]
    if[null .rdb.i.tpTimerSaved; :()];
    system"t ",string .rdb.i.tpTimerSaved;
    .log.info[("TP back: housekeeping period restored to %d ms"; .rdb.i.tpTimerSaved)];
    .rdb.i.tpTimerSaved:0N;
 };
// @desc 1b while the timer runs at the reconnect cadence
.rdb.tpFastReconnect:{[] not null .rdb.i.tpTimerSaved};

// @desc Reconnection timer — re-establishes the TP subscription when `TP_H` is null
.timer.funcs[`rdbReconnectTP]:{[] if[null TP_H; .rdb.i.tpFastOn[]; if[.rdb.connectTP[]; .rdb.i.tpFastOff[]]]};

// @desc Clear `TP_H` when the tracked TP handle closes and switch to the fast reconnect cadence
.hooks.pc[`rdbTp]:{[h] if[h~TP_H; .log.warn["Lost connection to TP"]; TP_H::0N; .rdb.i.tpFastOn[]]};

// @desc Async query executor used by scatter-gather callers: evaluates `query` and sends the
// result back to the caller asynchronously as (`.qp.collectResult; reqID; src; result).
.db.execAsync:{[reqID;src;query]
    res:@[value; query; {`error`msg!("Query failed";x)}];
    neg[.z.w] (`.qp.collectResult; reqID; src; res); neg[.z.w][];
 };

// @desc Evaluate incoming async messages — required for receiving TP upd calls
.z.ps:{value x};

// ── Extension point ──────────────────────────────────────────────────────
.ra.extend[];

// Initial TP connect — if unreachable after retries, load schemas from -schemaDir so the
// process stays alive with empty tables and the reconnect timer can catch up later.
if[not .rdb.connectTPWithRetry[10];
    .log.warn["TP not available — loading schemas from files"];
    .main.loadDir["Schema"; $[`schemaDir in key CLI_ARGS; first CLI_ARGS[`schemaDir]; getenv`SCHEMA_DIR]];
    .catalog.checkSchemas[tables`.];
    @[;`sym;`g#] each tables`.;
    system "cd ",.rdb.hdbDir
    ];

// 60s housekeeping timer (reconnect, log rollover, etc.) unless an extension set its own
if[not system"t"; system"t 60000"];
// TP unreachable at start: reconnect at the fast cadence straight away
if[null TP_H; .rdb.i.tpFastOn[]];

.log.info[("RDB successfully initialized on port [%s] HDB location [%s]";`long$first system"p";first system"pwd")];

// ── Metrics ──────────────────────────────────────────────────────────────
.metrics.collectors[`rdb]:{[]
    ts:tables[`.];
    raze (
        .metrics.g[`rdb_tp_connected; "1 if TP_H is a live handle.";not null TP_H];
        .metrics.g[`rdb_leader;       "1 if this RDB owns the end-of-day save (MAIN_FLAG).";MAIN_FLAG];
        .metrics.g[`rdb_persist_enabled; "1 unless launched with -noPersist 1.";not NO_PERSIST];
        .metrics.g[`rdb_eod_failed;   "1 if the last end-of-day save failed and that day's rows are still in memory (.rdb.eodFailed).";not null .rdb.eodFailed];
        .metrics.g[`rdb_tp_fast_reconnect; "1 while the timer runs at TP_RECONNECT_MS because the TP is unreachable.";.rdb.tpFastReconnect[]];
        $[0=count ts; 0#.metrics.i.schema;
            raze .metrics.gl[`rdb_rows;"Row count of each in-memory table."]'[
                {enlist[`table]!enlist string x} each ts; count each value each ts]]
    )
 };
