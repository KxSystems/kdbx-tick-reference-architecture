// components/intraday-writedown/src/rdb-writedown.q — RDB extension for -role writedown
//
// Loaded by the core RDB at its extension point (before the first TP connect). Turns the RDB
// into the writedown role: it subscribes and replays like the core RDB, but holds rows only
// until the next flush and never serves queries (the chained RDB does).
//
// Flush flow (every -flushIntvMin minutes):
//   1. cutoff := now - flushIntvMin minutes (UTC time-of-day, same clock as the feed's `time`)
//   2. shed anything already persisted (time < watermark) so re-delivered rows never re-flush
//   3. for each persisted table, write rows where time<cutoff to <IDB_DIR>/today/<i>/<table>/
//   4. drop those rows from memory, persist the watermark atomically, signal the IDB to reload,
//      relay the watermark to the chained RDBs through the TP (.u.broadcastWatermark)
//
// EOD flow (.rdb.eod, called by the core's .u.end):
//   1. flush the remaining in-memory rows as the final int-partition
//   2. merge every int-partition under <IDB_DIR>/today/ into a sorted `p#sym date partition
//   3. clear the staging dir and the watermark; .rdb.fillPartitions so every date partition
//      carries every partitioned table (empty stubs for tables with no rows today and for
//      tables other writers hold on other dates); signal every HDB peer and the IDB to reload
//
// Extra CLI args: -idbDir <dir> -idbPort <port> [-idbHost <host>] -flushIntvMin <minutes>

if[not .rdb.role=`writedown; .ra.fatal["rdb-writedown.q requires -role writedown (got ",string[.rdb.role],")"]];
{if[not x in key CLI_ARGS; .ra.fatal["rdb-writedown.q requires -",string x]]} each `idbDir`idbPort`flushIntvMin;

// The writedown RDB owns persistence: register with the TP as the leader.
MAIN_FLAG:1b;

// @desc IDB endpoint for post-flush `.idb.reload[]` signals
.rdb.idb:.tls.dial[.cli.host`idbHost; first CLI_ARGS[`idbPort]];

