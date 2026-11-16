// core/src/rte.q - Real-Time Engine (Enrichment Process)
//
// Single instance beside the RDB. Two ways to enrich, both built on one registration API:
//
//   Registered (additive). Define a global function and register it against a source table:
//     myEnrich:{[data] derived:...; .rte.pub[`derivedTable; derived]};
//     .rte.addEnrichment[`myEnrich; `sourceTable];
//     .rte.addSubscription[`sourceTable; `];
//   The source table is published final by the feed; the enrichment ADDS a derived table.
//
//   Raw/final convention (transform in flight, no registration). For every schema table
//   `<X>Raw` whose sibling `<X>` exists, the RTE subscribes to `<X>Raw`, applies
//   `.rte.enrich.<X>` if defined (identity otherwise) and publishes the rows to `<X>`. The
//   catalog marks `<X>Raw` as staging so the RDB never subscribes to or saves it.
//     .rte.enrich.energy:{[rows] update timeWindow:... from rows};
//
// Bundle definitions in a `.q` file passed via -enrichFile (RTE_ENRICH_FILE), or register
// over IPC at runtime. An enricher that returns (::) drops the batch.
//
//   Flow: FH → TP → (.rte.subscriptions) → RTE → (.rte.enrichmentDict) → (.rte.pub) → TP → RDB
//
// q core/src/rte.q -p $RTE_PORT -tpPort $TICK_PORT -schemaDir $SCHEMA_DIR [-enrichFile <path>] -procName RTE
//
// Extension point: after the enrichment file is loaded and raw/final pairs are registered,
// before the TP connect.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing RTE"];

// @desc Tickerplant handle — null until `.rte.connectTP[]` succeeds; cleared on disconnect
TP_H:0N;

// @desc Enrichment function -> source table registry — populated by `.rte.addEnrichment`
.rte.enrichmentDict: ()!();

// @desc Table -> sym-filter registry — populated by `.rte.addSubscription`
.rte.subscriptions: ()!();

// Schemas: source of truth for the raw/final mapping and for column order on publish
.main.loadDir["Schema"; $[`schemaDir in key CLI_ARGS; first CLI_ARGS[`schemaDir]; getenv`SCHEMA_DIR]];
.catalog.checkSchemas[tables`.];

// @desc Register / extend a TP subscription for `tab` (union of syms; ` means all)
//
// @param tab     {symbol}    Table name to subscribe to
// @param syms    {symbol[]}  Sym filter (`` for all)
.rte.addSubscription:{[tab;syms]
    .log.trace[(".rte.addSubscription: table [%s] and syms [%s]"; string[tab]; (", " sv string (),syms))];
    if[not 11h = abs type syms;
        .log.error[("Subscription rejected for table [%s]: syms type does not match, expected symbol but got type [%s]"; string[tab]; string type syms)];
        :()
        ];
    merged:$[tab in key .rte.subscriptions; .rte.subscriptions[tab],syms; (),syms];
    .rte.subscriptions[tab]:$[` in merged; `; distinct merged];
    .log.info[("Subscription for [%s] now [%s]"; string tab; ", " sv string (),.rte.subscriptions tab)];
    if[not null TP_H; TP_H (`.u.sub; tab; .rte.subscriptions tab)];
    };

// @desc Register an enrichment function for `tab` (same name overwrites, with a warning)
//
// @param func    {symbol}    Name of the global enrichment function
// @param tab     {symbol}    Source table — the function is invoked when this table publishes
.rte.addEnrichment:{[func;tab]
    .log.trace[(".rte.addEnrichment: function [%s] and table [%s]"; string[func]; string[tab])];
    if[func in key[.rte.enrichmentDict];
        .log.warn[("Enrichment function [%s] already exists (target table [%s]), overwriting"; string[func]; string[.rte.enrichmentDict[func]])];
        ];
    .rte.enrichmentDict[func]: tab;
    .log.info[("Added enrichment function [%s] for table [%s]"; string[func]; string[tab])];
    };

// @desc Connect to TP and subscribe to every table registered in `.rte.subscriptions`.
// No `.u.rep` wrapper — enrichment is stateless so the initial snapshot is discarded.
.rte.connectTP:{[]
    h:@[hopen; .tls.dial[.cli.host`tpHost; first CLI_ARGS[`tpPort]]; {.log.warn["Failed to connect to TP: ",x]; 0N}];
    if[null h; :0b];
    TP_H::h;
    {[t;s] TP_H (`.u.sub; t; s)} ' [key[.rte.subscriptions];value[.rte.subscriptions]];
    .log.info[("Connected to TP at port [%s] and subscribed to [%s]";
        first CLI_ARGS[`tpPort]; ", " sv string key .rte.subscriptions)];
    1b
    };

// @desc Open a TP connection with exponential backoff + jitter
.rte.connectTPWithRetry:{[maxRetries]
    i:0;
    connected:0b;
    while[(i < maxRetries) and not connected;
        connected:.rte.connectTP[];
        if[not connected;
            delay:(0.1 * 2 xexp i) + 0.1 * first 1?1f;
            .log.warn[("TP connect attempt %d/%d failed, retrying in %s ms";i+1;maxRetries;string`long$1000*delay)];
            system"sleep ",string delay;
        ];
        i+:1;
    ];
    connected
    };

