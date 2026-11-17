// components/intraday-writedown/src/rdb-chained.q — RDB extension for the QUERY roles: -role
// chained (the CHAINED_RDB this component starts) and -role follower (a query-scaling replica
// RDB_i, which this component's hooks give this file through -ext when both are attached)
//
// Loaded by the core RDB at its extension point. A query RDB subscribes to the TP in parallel
// with the writedown RDB and serves `rdb-tier queries. It holds only the UN-FLUSHED tail: when
// the writedown RDB flushes it relays the watermark W through the TP (.rdb.shedTo), and this
// process drops rows where time < W, keeping the `rdb and `idb tiers disjoint on every path —
// through the GW's own tier (the chained RDB) and through a worker's rdb peer (a replica). A
// periodic backstop re-reads the watermark file in case a push was missed.
//
// It owns no disk I/O and can never save a whole day (the flushed rows are gone from it), so it
// is ineligible for end of day whatever its role's default: the end-of-day priority is null —
// a follower's 100 is overridden unless the operator pinned one — and the leader action refuses
// instead of writing a partial day. Under a fencing TP it holds its tail like any follower
// until the leader confirms; under a core TP .u.end simply clears it (.rdb.eodClear). The
// writedown RDB is responsible for durability, including the tail these processes hold when it
// is down at an end of day (.rdb.eodPast recovers it from the TP log).
//
// Extra CLI args: -idbDir <dir>   (for the watermark file)

if[not .rdb.role in `chained`follower; .ra.fatal["rdb-chained.q requires -role chained or -role follower (got ",string[.rdb.role],")"]];
if[not `idbDir in key CLI_ARGS; .ra.fatal["rdb-chained.q requires -idbDir"]];

MAIN_FLAG:0b;

// A shedding RDB is never a saver: null priority unless pinned (-eodPriority / RDB_EOD_PRIORITY),
// and a pin is warned about — if elected it would fail the save (below) and be demoted.
if[not @[value; `.rdb.i.priorityPinned; 0b]; .rdb.eodPriority:0Nj];
if[not null .rdb.eodPriority;
    .log.warn[("End-of-day priority pinned at %d on a shedding RDB: it holds only the un-flushed tail and refuses to save a day, so unpin it (RDB_EOD_PRIORITY) unless you mean it to be excluded by failing"; .rdb.eodPriority)]];

.rdb.watermarkFile:hsym `$(first CLI_ARGS[`idbDir]),"/.watermark";
.rdb.stampFile:hsym `$(first CLI_ARGS[`idbDir]),"/.today-date";
.rdb.persistedTables:{[] .catalog.persisted[] inter tables`.};
// @desc The watermark, or null when there is none or it belongs to another day: the staging
// stamp (written by the writedown RDB's flush) must be today's — a watermark left by a day the
// writedown RDB never closed must not shed the new day's rows
.rdb.readWatermark:{[]
    s:@[get; .rdb.stampFile; 0Nd]; cur:@[value; `.rdb.tpDate; 0Nd];
    if[(not null s) and (not null cur) and s<cur; :0Nn];
    @[get; .rdb.watermarkFile; 0Nn]
 };

// @desc Drop rows older than `w` from every persisted table (in-memory shed, no disk I/O)
.rdb.shedBelow:{[w]
    if[null w; :()];
    {[w;tbl]
        n:sum (value tbl)[`time]<w;
        if[n; @[`.;tbl;n _]; @[tbl;`sym;`g#]]
        }[w] each .rdb.persistedTables[];
    };

// @desc Push entry point — the TP relays the writedown RDB's post-flush watermark here
.rdb.shedTo:{[w] .rdb.shedBelow w};

// @desc Re-derive the shed boundary from the watermark file and apply it
.rdb.applyWatermark:{[] .rdb.shedBelow .rdb.readWatermark[]};

// @desc The leader action — refused. A shedding RDB holds only the tail of the day, so a save
// from here would write a partial partition and pass for a complete one. The signal makes the
// core's .rdb.i.runEod report END OF DAY SAVE FAILED, keep the rows (held when fenced) and ack
// 0b, so the TP demotes this RDB and the day waits for the writedown RDB. Reached only when an
// operator pinned a priority here or ran .u.endAs[date;1b] on this process by mistake; the
// TP's election never promotes a null priority, and under a core TP .u.end clears instead.
.rdb.eod:{[x]
    '"a shedding RDB (role ",string[.rdb.role],") holds only the un-flushed tail of ",string[x]," and cannot save it: the writedown RDB owns durability — let it return, or .u.qs.resolveEod on the TP once the day is accounted for"
    };

// After every connect + replay: register for watermark relays, then shed what is already on disk
.rdb.hooks.afterReplay[`shed]:{[]
    @[{TP_H ".u.regShed[]"}; ::; {.log.warn["Could not register as a shed target with the TP: ",x]}];
    .rdb.applyWatermark[];
    };

// Backstop: re-apply the watermark on each housekeeping tick
.timer.funcs[`rdbShed]:{[] .rdb.applyWatermark[]};

.log.info[("Query role [%s] | sheds to the writedown watermark at %s | never a saver"; string .rdb.role; string .rdb.watermarkFile)];