// @desc HDB root (hsym) — sym enumeration domain when writing int-partitions
.rdb.hdb:hsym `$.rdb.hdbDir;

// @desc Staging directory (hsym) — root of <idbDir>/today/<i>/<table>/
.rdb.tmp:` sv (hsym `$first CLI_ARGS[`idbDir]),`today;

// @desc Watermark file (hsym) — one timespan: "every row with time < W is persisted to the IDB".
// Lives OUTSIDE today/ so it never inflates the int-partition index.
.rdb.watermarkFile:hsym `$(first CLI_ARGS[`idbDir]),"/.watermark";

// @desc Flush interval in minutes (floored at 1)
.rdb.flushIntv:1|"J"$first CLI_ARGS[`flushIntvMin];

// @desc Tables this role flushes and merges: catalog persisted tables that exist here
.rdb.persistedTables:{[] .catalog.persisted[] inter tables`.};

// @desc Read a splayed table off disk if its directory exists, else return an empty list
.rdb.get:{$[count key x;select from get x;()]};

// @desc Read the persisted flush watermark, or null timespan when nothing has been flushed today
.rdb.readWatermark:{[] @[get; .rdb.watermarkFile; 0Nn]};

// @desc Atomically persist the flush watermark (temp file + rename)
.rdb.setWatermark:{[w]
    tmp:hsym `$(1_string .rdb.watermarkFile),".tmp";
    tmp set w;
    system "mv ",(1_string tmp)," ",1_string .rdb.watermarkFile;
    };

// @desc Drop rows older than `w` from every persisted table (in-memory shed, no disk write).
// Assumes time-ordered insert (drops the first n rows). Re-applies `g#sym`.
.rdb.shedBelow:{[w]
    if[null w; :()];
    {[w;tbl]
        n:sum (value tbl)[`time]<w;
        if[n; @[`.;tbl;n _]; @[tbl;`sym;`g#]]
        }[w] each .rdb.persistedTables[];
    };

// @desc Shed rows already persisted — read the watermark and drop below it (post-replay)
.rdb.applyWatermark:{[] .rdb.shedBelow .rdb.readWatermark[]};

// @desc Fire-and-forget IPC to the IDB to reload its int-partitions (logs, never throws)
.rdb.sigIDB:{[]
    @[{h:hopen x; neg[h]".idb.reload[]"; neg[h][]; hclose h}; .rdb.idb; {.log.warn["IDB signal failed: ",x]}]
    };

// @desc Periodic flush — move rows older than the cutoff to disk as a fresh int-partition
.rdb.flush:{[]
    if[NO_PERSIST; :()];
    cutoff:"n"$.z.p - .rdb.flushIntv * 0D00:01;
    .rdb.shedBelow .rdb.readWatermark[];
    idx:count key .rdb.tmp;
    flushed:any {[cutoff;idx;t]
        v:value t;
        n:sum v[`time]<cutoff;
        if[not n;:0b];
        (` sv .rdb.tmp,`$string idx,t,`) set .Q.en[.rdb.hdb] @[;`sym;`g#] 0!n#v;
        @[`.;t;n _];
        @[t;`sym;`g#];
        1b
        }[cutoff;idx] each .rdb.persistedTables[] where 0<count each value each .rdb.persistedTables[];
    if[flushed;
        .rdb.setWatermark[cutoff];
        .rdb.sigIDB[];
        if[not null TP_H; (neg TP_H)(`.u.broadcastWatermark; cutoff); (neg TP_H)[]];
        .log.info[("Intraday flush complete | int-partition=%d | cutoff=%s"; idx; string cutoff)]
        ];
    };

// @desc End of day: final flush, merge int-partitions into the HDB date partition, clean up,
// signal the HDB peers and the IDB to reload.
//
// @param x       {date}      Partition date to write under
.rdb.eod:{[x]
    t:.rdb.persistedTables[];
    if[NO_PERSIST; .log.warn["-noPersist: discarding today's rows without writedown"]; @[`.;t;0#]; @[;`sym;`g#] each t; :()];
    .log.info["Running EOD (final flush + merge of int-partitions)"];
    idx:count key .rdb.tmp;
    {[idx;tbl] if[count v:value tbl;
        (` sv .rdb.tmp,`$string idx,tbl,`) set .Q.en[.rdb.hdb] @[;`sym;`g#] 0!v]
        }[idx] each t;
    @[`.;t;0#];
    if[count parts:asc key .rdb.tmp;
        dest:` sv .rdb.hdb,`$string x;
        {[parts;dest;tbl]
            raw:raze .rdb.get each {` sv .rdb.tmp,x,y,`}[;tbl] each parts;
            if[count raw; (` sv dest,tbl,`) set @[`sym xasc raw;`sym;`p#]]
            }[parts;dest] each t;
        system"rm -rf ",1_string .rdb.tmp;
        ];
    @[{system "rm -f ",1_string .rdb.watermarkFile};(::);{[e]}];
    // Every partition must carry every partitioned table (the HDB takes its table list from the
    // latest one): write empty stubs for the tables this merge skipped (nothing flushed today)
    // and for tables other writers hold on other dates, BEFORE the reload below exposes the day.
    @[{.rdb.fillPartitions x}; .rdb.hdb; {.log.error["EOD: partition fill failed (HDB queries may error until .Q.chk runs): ",x]}];
    // Reload the HDB and every peer, then the IDB (staging is gone, so it loads empty)
    @[;"system \"l .\"";{[e] .log.warn["HDB reload after EOD failed: ",e]}] each .tls.dial'[.rdb.hdbHosts; CLI_ARGS[`hdbPort]];
    .rdb.sigIDB[];
    @[;`sym;`g#] each t;
    .log.info["EOD complete — int-partitions merged into the HDB date partition"];
    };

// After every replay drop everything already persisted so the next flush only writes new rows
.rdb.hooks.afterReplay[`watermark]:{[] .rdb.applyWatermark[]};

// Flush on the housekeeping timer, which runs every flushIntv minutes in this role. The entry
// rate-limits itself to one flush per interval (1 s of tick jitter allowed) so a faster timer —
// the core lowers \t to TP_RECONNECT_MS while the TP is unreachable — does not fragment the
// staging dir into one tiny int-partition per tick.
.rdb.lastFlushTick:0Np;
.rdb.i.flushDue:{[now] (null .rdb.lastFlushTick) or now >= .rdb.lastFlushTick + (.rdb.flushIntv*0D00:01) - 0D00:00:01};
.timer.funcs[`rdbFlush]:{[] if[.rdb.i.flushDue .z.p; .rdb.lastFlushTick:.z.p; .rdb.flush[]]};
system"t ",string `long$.rdb.flushIntv * 60000;

.log.info[("Writedown role | flush every [%d] min | staging=[%s] | IDB=[%s]"; .rdb.flushIntv; string .rdb.tmp; string .rdb.idb)];

.metrics.collectors[`rdbWritedown]:{[]
    raze (
        .metrics.g[`rdb_flush_interval_minutes; "Configured -flushIntvMin.";.rdb.flushIntv];
        .metrics.g[`rdb_int_partitions;        "Int-partitions in the staging dir today.";count key .rdb.tmp];
        .metrics.g[`rdb_watermark_seconds;     "Flush watermark as seconds since midnight; null before the first flush.";`float$(.rdb.readWatermark[]) % 1000000000]
    )
 };
