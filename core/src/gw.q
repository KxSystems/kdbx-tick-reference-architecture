// core/src/gw.q - Gateway Process (q-IPC + REST)
//
// Routes queries from q-IPC and REST clients to the registered query TIERS. The core
// registers `rdb` and `hdb`; a component registers more (intraday-writedown adds `idb`). The
// `all` target fans out over every registered tier, so the number of attached tiers is
// irrelevant to callers:
//
//   .kxgw.query[`rdb; q]              one tier, result of q on that tier
//   .kxgw.query[`all; q]              every tier: tier!result, in registration order
//   .kxgw.query[`all; `rdb`hdb!(q1;q2)]  each named tier its own query (names must be tiers)
//   .kxgw.tiers[]                     the registered tier names
//
// A tier with no live connection contributes `error`msg!("No available <TIER>";"") in its slot
// of an `all` result (or as the whole result for a single-tier target). All errors are
// returned as ``error`msg!(...; ...)`` dictionaries, never thrown.
//
// Analytics files under -analyticsDir define REST endpoints (the .endpoints namespace) whose
// handlers call `.restgw.query`: `.kxgw.query` whose error dictionary is signalled tagged
// (core/utils/rest.q) so the HTTP status says what went wrong (400 validation, 503 no tier,
// 500 query failure) instead of a 200 carrying the dictionary. -noRest 1 disables the
// in-process REST listener (a REST adapter pool component serves HTTP instead).
//
// A lost tier connection is retried every GW_RECONNECT_MS (env, default 5000, floor 250): the
// timer period drops to that cadence while any tier has no live handle and is restored once
// every tier answers again, so a restarted RDB/HDB is served within a few seconds rather than
// on the next 60 s housekeeping tick. `.kxgw.reconnect[]` still forces a retry at once.
//
// q core/src/gw.q -p $GW_PORT -rdbPort $RDB_PORT -hdbPort $HDB_PORT [-rdbHost h] [-hdbHost h] \
//                 -analyticsDir $ANALYTIC_DIR [-noRest 1] -procName GW
//
// Extension points for components:
//   .kxgw.addTier[tier;label;hosts;ports]   register a tier (must be in .catalog.tiers)
//   .kxgw.addTarget[target;handler]         register a GW-LOCAL target: handler {[query] ...}
//                                           runs in the GW under every dispatch strategy
//   .kxgw.addRoutedTarget[target;handler]   register a ROUTED target: the synchronous dispatch
//                                           below runs the handler (no workers exist); a
//                                           dispatch-replacing component sends the target to
//                                           its workers, where an executor must exist
//                                           (query-scaling: .qp.handlers[target])
//   .kxgw.handlers / .kxgw.routed           the handler dictionary and the routed-target list a
//                                           dispatch-replacing component consults
//   .kxgw.dispatch                          the dispatch strategy; the default is synchronous
//                                           per tier, a query-routing component replaces it
//                                           (it must keep running GW-local handlers itself)
//   .kxgw.queryThen[target;query;cb]        continuation form of .kxgw.query (core 1.2.0): cb
//                                           {[result] ...} runs in the GW when the result is
//                                           in and its return value is the client's reply. The
//                                           synchronous strategy runs cb[result] at once; a
//                                           dispatch-replacing component suspends the client
//                                           and runs cb when the worker answers, so a GW-local
//                                           handler that composes on a tier result never
//                                           blocks the GW. cb may return another queryThen (a
//                                           chain of N steps).
//   .kxgw.dispatchThen                      the strategy behind queryThen; the default is
//                                           cb .kxgw.dispatch[...]; a query-routing component
//                                           replaces it together with .kxgw.dispatch
//   .kxgw.deferred / .kxgw.isDeferred       the marker a deferring strategy returns in place of
//                                           the reply (the reply arrives later through the
//                                           continuation); a handler passes it through as its
//                                           tail value and never composes on it
//   .kxgw.addEntryPoint[name]               declare a GW function whose return value IS the
//                                           reply of the .kxgw.query / .kxgw.queryThen it ends
//                                           in (.api.query, .api.qsql ...). A deferring
//                                           strategy suspends a client's sync message only when
//                                           the message is a direct call of one of these; any
//                                           other message (a lambda that composes on the
//                                           result) is evaluated synchronously, so it can never
//                                           receive the raw worker result in place of its own
//   .kxgw.targets                           accepted targets (tiers + `all + component targets)
//   .ra.extend[]                            after the definitions below and the REST bootstrap,
//                                           before the timer starts

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing GW"];

