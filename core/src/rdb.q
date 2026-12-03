// core/src/rdb.q - Realtime Database Process
//
// Subscribes to the Tickerplant (with exponential-backoff retry) for every table in the
// catalog's streaming list, holds today's data in memory, and writes it down to the HDB
// partition on `.u.end[date]`. If the TP is unreachable after all retries, schemas are loaded
// from -schemaDir so the process stays alive (empty tables) and retries every TP_RECONNECT_MS
// (default 2000 ms) until the TP is back.
//
// Roles (-role, default leader):
//   leader    asks to own the end-of-day save: saves and tells every -hdbPort peer to reload
//             (MAIN_FLAG=1b); end-of-day priority 0
//   follower  registers as non-leader (priority 100); clears memory at EOD, or holds the day
//             until the leader confirms the save when the TP fences end of day (below)
//   query     a query-only RDB under a standalone saver (intraday-writedown's WDB): serves the
//             rdb tier, never saves, never elected (priority null); the component's -ext file
//             (rdb-query.q) sheds rows by the saver's cuts and caps the end-of-day hold
//   <other>   component-defined — the component's -ext file reassigns .rdb.eod and registers
//             its hooks; priority null (never elected) unless the extension or the operator
//             sets one
//
// Leadership. The TP's registry (.u.RDB_CONNECTIONS) is authoritative. The connect handshake
// sends the role and the end-of-day priority (-eodPriority n, else RDB_EOD_PRIORITY_<procName>,
// else RDB_EOD_PRIORITY, else the role default: lower wins, null = ineligible) and takes
// MAIN_FLAG from the flag the TP recorded. A core TP records the flag asked for; query-scaling's
// tp-ext.q elects by (priority, name, handle) among the RDBs that announced readiness
// (`.u.rdbReady`, sent once the tplog replay succeeded: .rdb.replayOk) and flips MAIN_FLAG
// remotely. The configuration is static, so a TP restart re-derives the same leader. Every RDB
// keeps the HDB reload list (-hdbPort, .rdb.addHdb) and announces it to a TP that can use it,
// so a promoted follower can be handed the union of every list and reload every HDB serving
// the root.
//
// End of day. A core TP sends `.u.end[date]`: the leader saves (.rdb.eod), everyone else
// clears (.rdb.eodClear). A fencing TP (tp-ext.q) sends `.u.endAs[date;isLeader]` instead: the
// flag comes from the TP's decision, the leader saves and confirms with `.u.eodAck`, and the
// others HOLD the closing day's tables in memory (.rdb.held[date]) — new rows keep flowing
// into the emptied live tables — until the TP relays `.u.eodConfirmed[date]`. If the leader
// fails or dies before confirming, the TP tells the next leader `.u.endAs[date;1b]` and it
// saves from its held snapshot. Held rows are never dropped silently: RDB_EOD_ACK_TIMEOUT_MS
// (default 300000) only bounds how long the wait is quiet (then errors and the
// rdb_eod_unconfirmed metric); `.rdb.eodConfirmed[date]` by hand clears a hold the operator has
// verified on disk, `.u.endAs[date;1b]` by hand saves it.
//
// The save. The RDB writes as the writer role `rdb (.part.setRole) and saves only the tables
// the catalog gives that role (.catalog.owned; none when a component's saver owns the persisted
// tables: .rdb.eod then refuses). The day's tables are built aside under <HDB_DIR>/stage$ and
// committed by rename (core/utils/part.q: .part.begin / .part.end, each table marked with an
// `.owner` file), the other partitioned tables get empty stubs, and the date's closure record
// (<HDB_DIR>/closed$/<date>, .part.close) is written last: it is what "this day is saved" means
// to the log rotation and to a batch loader acting as a delegate. A segmented root (par.txt)
// keeps the in-place .Q.dpft, with a warning. On its first connect a saving RDB also closes
// the dates an older stack left on disk (.part.migrate).
//
// q core/src/rdb.q -p $RDB_PORT -tpPort $TICK_PORT -hdbPort $HDB_PORT [$HDB_N_PORT ...] \
//                  -tplogDir $TPLOG_DIR -hdbDir $HDB_DIR [-role leader] [-eodPriority n] \
//                  [-noPersist 1] -procName RDB
//
// Extension points for components:
//   .rdb.eod                 the LEADER's end-of-day action (save + reload the HDBs); reassign
//                            to replace the default save. Called only on the leader: the
//                            follower action is .rdb.eodClear (and the hold under a fencing TP)
//   .rdb.eodClear[]          clear every root table, keep `g#sym — the follower action
//   .rdb.hooks.eod           name -> {[date] ...} run after the role's action
//   .rdb.hooks.afterReplay   name -> {[] ...} run after every successful TP connect + replay
//   .rdb.fillPartitions[root] give every date partition every catalog-partitioned table (empty
//                            stubs where missing); a replacement .rdb.eod calls it after writing
//                            and before telling the HDBs to reload
//   .rdb.eodPriority         the end-of-day priority this RDB announces (long, 0N ineligible);
//                            an extension may set it when .rdb.i.priorityPinned is 0b
//   .rdb.tpDate              the TP's current date (from the handshake, advanced at end of day)
//   .rdb.tpInfo              what the TP's extension said about this subscription in the connect
//                            handshake (`.u.subInfo[procName;spec]`, the handshake's sixth
//                            element); () from a TP without one. Set before .u.rep runs, so an
//                            extension that wraps .u.rep reads it during the replay
//   .u.rep                   the replay; an extension may wrap it (keep the core one and call it)
//   .ra.extend[]             called after the definitions below, before the first TP connect
//
// TP_RECONNECT_MS (env, default 2000): reconnect cadence while the TP is unreachable — the
// housekeeping period is lowered to it on disconnect and restored on reconnect.