// @desc Publish enriched rows back to TP — called from inside enrichment functions.
// Rows are reordered to the target schema's columns when the schema is known, and sent in
// column-major form (`value flip`) as the TP's .u.upd expects. Logs (and continues) on failure.
//
// @param t       {symbol}    Target table on the TP
// @param x       {table}     Rows to publish
.rte.pub:{[t;x]
    if[null TP_H; .log.warn["Cannot publish enriched rows - TP_H is null"]; :()];
    if[99h=type x; x:enlist x];
    nrows:count x;
    .[{[t;x;nrows]
        if[t in tables`.; x:(cols t)#x];
        neg[TP_H] (`.u.upd; t; value flip x); neg[TP_H][];
        .log.debug[("[FLOW RTE] pub -> TP | table=%s rows=%d"; string t; nrows)];
      }; (t;x;nrows); {[t;e] .log.error[("Publish to TP failed for [%s]: %s"; string t; e)]}[t]];
    };

// ── Raw/final convention ─────────────────────────────────────────────────
// Optional per-final-table transforms live in .rte.enrich; identity when undefined.
.rte.enrich._identity:{[x] x};

// @desc For every `<X>Raw`/`<X>` schema pair, register an enrichment on the raw table that
// applies .rte.enrich.<X> and publishes to <X>, and subscribe to the raw table. Returns raw!final.
.rte.autoPairRaw:{[]
    t:tables`.;
    raw:t where (string t) like "*Raw";
    fin:`$-3_/:string raw;
    keep:where fin in t;
    raw:raw keep; fin:fin keep;
    {[r;f]
        fn:`$".rte.i.pair.",string f;
        fn set {[f;x]
            e:$[f in key `.rte.enrich; .rte.enrich f; .rte.enrich._identity];
            y:@[e; x; {[f;e] .log.error[("Enricher .rte.enrich.%s failed: %s"; string f; e)]; (::)}[f]];
            if[not (::)~y; .rte.pub[f; y]];
         }[f];
        .rte.addEnrichment[fn; r];
        .rte.addSubscription[r; `];
     }'[raw;fin];
    if[count raw; .log.info[("Raw/final pairs: %s"; .Q.s1 raw!fin)]];
    raw!fin
    };

// @desc upd handler called by TP on publish — runs every enrichment registered for `t`.
// Per-function errors are caught and logged; sibling functions still run.
//
// @param t       {symbol}    Source table name
// @param x       {table|*}   Rows just published by TP
upd:{[t;x]
    .log.debug[("[FLOW RTE] upd received | table=%s rows=%d"; string t; $[98h=type x; count x; count first x])];
    if[not t in value[.rte.enrichmentDict];
        .log.warn[("No enrichment function registered for table [%s]"; string t)];
        :()
        ];
    enrichmentFuncs: where .rte.enrichmentDict = t;
    .log.debug[("Enrichment functions for table [%s]: [%s]"; string[t]; ", " sv string enrichmentFuncs)];
    {[f;t;x]
        .log.debug[("Running enrichment function [%s] for table [%s]"; string f; string t)];
        @[value[f];  x; {[f;t;e] .log.error[("Enrichment function [%s] failed for table [%s]: %s"; string f; string t; e)]}[f;t;]]
        }[;t;x] each enrichmentFuncs;
    };

// @desc EOD handler — RTE has no persistence, so this is a no-op beyond logging
.u.end:{[d] .log.info[("RTE received .u.end for date %s"; string d)]};

// Optional enrichment file — loaded before the raw/final pairing so .rte.enrich.<X> transforms
// are in place when pairs register, and before TP connect so subscriptions go out together.
.rte.enrichFile:$[(`enrichFile in key CLI_ARGS) and not any first[CLI_ARGS[`enrichFile]]~/:(();""); first CLI_ARGS[`enrichFile];
                  count getenv`RTE_ENRICH_FILE; getenv`RTE_ENRICH_FILE; ""];