// @desc DB connection registry — one row per `(handle; proc; alive)` triple
CONNECTIONS:([handle:`int$()];proc:`$();alive:`boolean$());

// @desc Tier registry — insertion order is the order `all` reports
.kxgw.TIERS:([tier:`symbol$()] label:(); hosts:(); ports:());

// @desc Registered tier names
.kxgw.tiers:{[] exec tier from .kxgw.TIERS};

// @desc Accepted targets: every tier plus `all; components append their own (e.g. search)
.kxgw.targets:enlist `all;

// @desc Target handlers: a component registers {[query] ...} for a non-tier target. Two kinds:
//
//   GW-local  (.kxgw.addTarget)        the handler IS the implementation. It runs in the GW
//                                      under every dispatch strategy: the synchronous dispatch
//                                      below consults .kxgw.handlers before the tiers, and a
//                                      dispatch-replacing component must do the same before
//                                      its own path. Suited to answers the GW can compose
//                                      itself (status, metadata, a wrapper around a tier query).
//   routed    (.kxgw.addRoutedTarget)  the handler is the FALLBACK for the synchronous
//                                      strategy, where no workers exist. A dispatch-replacing
//                                      component (query-scaling) sends the target to its workers
//                                      instead, so an executor must exist there
//                                      (.qp.handlers[target]); without one the worker answers
//                                      `error`msg!("Unknown target: <target>";""). Suited to
//                                      work that must scale with, and be placed by, the router
//                                      (dual-mode's searchVec/searchTokens, gpu's searchVecGpu).
//
// Both add the target to .kxgw.targets; .kxgw.routed lists the routed ones.
.kxgw.handlers:(`symbol$())!();
.kxgw.routed:`symbol$();
.kxgw.addTarget:{[target;handler] .kxgw.handlers[target]:handler; .kxgw.targets:distinct .kxgw.targets,target};
.kxgw.addRoutedTarget:{[target;handler] .kxgw.addTarget[target;handler]; .kxgw.routed:distinct .kxgw.routed,target};

// @desc Entry points: GW functions whose return value is exactly the reply of the .kxgw.query or
// .kxgw.queryThen call they end in. The core registers .kxgw.query, .kxgw.queryThen and
// .restgw.query (below); a component registers its own (query-api: .api.query .api.qsql
// .api.meta .api.compareWindows; dual-mode: .api.searchVec ...). A dispatch-replacing component
// may suspend a client's sync message (-30!) only when that message is a DIRECT CALL of an entry
// point — `(`.api.query; params)`, `".kxgw.query[`rdb;\"count t\"]"` — because then the dispatch
// result is the client's whole reply. Any other message (`1+.kxgw.query[...]`, a lambda that
// runs two queries) is evaluated with the synchronous strategy instead, so the client never
// gets the worker's raw result in place of its own value. Register only functions that never
// compose on the result; one that must compose uses .kxgw.queryThen.
.kxgw.entryPoints:`symbol$();
.kxgw.addEntryPoint:{[name] .kxgw.entryPoints:distinct .kxgw.entryPoints,name};

// @desc Attempt to connect to each host:port, registering successes in CONNECTIONS.
// Failures log a warning and are skipped; nothing is fatal so the GW can start ahead of DB processes.
//
// @param label   {string}    Label prefix for the entry's `proc` symbol (e.g. "RDB_")
// @param hosts   {string[]}  Hosts, parallel to ports
// @param ports   {string[]}  Ports
.kxgw.tryConnect:{[label;hosts;ports]
    {[label;i;host;port]
        h:@[hopen; .tls.dial[host;port]; {0N}];
        if[null h;
            .log.warn[("Cannot connect to ",label,(string i)," at ",host,":",port," - will retry on timer")];
            :()
        ];
        `CONNECTIONS upsert (h; `$label,string i; 1b);
     }[label] ./: flip (1+til count ports; hosts; ports);
    };

