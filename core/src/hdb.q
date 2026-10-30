// core/src/hdb.q - Historical Database Process
//
// Loads the on-disk partitioned database from -hdbDir and serves queries from the gateway.
// Exposes `.hdb.reload[]` (full) and `.hdb.refresh[]` (incremental) so external tooling (the
// RDB after EOD, a batch loader, an index-building component) can refresh the view of disk
// without restarting the process.
//
// q core/src/hdb.q -p $HDB_PORT -hdbDir $HDB_DIR [-T $QUERY_TIMEOUT] -procName HDB
//
// Extension points for components:
//   .hdb.hooks.afterLoad   name -> {[mode] ...} run after every reload/refresh (`full | `incr)
//   .hdb.capabilities      name -> {[] boolean}; .hdb.capability[name] is 0b for unknown names
//   .hdb.indexList         override to advertise indexes (default: empty table)
//   .ra.extend[]           called after the database is mounted, before the timer starts

// Capture the launch dir up front: `\l $HDB_DIR` cd's into the HDB directory, so any later
// relative load must resolve against this absolute base (main.q's .ra.home is absolute).
HDBQ_HOME:first system"pwd";

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing HDB"];

// Load table schemas so the HDB answers meta / queries before its first partition exists.
// Loaded BEFORE mounting the db so real partitions override these empty in-memory tables.
.main.loadDir["Schema"; $[`schemaDir in key CLI_ARGS; first CLI_ARGS[`schemaDir]; getenv`SCHEMA_DIR]];
.catalog.checkSchemas[tables`.];
// Staging tables ride the tickerplant only — they are never on disk, so drop them here
![`.; (); 0b; .catalog.staging[] inter tables`.];

// Present the `date` partition column up front on catalog-partitioned tables so meta and
// date-filtered queries match the post-EOD partitioned shape on a cold start.
{[tn] t:value tn; if[not `date in cols t; t:update date:`date$() from t]; tn set `date xcols t;} each .catalog.partitioned inter tables`.;
@[;`sym;`g#] each tables`.;

// Mount the on-disk historical database (partitioned tables override the empty in-mem schema)
system"l ",first CLI_ARGS[`hdbDir];

// ── Capabilities and index discovery ─────────────────────────────────────
// Components advertise what this HDB can do (e.g. `vectorCapable) by registering a niladic
// predicate; routers ask through .hdb.capability / .hdb.capabilityFlags.
.hdb.capabilities:()!();
.hdb.capability:{[n] $[n in key .hdb.capabilities; 1b~@[.hdb.capabilities n; ::; 0b]; 0b]};
.hdb.capabilityFlags:{[] k:key .hdb.capabilities; k!.hdb.capability each k};

// @desc Indexes resident on this HDB — empty on the core; an index component overrides
.hdb.indexList:{[] ([] table:`$(); index:`$(); kind:`$(); column:`$(); dims:`long$(); metric:`$())};

// ── Reload / refresh ─────────────────────────────────────────────────────
.hdb.hooks.afterLoad:()!();
.hdb.lastRefresh:0Np;                 / .z.p of the last successful refresh, null until one completes
.hdb.lastRefreshSecs:0Nf;             / wall-clock duration of the last refresh, seconds

.hdb.i.doRefresh:{[mode]
    .log.info[("Reloading HDB from disk (mode=%s)"; string mode)];
    t0:.z.p;
    system "l .";
    .hooks.run[`hdb.afterLoad; .hdb.hooks.afterLoad; mode];
    .Q.gc[];
    .hdb.lastRefresh:.z.p;
    .hdb.lastRefreshSecs:`float$(.hdb.lastRefresh - t0) % 1000000000;
    .log.info[("HDB reloaded (mode=%s). Tables [%s] from [%s]"; string mode; `#tables[]; first system"pwd")];
    `ok
 };

// @desc Full reload — picks up data added outside the normal tick EOD path. Returns `ok.
.hdb.reload:{[] .hdb.i.doRefresh[`full]};
// @desc Incremental refresh — same disk remap; components may append to indexes instead of rebuilding
.hdb.refresh:{[] .hdb.i.doRefresh[`incr]};

// ── Query-timeout (-T) disarm / restore ──────────────────────────────────
// q arms -T per message at receipt and it cannot be cleared from inside the handler, so a
// caller running a long maintenance operation disarms it with a PRIOR message, runs the work,
// then restores. The state lives here so .z.pc can restore it if that caller disappears.
.hdb.tmo.saved:0Ni;                    / saved -T while disarmed (0Ni = armed)
.hdb.tmo.owner:0Ni;                    / handle that requested the disarm

.hdb.tmo.disarm:{[]
    if[not null .hdb.tmo.saved;
        .log.warn[("Query timeout already disarmed by handle %d — taking over"; .hdb.tmo.owner)]];
    .hdb.tmo.saved:system"T";
    .hdb.tmo.owner:.z.w;
    system"T 0";
    .log.info[("Query timeout disarmed (was %d s) at the request of handle %d"; .hdb.tmo.saved; .hdb.tmo.owner)];
    .hdb.tmo.saved
 };

.hdb.tmo.restore:{[]
    if[null .hdb.tmo.saved; :0b];
    system"T ",string .hdb.tmo.saved;
    .log.info[("Query timeout restored to %d s"; .hdb.tmo.saved)];
    .hdb.tmo.saved:0Ni;
    .hdb.tmo.owner:0Ni;
    1b
 };

.hooks.pc[`hdbTmo]:{[h]
    if[(not null .hdb.tmo.owner) and h=.hdb.tmo.owner;
        .log.warn["Connection that disarmed the query timeout closed without restoring it — restoring now"];
        .hdb.tmo.restore[]];
 };

// @desc Async query executor used by scatter-gather callers (see rdb.q)
.db.execAsync:{[reqID;src;query]
    res:@[value; query; {`error`msg!("Query failed";x)}];
    neg[.z.w] (`.qp.collectResult; reqID; src; res); neg[.z.w][];
 };

// @desc Evaluate incoming async messages
.z.ps:{value x};

// @desc Return freed heap to the OS each tick
.timer.funcs[`gc]:{[] .Q.gc[]};

// ── Extension point ──────────────────────────────────────────────────────
.ra.extend[];

// One-minute housekeeping timer unless an extension set its own
if[not system"t"; system"t 60000"];

.log.info[("HDB successfully initialized. Loaded tables [%s] from [%s]";`#tables[];first system"pwd")];

// ── Metrics ──────────────────────────────────────────────────────────────
.metrics.collectors[`hdb]:{[]
    parts:$[`pv in key `.Q; count .Q.pv; 0];
    caps:.hdb.capabilityFlags[];
    raze (
        .metrics.g[`hdb_partitions; "Date partitions loaded (count .Q.pv); 0 for a non-partitioned/empty HDB.";parts];
        .metrics.g[`hdb_last_refresh_time_seconds;
            "Unix epoch seconds of the last successful .hdb.reload/.hdb.refresh; null until one completes.";
            $[null .hdb.lastRefresh; 0Nf; `float$(.hdb.lastRefresh - 1970.01.01D00:00:00.000000000) % 1000000000]];
        .metrics.g[`hdb_refresh_seconds; "Wall-clock duration of the last reload/refresh; null until one completes.";.hdb.lastRefreshSecs];
        $[0=count caps; 0#.metrics.i.schema;
            raze .metrics.gl[`hdb_capability;"Dynamic capability flags registered by components."]'[
                {enlist[`capability]!enlist string x} each key caps; value caps]]
    )
 };