if[count .rte.enrichFile;
    if[()~key hsym `$.rte.enrichFile; .ra.fatal["Enrichment file not found: ",.rte.enrichFile]];
    .log.info[("Loading enrichment file [%s]";.rte.enrichFile)];
    system "l ",.rte.enrichFile
    ];
.rte.rawPairs:.rte.autoPairRaw[];

// @desc TP reconnect cadence (same scheme as rdb.q). While the TP handle is lost the
// housekeeping period (\t) is lowered to TP_RECONNECT_MS (default 2000, floor 250) and restored
// on reconnect, so a TP restart costs seconds rather than a 60 s tick. The gc entry runs at the
// fast cadence meanwhile (cheap: the RTE holds no data). A period of 0 is left alone.
//
// Residual gap, by design until the shared subscriber helper lands: the RTE is stateless and
// does not replay the TP log, so raw rows the feed published while the RTE was disconnected are
// never enriched — the final tables miss those rows for good. The fast cadence shrinks the gap
// to a few seconds; it does not close it.
.rte.tpReconnectMs:{v:"J"$getenv`TP_RECONNECT_MS; $[null v; 2000; 250|v]}[];
.rte.i.tpTimerSaved:0N;
.rte.i.tpFastOn:{[]
    if[not null .rte.i.tpTimerSaved; :()];
    cur:system"t";
    if[(0=cur) or cur<=.rte.tpReconnectMs; :()];
    .rte.i.tpTimerSaved:cur;
    system"t ",string .rte.tpReconnectMs;
    .log.info[("TP down: reconnecting every %d ms (housekeeping period %d ms restored on reconnect); raw rows published meanwhile are not enriched"; .rte.tpReconnectMs; cur)];
 };
.rte.i.tpFastOff:{[]
    if[null .rte.i.tpTimerSaved; :()];
    system"t ",string .rte.i.tpTimerSaved;
    .log.info[("TP back: housekeeping period restored to %d ms"; .rte.i.tpTimerSaved)];
    .rte.i.tpTimerSaved:0N;
 };
// @desc 1b while the timer runs at the reconnect cadence
.rte.tpFastReconnect:{[] not null .rte.i.tpTimerSaved};

// @desc Reconnection timer — re-establishes the TP subscription when `TP_H` is null
.timer.funcs[`rteReconnectTP]:{[] if[null TP_H; .rte.i.tpFastOn[]; .log.info["Attempting TP reconnect"]; if[.rte.connectTP[]; .rte.i.tpFastOff[]]]};

// @desc Periodic garbage collection
.timer.funcs[`gc]:{[] .Q.gc[]};

// @desc Clear `TP_H` when the tracked TP handle closes and switch to the fast reconnect cadence
.hooks.pc[`rteTp]:{[h] if[h~TP_H; .log.warn["Lost connection to TP"]; TP_H::0N; .rte.i.tpFastOn[]]};

// ── Extension point ──────────────────────────────────────────────────────
.ra.extend[];

// Initial TP connect. If TP is not yet available, the timer reconnects when it comes up.
if[not .rte.connectTPWithRetry[10];
    .log.warn["TP not available on startup - timer will retry"];
    ];

if[0=count .rte.enrichmentDict;
    .log.info["RTE started with no enrichments registered — use .rte.addEnrichment / .rte.addSubscription, or define <X>Raw/<X> schema pairs"];
    ];

if[not system"t"; system"t 60000"];
// TP unreachable at start: reconnect at the fast cadence straight away
if[null TP_H; .rte.i.tpFastOn[]];

.log.info[("RTE successfully initialized on port [%s]"; `long$first system"p")];

// ── Metrics ──────────────────────────────────────────────────────────────
.metrics.collectors[`rte]:{[]
    raze (
        .metrics.g[`rte_tp_connected; "1 if TP_H is a live handle.";not null TP_H];
        .metrics.g[`rte_tp_fast_reconnect; "1 while the timer runs at TP_RECONNECT_MS because the TP is unreachable.";.rte.tpFastReconnect[]];
        .metrics.g[`rte_enrichments;  "Enrichment functions registered.";count .rte.enrichmentDict];
        .metrics.g[`rte_subscriptions;"Tables subscribed on the TP.";count .rte.subscriptions]
    )
 };