// @desc Register a query tier and connect to its processes
//
// @param tier    {symbol}    Tier name (`rdb, `hdb, `idb ...) — must be a catalog tier
// @param label   {string}    CONNECTIONS proc prefix
// @param hosts   {string[]}  Hosts (empty -> localhost for every port)
// @param ports   {string[]}  Ports
.kxgw.addTier:{[tier;label;hosts;ports]
    if[not tier in .catalog.tiers; .ra.fatal["GW tier [",string[tier],"] is not a catalog tier (.catalog.tiers: "," " sv string .catalog.tiers; ")"]];
    ports:(),ports;
    hosts:$[0=count hosts; count[ports]#enlist "localhost"; (),hosts];
    `.kxgw.TIERS upsert (tier; label; hosts; ports);
    .kxgw.targets:distinct .kxgw.targets,tier;
    .kxgw.tryConnect[label; hosts; ports];
    .log.info[("Registered tier [%s] -> %s"; string tier; ", " sv hosts,'":",'ports)];
 };

// @desc Mark the closed handle as not alive in CONNECTIONS and switch to the reconnect cadence
.hooks.pc[`gwConnections]:{[h]
    if[not h in exec handle from CONNECTIONS; :()];
    .log.warn[("Lost connection to DB process:\t %r"; CONNECTIONS[h])];
    CONNECTIONS[h;`alive]:0b;
    .kxgw.i.fastOn[]
    };

// @desc Return a random handle of an alive connection for `tier`, or 0N if none alive
// (the pattern is built outside the qsql: a top-level comma inside a where clause starts a
// new where phrase, so `proc like (x),"*"` would have made "*" its own, type-erroring, phrase)
.kxgw.get:{[tier] pat:(.kxgw.TIERS[tier;`label]),"*"; first exec 1?handle from CONNECTIONS where alive, proc like pat};

// @desc Evaluate `query` on one tier, trapping errors into an `error`msg dictionary
.kxgw.i.one:{[tier;query]
    h:.kxgw.get tier;
    if[null h; :`error`msg!("No available ",upper string tier;"")];
    @[h; query; {[tier;e] `error`msg!((upper string tier)," query failed";e)}[tier]]
 };