if[not "w"=first string .z.o;system "sleep 1"];

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing RDB"];

// @desc Role and the live leader flag (MAIN_FLAG may be flipped remotely by the TP's election)
.rdb.role:`$$[`role in key CLI_ARGS; first CLI_ARGS[`role]; "leader"];
MAIN_FLAG:.rdb.role=`leader;
.log.info[("RDB role [%s]"; string .rdb.role)];

// @desc End-of-day priority announced to the TP (lower number wins; 0N = never elected).
// -eodPriority n, else env RDB_EOD_PRIORITY_<procName>, else env RDB_EOD_PRIORITY, else the
// role default (leader 0, follower 100, anything else null — a component extension may set
// its own when .rdb.i.priorityPinned is 0b, as intraday-writedown's does).
.rdb.i.priorityPinned:0b;
.rdb.eodPriority:{[role]
    v:$[`eodPriority in key CLI_ARGS; "J"$first CLI_ARGS`eodPriority; 0Nj];
    if[null v; v:"J"$getenv `$"RDB_EOD_PRIORITY_",.ra.procName];
    if[null v; v:"J"$getenv`RDB_EOD_PRIORITY];
    .rdb.i.priorityPinned::not null v;
    $[not null v; v; role=`leader; 0j; role=`follower; 100j; 0Nj]
    }[.rdb.role];
.log.info[("RDB end-of-day priority [%s]%s"; $[null .rdb.eodPriority; "ineligible"; string .rdb.eodPriority]; $[.rdb.i.priorityPinned; " (pinned)"; ""])];

// @desc The TP's current date, from the connect handshake and advanced by one at every end of
// day; null until the first connect. Extensions that stage data by day read it.
.rdb.tpDate:0Nd;

// @desc 1b once the tplog replay of the current connection succeeded (set by .u.rep; 0b after
// a failed or skipped replay). Readiness is announced to the TP only when it is 1b, so an RDB
// that lost the morning is never elected to save the day.
.rdb.replayOk:0b;

// @desc How long (ms) a held end of day waits quietly for the leader's confirmation before the
// wait is reported as an error (RDB_EOD_ACK_TIMEOUT_MS, default 300000). The hold is never
// dropped by the timeout.
.rdb.eodAckTimeoutMs:{v:"J"$getenv`RDB_EOD_ACK_TIMEOUT_MS; $[null v; 300000; 0|v]}[];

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

// @desc Which tables the EOD writedown handles: catalog persisted tables (streaming AND
// partitioned) that hold rows, or whose partition does not exist yet. An empty table is
// never written over a partition another writer (batch, document ingest) already created —
// that silently truncated it. Genuinely-empty realtime partitions are still created, as
// kdb-tick expects, so queries don't hit a missing table dir: .rdb.i.hdpf makes those as stubs
// (.part.stub, build aside and rename), never as a write in place, because another writer may
// create the same <date>/<table> between this check and the write.
.rdb.i.eodTables:{[dt]
    cand:.catalog.persisted[] inter tables`.;
    keep:cand where {[dt;t] (0<count value t) or not .rdb.i.partExists[dt;t]}[dt] each cand;
    skipped:cand except keep;
    if[count skipped;
        .log.warn[("EOD: not writing %d empty table(s) over existing partitions: %s";
            count skipped; "," sv string skipped)]];
    keep
 };

// The partition primitives (.part.stub / .part.scan / .part.fillFrom / .part.begin / .part.end
// / .part.close) are core/utils/part.q, loaded by main.q; the guard covers a core whose main.q
// predates that. .rdb.fillPartitions repeats the load when it finds them missing, for a process
// that took the function without running this file top to bottom (the unit suites extract
// definitions); it resolves the core the way this file's first lines do.
if[not `stub in key `.part; .ra.load .ra.corePath"utils/part.q"];

// This process writes HDB partitions as the role `rdb.
.part.setRole`rdb;

// @desc The tables this RDB may save: what the catalog gives the role `rdb (the persisted
// tables by default; none when a component's saver claims them).
.rdb.i.owned:{[] .part.i.owned`rdb};

// @desc Create the HDB sym file when this RDB is a writer of the root: it persists and its role
// owns at least one table (the launcher's ra_ensure_sym did it already on every launch path;
// this covers a start by hand). An RDB that never writes the HDB (-noPersist, or a query RDB
// under a component's saver, whose role owns nothing) does not touch the root: it may have it
// mounted read-only, or not at all, and must not leave a stray sym in whatever directory
// -hdbDir names there. Returns `created | `exists | `skipped | `failed.
.rdb.i.ensureSym:{[]
    if[NO_PERSIST or 0=count .rdb.i.owned[]; :`skipped];
    @[.part.ensureSym; .rdb.hdbDir; {.log.error["HDB sym file: ",x]; `failed}]
 };
.rdb.i.ensureSym[];

// @desc Give every partition under `root` every catalog-partitioned table that any partition
// already holds, as an empty splay where one is missing — the catalog-aware form of .Q.chk. The
// HDB takes its table list from the LAST partition, so a date written by one writer only (a
// batch load of one table, a document-ingest date, an EOD that skipped an empty table) breaks
// every query on the missing tables with "./<date>/<table>. OS reports: No such file" as soon as
// another partition carries them. A stub is built aside and renamed into place only where
// nothing exists (core/utils/part.q): an existing table dir is never modified and its .d never
// rewritten, so a writer's first write of the same date cannot be damaged, and losing that race
// is not an error. A stub's schema is the latest partition's readable copy of that table. Table
// dirs the catalog does not list are left alone and reported. The sym file is not touched
// (stubs are empty, already-enumerated columns). Called by every EOD path after its own writes
// and before the HDBs are told to reload; one `key` per partition, so it is cheap at any
// partition count. Returns the (part; tab) pairs created. A segmented root (par.txt) is filled
// segment by segment.
//
// @param root    {symbol|string}  HDB root (hsym or path)
.rdb.fillPartitions:{[root]
    if[not `stub in key `.part;
        system"l ",$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"],"/utils/part.q"];
    none:([] part:`symbol$(); tab:`symbol$());
    sc:.part.scan root;
    if[0=count sc; :none];
    seen:distinct raze sc`tabs;
    if[count stray:seen except .catalog.partitioned;
        .log.warn[("fillPartitions: %d non-catalog table dir(s) in partitions, not propagated: %s"; count stray; "," sv string stray)]];
    @[.part.sweep[;.part.staleMin]; root; {}];
    pairs:.part.fillFrom[sc; .catalog.partitioned];
    if[0=count pairs; .log.debug["fillPartitions: every partition carries every partitioned table"]; :none];
    .log.info[("fillPartitions: wrote %d empty table dir(s) across %d partition(s): %s"; count pairs;
        count distinct pairs`part; ", " sv {string[x`part],"/",string x`tab} each pairs)];
    pairs
 };

// @desc The empty partition of an in-memory table with no rows today, as a stub with the
// layout .Q.dpft gives it (the parted field first and `p#, every symbol column enumerated;
// nothing is appended to the sym file for zero rows), built aside and renamed in only if
// <dir>/<pt>/<t> does not exist. Returns `created or `exists.
.rdb.i.eodStub:{[dir;pt;fld;t]
    e:fld xcols flip {`#x} each flip 0#value t;
    .part.stub[dir; pt; t; @[.Q.en[dir] e; fld; `p#]]
 };

// @desc Tell the paired HDB to reload (skipped when it is not listening).
.rdb.i.reloadHdb:{[h] if[h:@[hopen;h;0]; h"\\l ."; hclose h];};

// @desc The end-of-day save of `tabs` under partition `pt`, built aside and committed by rename
// (core/utils/part.q). Tables with rows are written under a .part.begin build (enumerated, the
// parted field first, sorted and `p#: the layout .Q.dpft gives) and go live through .part.end,
// which marks each with `.owner` and, on a new date, exposes the whole date in one rename; the
// live tables are emptied only after that commit, so a failed save keeps every row in memory.
// Tables with no rows get an empty partition as a stub; the partitions the HDB will see are
// filled; the closure record is written last (a record that is already complete is left as it
// is). A table whose directory a batch delegate rewrote is not replaced: it is reported and
// listed in the record's `skipped`. Returns .part.end's `committed`skipped dictionary.
.rdb.i.save:{[dir;pt;fld;tabs]
    n:count each value each tabs;
    full:(tabs where n>0) idesc n where n>0;
    res:`committed`skipped!(`symbol$(); `symbol$());
    if[count full;
        staged:.part.begin[dir;pt];
        r:.[{[dir;staged;fld;full]
                {[dir;staged;fld;t] (` sv staged,t,`) set @[fld xasc fld xcols .Q.en[dir] 0!value t; fld; `p#]; .part.touch staged}[dir;staged;fld] each full; 1b};
            (dir;staged;fld;full); {x}];
        if[not r~1b; .part.abort staged; 'r];
        res:.part.end[dir;pt;staged;()!()];
        if[count res`skipped;
            .log.warn[("EOD: %d table(s) of %s were rewritten by a batch delegate and were not replaced: %s"; count res`skipped; string pt; "," sv string res`skipped)]];
        @[`.;;0#] each full];
    {[dir;pt;fld;t] .[.rdb.i.eodStub; (dir;pt;fld;t);
        {[t;e] .log.error[("EOD: empty partition for [%s] not created (HDB queries on this date may error): %s"; string t; e)]}[t]]}[dir;pt;fld] each tabs where n=0;
    @[{.rdb.fillPartitions x}; dir; {.log.error["EOD: partition fill failed (HDB queries on this date may error until the next fill): ",x]}];
    $[.part.complete[dir;pt];
        .log.info[("EOD: %s already has a complete closure record; left as it is"; string pt)];
        .[.part.close; (dir; pt; `rows`skipped!(tabs!n; res`skipped));
            {[pt;e] .log.error[("EOD: the tables of %s are on disk but its closure record was not written (the log rotation keeps that day's tplog and a batch delegate is refused until it is): %s"; string pt; e)]}[pt]]];
    res
 };

// @desc .Q.hdpf restricted to an explicit table list, in place: tables with rows are saved
// largest first (dpft then clear); tables with no rows get an empty partition as a stub; then
// the partitions the HDB will see are filled and the paired HDB is told to reload. Kept for a
// segmented root (par.txt), where a build aside could sit on another filesystem than the
// partition; every other root saves through .rdb.i.save.
.rdb.i.hdpf:{[h;dir;pt;fld;tabs]
    n:count each value each tabs;
    full:(tabs where n>0) idesc n where n>0;
    / a legacy stub the rows were written over in place keeps its marker: remove it, the directory holds data now
    {[dir;pt;fld;t] .Q.dpft[dir;pt;fld;t]; @[hdel; ` sv .Q.par[dir;pt;t],`.stub; {}]; @[`.;t;0#]}[dir;pt;fld] each full;
    {[dir;pt;fld;t] .[.rdb.i.eodStub; (dir;pt;fld;t);
        {[t;e] .log.error[("EOD: empty partition for [%s] not created (HDB queries on this date may error): %s"; string t; e)]}[t]]}[dir;pt;fld] each tabs where n=0;
    @[{.rdb.fillPartitions x}; dir; {.log.error["EOD: partition fill failed (HDB queries on this date may error until the next fill): ",x]}];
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

// @desc Async send to the TP (message as a list for `value`), flushed; 0b when disconnected.
// The one seam through which this file talks to the TP outside the handshake, so a unit suite
// records the messages instead of needing a handle.
.rdb.i.tpSend:{[msg] if[null TP_H; :0b]; neg[TP_H] msg; neg[TP_H][]; 1b};

// @desc The TP functions the connect handshake found (`rdbHdbs`rdbReady`eodAck inter key `.u):
// what this TP can consume. Empty until the first connect.
.rdb.i.tpCaps:`symbol$();

// @desc Tell the TP which HDBs this RDB reloads at EOD, as (procName; hosts; ports). Sent only
// to a TP whose extension defines `.u.rdbHdbs[pn;hosts;ports]` (query-scaling's hands a
// promoted follower the union of every announced list); a core TP never sees it.
.rdb.i.announceHdbs:{[]
    if[null TP_H; :()];
    if[not `rdbHdbs in .rdb.i.tpCaps; :()];
    .rdb.i.tpSend (`.u.rdbHdbs; .ra.procName; .rdb.hdbHosts; CLI_ARGS[`hdbPort]);
 };

// @desc The root tables that carry `g#sym (the ones the RDB ingests into)
.rdb.i.gTables:{[] t:tables`.; t where `g=attr each t@\:`sym};

// @desc Is persisted table `t`, which this RDB's role does not own, saved by its owner? 1b when
// the catalog says its owning role is a saver (.catalog.saver: a role that receives the stream
// and writes the day down, as intraday-writedown's `wdb does). .catalog.validate refuses any
// other owner of a persisted table at start-up, so 0b is seen only with a catalog that was not
// validated or predates the rule; the rows are then kept, never dropped.
.rdb.i.ownerSaves:{[t] $[`saver in key `.catalog; 1b~.catalog.saver .part.i.owner t; 0b]};

// @desc The LEADER's end-of-day action. Default: save the tables of `.rdb.i.eodTables` that the
// role `rdb owns under the date partition (.rdb.i.save: built aside, committed by rename, closure
// record last), re-apply `g#sym`, and reload every HDB peer. Called only when this RDB owns the
// save (MAIN_FLAG, not -noPersist); followers run .rdb.eodClear instead. An RDB whose role owns
// no table refuses (a signal: the rows stay in memory and the save is reported as failed) —
// with a component's saver attached no RDB ever saves. A persisted table another role owns is
// emptied without being saved only when that role is a saver (.rdb.i.ownerSaves: it has the rows
// from the stream); otherwise its rows are kept in memory and reported as an error at every end
// of day, because emptying them would lose the only copy. Components may reassign this — a
// replacement must leave the tables empty.
//
// @param x       {date}      Partition date to write under
.rdb.eod:{[x]
    t:.rdb.i.gTables[];
    own:.rdb.i.owned[];
    if[0=count own;
        '"ownership: the role rdb owns no table in the catalog (another role saves the persisted tables), so this RDB does not save ",string x];
    .log.info["Running EOD save"];
    tabs:.rdb.i.eodTables[x] inter own;
    $[`par.txt in key `:.;
        [.log.warn["EOD: segmented HDB root (par.txt): saving in place with .Q.dpft (no build aside, no .owner markers, no closure record)"];
         .rdb.i.hdpf[.tls.dial[first .rdb.hdbHosts; .u.x 1]; `:.; x; `sym; tabs]];
        [.rdb.i.save[`:.; x; `sym; tabs];
         .rdb.i.reloadHdb .tls.dial[first .rdb.hdbHosts; .u.x 1]]];
    / persisted tables another role owns are not this RDB's to save. They are emptied only when
    / that owner is a saver, which has the same rows from the stream; any other owner has nothing
    other:(.catalog.persisted[] inter tables`.) except own;
    sav:other where .rdb.i.ownerSaves each other;
    @[`.;;0#] each sav;
    if[count lost:(other except sav) where 0<count each value each other except sav;
        .log.error[("EOD: %d row(s) of %s NOT saved and NOT cleared: table(s) [%s] are persisted but owned by role(s) [%s], which do not save the stream. This RDB saves only what the role rdb owns. The rows stay in memory (they are the only copy); fix the ownership in the catalog (core/utils/catalog.q, Savers)";
            sum count each value each lost; string x; "," sv string lost; "," sv string distinct .part.i.owner each lost)]];
    @[;`sym;`g#] each t;
    @[;"system \"l .\"";{[e] .log.warn["HDB peer reload failed: ",e]}] each .rdb.hdbPeers[];
 };

// @desc The FOLLOWER's end-of-day action: empty every ingest table, keep `g#sym.
.rdb.eodClear:{[] t:.rdb.i.gTables[]; @[`.;t;@[;`sym;`g#]0#];};
.rdb.hooks.eod:()!();
.rdb.hooks.afterReplay:()!();

// @desc What the TP's extension returned for this subscription in the connect handshake
// (`.u.subInfo[procName;spec]`); () from a TP that has none. Set before the replay.
.rdb.tpInfo:();

// @desc Once per process, after the first successful handshake of an RDB that saves: close the
// dates an older stack left in the HDB (core/utils/part.q .part.migrate; a no-op once the root
// carries its marker). Keyed on the TP's date, never the calendar.
.rdb.i.migrated:0b;
.rdb.i.migrate:{[]
    if[.rdb.i.migrated or NO_PERSIST or (null .rdb.tpDate) or 0=count .rdb.i.owned[]; :()];
    r:@[{.part.migrate[hsym `$.rdb.hdbDir; `; x]}; .rdb.tpDate;
        {.log.error["HDB migration (closure records for the dates already on disk) failed, retried at the next connect: ",x]; `failed}];
    if[not r~`failed; .rdb.i.migrated::1b];
 };

// @desc Days held in memory under a fencing TP: date -> (table -> rows), the closing day's
// snapshot a follower keeps until the leader confirms the save (.rdb.eodConfirmed) or this RDB
// is told to save it itself (.u.endAs[date;1b]). Never dropped by a timeout.
.rdb.held:(`date$())!();
.rdb.heldSince:(`date$())!`timestamp$();

// @desc Hold the closing day: snapshot every ingest table with rows under `x`, then empty the
// live tables so the new day's rows go into fresh tables. A date already held is left as it is
// (the live tables then belong to the next day); a second unconfirmed day is an error, not a
// drop.
.rdb.eodHold:{[x]
    if[x in key .rdb.held;
        .log.error[("EOD for %s is already held and unconfirmed: keeping the first snapshot, the live tables were not touched"; string x)]; :()];
    if[count key .rdb.held;
        .log.error[("EOD for %s: a previous end of day (%s) is still unconfirmed by the TP; a second day is now held in memory — check the leader RDB and the HDB, then .rdb.eodConfirmed[date] or .u.endAs[date;1b] on this RDB";
            string x; "," sv string key .rdb.held)]];
    t:.rdb.i.gTables[]; t@:where 0<count each value each t;
    / Rebuilt item by item, never `.rdb.held[x]:...`: q stores same-keyed dictionaries as a table,
    / so after one held day the values are a table with that day's tables as its columns (and stay
    / one, empty, once the day is released). An indexed assign of a day with MORE tables then
    / signals 'mismatch (the end of day aborts before .rdb.tpDate advances) and one with FEWER is
    / padded with a null entry.
    k:key .rdb.held; v:(1+count k)#enlist(::); i:0;
    while[i<count k; v[i]:.rdb.held k i; i+:1];
    v[count k]:t!value each t;
    .rdb.held::(k,x)!v;
    .rdb.heldSince[x]:.z.p;
    .rdb.eodClear[];
    .log.warn[("EOD for %s: %d row(s) in %d table(s) held in memory until the leader confirms the save"; string x; sum count each value .rdb.held x; count t)];
 };

// @desc The TP relayed the leader's confirmation for `x`: drop the hold. Also the operator's
// remedy once a held day has been verified on disk.
.rdb.eodConfirmed:{[x]
    if[not x in key .rdb.held; .log.debug[("EOD for %s confirmed; nothing held here"; string x)]; :()];
    n:sum count each value .rdb.held x;
    .rdb.held::.rdb.held _ x; .rdb.heldSince::.rdb.heldSince _ x;
    .log.info[("EOD for %s confirmed by the leader: %d held row(s) released"; string x; n)];
 };
.u.eodConfirmed:{[x] .rdb.eodConfirmed x};

// @desc Date of the last end of day whose save failed (0Nd when none): the rows of that day
// are still in memory (live tables under a core TP, .rdb.held under a fencing one) and must be
// saved by hand (fix the HDB root, then `.u.end[date]` / `.u.endAs[date;1b]` on this RDB).
// Exposed as the rdb_eod_failed metric.
.rdb.eodFailed:0Nd;

// @desc Run the leader action under protection: 1b on success. A failed action is logged as
// an error with the rows it left in memory (they are NOT discarded: they are the only copy)
// and recorded in .rdb.eodFailed.
.rdb.i.runEod:{[x]
    ok:@[{.rdb.eod x; 1b}; x; {[x;e]
        left:tables[`.] where 0<count each value each tables`.;
        .log.error[("END OF DAY SAVE FAILED for %s: %s — %d row(s) of that day are still in memory (%s) and are not on disk; fix the HDB root and run .u.end[%s] on this RDB";
            string x; e; sum count each value each left; "," sv string left; string x)];
        .rdb.eodFailed::x; 0b}[x]];
    if[ok; .rdb.eodFailed::0Nd];
    ok
 };

// @desc Save a held day: install its snapshot as the live tables, run the leader action, then
// put the new day's rows back. On success the hold is dropped; on failure it is kept (the
// snapshot is the only copy) and the live tables still carry only the new day.
.rdb.i.saveHeld:{[x]
    snap:.rdb.held x; t:key snap;
    live:t!value each t;
    .log.warn[("EOD for %s: saving %d held row(s) as the leader"; string x; sum count each value snap)];
    {[t;v] @[`.;t;:;v]}'[t;value snap];
    ok:.rdb.i.runEod x;
    {[t;v] @[`.;t;:;@[v;`sym;`g#]]}'[t;value live];
    if[ok; .rdb.held::.rdb.held _ x; .rdb.heldSince::.rdb.heldSince _ x];
    ok
 };

// @desc The leader's confirmation to a fencing TP, remembered and re-sent at the next connect
// when the TP is unreachable (a TP restarted mid-save still learns the day was saved).
.rdb.i.pendingAck:();
.rdb.i.ack:{[x;ok]
    .rdb.i.pendingAck::(x;ok);
    if[.rdb.i.tpSend (`.u.eodAck; .ra.procName; x; ok); .rdb.i.pendingAck::()];
 };
.rdb.i.resendAck:{[] if[count .rdb.i.pendingAck; if[`eodAck in .rdb.i.tpCaps; .rdb.i.ack . .rdb.i.pendingAck]]};

// @desc Save a day this RDB never held: it connected after that day closed (its replay was the
// next day's log), yet the TP asks it to save the day because nobody else can. The live tables
// belong to the new day and must not be written under `x`. The default has nothing of that
// day and refuses (0b -> a failed ack); a component whose role keeps that day on disk
// may override it. Returns 1b on
// success.
//
// @param x       {date}      The closed day to save
.rdb.eodPast:{[x]
    .log.error[("Asked to save %s but this RDB holds only %s (it connected after that day closed): nothing of %s here — a holder must save it (.u.endAs[%s;1b]) or the operator resolves it on the TP (.u.qs.resolveEod[%s])";
        string x; string .rdb.tpDate; string x; string x; string x)];
    0b
 };
.rdb.i.runPast:{[x]
    ok:@[.rdb.eodPast; x; {[x;e] .log.error[("END OF DAY SAVE FAILED for %s (a day this RDB never held): %s"; string x; e)]; 0b}[x]];
    .rdb.eodFailed::$[ok; 0Nd; x];
    ok
 };

// @desc End of day for date `x`. `fenced` is 1b when the TP decided the leader (.u.endAs) and
// waits for the confirmation; 0b for a core TP's plain .u.end. Leader (MAIN_FLAG, persisting):
// save — from the held snapshot when this RDB holds `x`, through .rdb.eodPast when `x` closed
// before this RDB connected (the live tables are a later day), else from the live tables — and
// confirm when fenced. Follower under a fencing TP: hold. Follower under a core TP, or
// ephemeral: clear. Then the EOD hooks. Advances .rdb.tpDate.
.rdb.i.endOfDay:{[x;fenced]
    .log.info[("Running .u.end for %s as %s%s"; string x; $[MAIN_FLAG;"leader";"follower"]; $[fenced;" (fenced by the TP)";""])];
    past:fenced and (not null .rdb.tpDate) and x<.rdb.tpDate;     / re-issued by the TP for a day that closed before this RDB connected
    ok:$[MAIN_FLAG and not NO_PERSIST;
            $[x in key .rdb.held; .rdb.i.saveHeld x; past; .rdb.i.runPast x; .rdb.i.runEod x];
        fenced and not NO_PERSIST; [.rdb.eodHold x; 1b];
        [.rdb.eodClear[]; 1b]];
    / a fenced leader whose save of the live tables failed: hold what is left under `x`, so the
    / new day's rows do not mix with it (another RDB saves `x`; the confirmation releases this)
    if[fenced and MAIN_FLAG and not ok; if[not past or x in key .rdb.held; .rdb.eodHold x]];
    .rdb.tpDate::max .rdb.tpDate,x+1;
    if[fenced and MAIN_FLAG; .rdb.i.ack[x;ok]];
    .hooks.run[`rdb.eod; .rdb.hooks.eod; x];
    ok
 };

// @desc EOD entry point of a core TP — the role's action by this RDB's own MAIN_FLAG
.u.end:{[x] .rdb.i.endOfDay[x;0b];};

// @desc EOD entry point of a fencing TP: the TP says whether this RDB saves (`ldr`), and the
// save is confirmed back with .u.eodAck.
.u.endAs:{[x;ldr] MAIN_FLAG::ldr; .rdb.i.endOfDay[x;1b];};

// @desc Housekeeping: a held day whose confirmation is overdue is an error every tick (never
// dropped); the operator decides (.rdb.eodConfirmed[date] once verified on disk, or
// .u.endAs[date;1b] to save it here).
.rdb.i.heldOverdue:{[] key[.rdb.heldSince] where (.z.p - value .rdb.heldSince) > 1000000j*.rdb.eodAckTimeoutMs};
.rdb.i.reportHeld:{[]
    {.log.error[("EOD for %s unconfirmed for more than %d ms: %d row(s) still held in memory (the leader never confirmed the save) — verify the partition, then .rdb.eodConfirmed[%s] or .u.endAs[%s;1b] on this RDB";
        string x; .rdb.eodAckTimeoutMs; sum count each value .rdb.held x; string x; string x)]} each .rdb.i.heldOverdue[];
 };
.timer.funcs[`rdbEodHold]:.rdb.i.reportHeld;

// @desc Replay the TP log into root tables, then `cd` into the HDB dir for save-down.
// Replay is trapped: a missing or unreadable tplog logs a warning and the RDB still
// subscribes for live updates (today's earlier rows are lost, the process stays alive) but
// .rdb.replayOk stays 0b, so it does not announce itself as ready to lead.
.u.rep:{
    (.[;();:;].)each x;
    .rdb.replayOk::1b;
    if[null first y;:()];
    .rdb.replayOk::@[{-11!x; 1b};y;{.log.warn["tplog replay skipped: ",x]; 0b}];
    system "cd ",.rdb.hdbDir
 };

// @desc Tickerplant handle — null until `.rdb.connectTP[]` succeeds; cleared on disconnect
TP_H:0N;

// @desc The connect handshake, evaluated ON THE TP in one synchronous call: register (role,
// end-of-day priority, the leader flag asked for), subscribe to the streaming tables, and
// return six things taken at the same instant —
//   0  the .u.sub results (schemas)
//   1  (.u.i; .u.L): the log's message count and file, for the replay
//   2  the leader flag the TP recorded (its registry is authoritative: an electing TP hands
//      the flag out itself, after this RDB has announced readiness)
//   3  the TP's date
//   4  what this TP can consume (`rdbHdbs`rdbReady`eodAck inter key `.u)
//   5  what the TP's extension says about this subscription: `.u.subInfo[procName;spec]` when
//      it defines one (intraday-writedown's: the flush point, the pending cuts, the closed
//      dates), else ()
// It references only the TP's names, never this process's.
.rdb.i.handshake:{[pn;spec]
    .u.regRDB[pn;spec];
    ((.u.sub[;`] each .u.t inter .catalog.streaming); `.u `i`L; .u.RDB_CONNECTIONS[.z.w;`leader]; .u.d; key[`.u] inter `rdbHdbs`rdbReady`eodAck;
     $[`subInfo in key `.u; .u.subInfo[pn;spec]; ()])
 };

// @desc Apply a handshake result: take the leader flag, the TP's date, its capabilities and
// the extension's view (.rdb.tpInfo, set BEFORE the replay so an extension that wraps .u.rep
// reads it there; () from a TP that returned five elements), close the dates an older stack
// left on disk when this RDB saves (.rdb.i.migrate), replay the log, announce readiness to a TP
// that elects, then run .rdb.hooks.afterReplay.
.rdb.i.onHandshake:{[r]
    if[not MAIN_FLAG~r 2;
        .log.warn[("TP registered this RDB as %s (asked for %s): %s"; $[r 2;"leader";"follower"]; $[MAIN_FLAG;"leader";"follower"];
            $[`rdbReady in r 4; "the TP elects the leader once the RDBs announce readiness"; "another RDB already holds the leader role"])];
        MAIN_FLAG::r 2];
    .rdb.tpDate::r 3;
    .rdb.i.tpCaps::(),r 4;
    .rdb.tpInfo::$[5<count r; r 5; ()];
    .rdb.i.migrate[];
    .u.rep . 2#r;
    $[.rdb.replayOk;
        if[`rdbReady in .rdb.i.tpCaps; .rdb.i.tpSend (`.u.rdbReady; .ra.procName)];
        .log.warn["Replay failed: this RDB does not announce readiness and will not be elected to save the day until it reconnects"]];
    .rdb.i.announceHdbs[];
    .rdb.i.resendAck[];
    .hooks.run[`rdb.afterReplay; .rdb.hooks.afterReplay; ::];
 };

// @desc Connect to the TP, perform the handshake (.rdb.i.handshake) and apply it
// (.rdb.i.onHandshake).
//
// @return        {boolean}   1b on success, 0b if the TP was unreachable
.rdb.connectTP:{[]
    h:@[hopen; .tls.dial[.rdb.tpHost; .u.x 0]; {.log.warn["Failed to connect to TP: ",x]; 0N}];
    if[null h; :0b];
    TP_H::h;
    r:h (.rdb.i.handshake; .ra.procName; `role`priority`leader!(.rdb.role; .rdb.eodPriority; MAIN_FLAG));
    .rdb.i.onHandshake r;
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
        .metrics.g[`rdb_eod_priority; "End-of-day priority announced to the TP (lower wins); null when this RDB is never elected.";.rdb.eodPriority];
        .metrics.g[`rdb_replay_ok;    "1 if the tplog replay of the current TP connection succeeded (readiness announced).";.rdb.replayOk];
        .metrics.g[`rdb_eod_held_days; "Closed days held in memory awaiting the leader's confirmation (.rdb.held).";count .rdb.held];
        .metrics.g[`rdb_eod_held_rows; "Rows held in memory across those days.";sum count each raze value each value .rdb.held];
        .metrics.g[`rdb_eod_unconfirmed; "1 if a held day has waited longer than RDB_EOD_ACK_TIMEOUT_MS for the leader's confirmation.";0<count .rdb.i.heldOverdue[]];
        .metrics.g[`rdb_tp_fast_reconnect; "1 while the timer runs at TP_RECONNECT_MS because the TP is unreachable.";.rdb.tpFastReconnect[]];
        $[0=count ts; 0#.metrics.i.schema;
            raze .metrics.gl[`rdb_rows;"Row count of each in-memory table."]'[
                {enlist[`table]!enlist string x} each ts; count each value each ts]]
    )
 };