// @desc The dispatch strategy. Synchronous: a registered handler (GW-local or routed — with
// no workers the routed handler is the implementation), else one tier, or `all over every
// registered tier. A query-routing component replaces this function (deferred-sync through a
// router) and keeps the GW-local handlers running in the GW.
.kxgw.dispatch:{[target;query]
    if[target in key .kxgw.handlers; :.kxgw.handlers[target] query];
    tiers:.kxgw.tiers[];
    if[target=`all;
        if[99h=type query;
            if[count bad:((),key query) except tiers; :`error`msg!("Unknown tier(s) in query dictionary: "," " sv string bad;"")];
            ks:tiers inter (),key query;
            :ks!.kxgw.i.one'[ks; query ks]];
        :tiers!.kxgw.i.one[;query] each tiers];
    .kxgw.i.one[target;query]
 };

// @desc Query dispatch entry point — the public API for q clients and REST handlers
//
// @param target  {symbol}    A registered tier, `all, or a component target
// @param query   {*}         String / parse-tree, or (for `all) a tier!query dictionary
// @return        {*}         Query result, or `error`msg dictionary on failure
.kxgw.query:{[target;query]
    if[not target in .kxgw.targets;
        :`error`msg!("Unknown target: ",string[target],"; expected one of ",", " sv string .kxgw.targets;"")];
    .kxgw.dispatch[target;query]
    };

// @desc The marker a deferring dispatch strategy returns in place of a reply: the client has
// been suspended and the continuation will produce the reply later. A handler returns it as
// its tail value, unchanged; .kxgw.isDeferred tells it apart from any result.
.kxgw.deferred:enlist[`.kxgw.deferred]!enlist 1b;
.kxgw.isDeferred:{[r] r~.kxgw.deferred};

// @desc The continuation strategy. Synchronous: dispatch, then run the continuation on the
// result at once — the GW blocks for the query, as it does for .kxgw.query. A query-routing
// component replaces this with a suspend-and-resume path and returns .kxgw.deferred.
//
// @param target  {symbol}    A tier, `all, or a component target
// @param query   {*}         As for .kxgw.query
// @param cb      {function}  {[result] ...}: receives the dispatch result (an `error`msg
//                            dictionary when the tier failed, exactly as .kxgw.query returns
//                            it) and returns the client's reply, or another .kxgw.queryThen
// @return        {*}         cb[result] (synchronous), or .kxgw.deferred (deferring strategy)
.kxgw.dispatchThen:{[target;query;cb] cb .kxgw.dispatch[target;query]};

// @desc Continuation form of .kxgw.query: the result is handed to `cb` in the GW and cb's return
// value is the client's reply. Use it in a GW-local handler (or an .api.* function) that needs
// to compose on a tier result; under query-scaling the GW is not blocked while the worker runs.
// A chain is a cb that returns another .kxgw.queryThen. An unknown target reaches cb as the
// same `error`msg dictionary .kxgw.query returns.
.kxgw.queryThen:{[target;query;cb]
    if[not target in .kxgw.targets;
        :cb `error`msg!("Unknown target: ",string[target],"; expected one of ",", " sv string .kxgw.targets;"")];
    .kxgw.dispatchThen[target;query;cb]
    };

// @desc The REST analytics handlers' entry point. The same dispatch as `.kxgw.query`; when the
// REST listener is on (core/utils/rest.q loaded below) an `error`msg result is signalled
// tagged instead of returned, so kx.rest answers with the class's HTTP status rather than a 200
// carrying the dictionary (`all: signalled only when every tier failed, see .restgw.raise).
.restgw.query:.kxgw.query;
.kxgw.addEntryPoint each `.kxgw.query`.kxgw.queryThen`.restgw.query;

// Register the core tiers
.kxgw.addTier[`rdb; "RDB_"; $[`rdbHost in key CLI_ARGS; CLI_ARGS[`rdbHost]; ()]; CLI_ARGS[`rdbPort]];
.kxgw.addTier[`hdb; "HDB_"; $[`hdbHost in key CLI_ARGS; CLI_ARGS[`hdbHost]; ()]; CLI_ARGS[`hdbPort]];

// @desc Reconnect cadence (N4). GW_RECONNECT_MS (env, default 5000, floor 250): while any tier
// has no alive handle the timer period is lowered to this cadence and the period in force is
// remembered; once every tier has a live handle again it is restored. The same scheme as the
// RDB/RTE's TP_RECONNECT_MS. A period that is off (0) or already at or below the cadence
// (query-scaling runs the GW timer at 1 s for its request sweep) is left alone.
.kxgw.reconnectMs:{v:"J"$getenv`GW_RECONNECT_MS; $[null v; 5000; 250|v]}[];
.kxgw.i.timerSaved:0N;
.kxgw.i.fastOn:{[]
    if[not null .kxgw.i.timerSaved; :()];
    cur:system"t";
    if[(0=cur) or cur<=.kxgw.reconnectMs; :()];
    .kxgw.i.timerSaved:cur;
    system"t ",string .kxgw.reconnectMs;
    .log.info[("Tier down: reconnecting every %d ms (housekeeping period %d ms restored on reconnect)"; .kxgw.reconnectMs; cur)];
 };
.kxgw.i.fastOff:{[]
    if[null .kxgw.i.timerSaved; :()];
    system"t ",string .kxgw.i.timerSaved;
    .log.info[("Every tier back: housekeeping period restored to %d ms"; .kxgw.i.timerSaved)];
    .kxgw.i.timerSaved:0N;
 };
// @desc 1b while the timer runs at the reconnect cadence
.kxgw.fastReconnect:{[] not null .kxgw.i.timerSaved};
// @desc Tiers with no alive handle
.kxgw.down:{[] exec tier from .kxgw.TIERS where not {[l] pat:l,"*"; 0<count select from CONNECTIONS where alive, proc like pat} each label};

// @desc Reconnect timer — retry any tier with no alive handle so the GW recovers after a DB
// process restarts (or a DB starts after the GW). Reaps dead rows first so CONNECTIONS does
// not grow unbounded. Arms the reconnect cadence while a tier is down, restores it after.
.kxgw.reconnect:{[]
    delete from `CONNECTIONS where not alive;
    down:.kxgw.down[];
    if[0=count down; .kxgw.i.fastOff[]; :()];
    .kxgw.i.fastOn[];
    {[t] .kxgw.tryConnect[t`label; t`hosts; t`ports]} each 0!select from .kxgw.TIERS where tier in down;
    if[0=count .kxgw.down[]; .kxgw.i.fastOff[]];
    };
.timer.funcs[`reconnect]:.kxgw.reconnect;

// @desc Periodic garbage collection
.timer.funcs[`gc]:{[] .Q.gc[]};

// ── REST bootstrap (unless -noRest 1) ────────────────────────────────────
.gw.noRest:(`noRest in key CLI_ARGS) and 1=first "J"$CLI_ARGS[`noRest];
if[not .gw.noRest;
    .log.info["Initializing REST server"];
    .rest:use`kx.rest;
    .rest.init enlist[`autoBind]!enlist[1b];
    .ra.load .ra.corePath"utils/rest.q";          // .restgw.require* / .restgw.raise for the analytics handlers
    .restgw.query:{[target;query] .restgw.raise .kxgw.query[target;query]};
    .main.loadDir["Analytics"; first CLI_ARGS[`analyticsDir]];
    if[not `endpoints in key `; .ra.fatal["Analytics files defined no .endpoints entries"]];
    .log.info["Registering endpoints:\t",.j.j value 1_.endpoints[;`endpoint]];
    .rest.register ./: value value each 1_.endpoints;
    // .rest.init replaces .z.ph wholesale — map BAD_REQUEST signals to 400, then put the
    // metrics routes back in front of it
    .restgw.installBadRequest[];
    .metrics.install[];
 ];
if[.gw.noRest; .log.info["REST listener disabled (-noRest 1)"]];

// ── Extension point ──────────────────────────────────────────────────────
.ra.extend[];

if[not system"t"; system"t 60000"];
// a GW started ahead of its databases retries at the reconnect cadence, not on the 60 s tick
if[count .kxgw.down[]; .kxgw.i.fastOn[]];

.log.info[("GW successfully initialized on port [%s] with tiers [%s]"; `long$first system"p"; " " sv string .kxgw.tiers[])];

// ── Metrics ──────────────────────────────────────────────────────────────
.metrics.collectors[`gw]:{[]
    alive:select n:sum alive by tier:`$-1_/:string proc from CONNECTIONS;
    raze (
        .metrics.g[`gw_tiers; "Registered query tiers.";count .kxgw.TIERS];
        .metrics.g[`gw_connections_alive; "Alive DB connections across all tiers.";exec sum alive from CONNECTIONS];
        $[0=count alive; 0#.metrics.i.schema;
            raze .metrics.gl[`gw_tier_connections_alive;"Alive connections per tier label."]'[
                {enlist[`tier]!enlist string x} each exec tier from alive; exec n from alive]]
    )
 };
