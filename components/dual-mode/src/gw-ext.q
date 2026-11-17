// components/dual-mode/src/gw-ext.q — gateway extension: the search API
//
// Requires the query-api component (loaded first: dual-mode depends on it). Adds the search
// entry points on top of .api, registers the search targets, and tells the API which columns
// are heavy. With the core's synchronous dispatch a search target is handled here and sent to
// the hdb tier as (`.hdb.search; params); with query-scaling attached its dispatch routes the
// same target to a vector-capable worker (qp-ext.q / qr-ext.q).
if[not `api in key `; .ra.fatal["dual-mode gw-ext.q needs the query-api component loaded first"]];

.dm.vectors:.catalog.roles`vectors;

// SEARCH_PARAM_MODE (component.env): `permissive fills a missing `table (vectors role) and
// `index (hnsw0); `strict rejects the omission with the reference's messages. Read once at load.
.api.searchParamMode:$[0=count m:getenv`SEARCH_PARAM_MODE; `permissive; `$m];
if[not .api.searchParamMode in `permissive`strict;
    .ra.fatal["SEARCH_PARAM_MODE must be permissive or strict, got: ",string .api.searchParamMode]];
// Error contract: as every .api entry point, the search entry points below return
// `error`msg!(text;"") for a validation failure and never signal to the client — each is a
// trampoline through query-api's .api.i.guard around a signalling body (api.q).
// @desc Search configuration for clients/MCP: the parameter mode and the defaults it applies
.api.searchConfig:{[params] .api.i.guard[.api.i.searchConfig; enlist params]};
.api.i.searchConfig:{[params]
    `mode`defaultTable`defaultIndex`requiredVec`requiredTokens!(.api.searchParamMode;
        $[`permissive=.api.searchParamMode; .dm.vectors; `];
        $[`permissive=.api.searchParamMode; `hnsw0; `];
        $[`permissive=.api.searchParamMode; enlist `vector; `vector`table`index];
        $[`permissive=.api.searchParamMode; enlist `tokens; `tokens`table])
 };

// Heavy columns dropped from an all-columns .api.query projection unless includeHeavy
.api.heavyCols[.dm.vectors]:`denseVector`tokens;

// Search-result row shapes, for validating and casting an optional post-search `where`
.api.searchVecResultSchema  :`vectorID`date`distance!" df";
.api.searchTokensResultSchema:`vectorID`date`score!" df";

// Which target a dense search goes out as; the gpu component overrides this to route a GPU
// index name to its designated workers
.api.searchTargetFor:{[params] `searchVec};
// Backend-specific search parameters (`searchParams): the default accepts any dict; a backend
// component (gpu) replaces this with its key/enum checks. Must return the params or signal (the
// entry point's guard returns the signal to the client as the `error`msg dictionary).
.api.validateSearchParams:{[params] params};

// Shared validation of the optional post-search where filter against a result schema
.api.i.searchWhere:{[schema;params;what]
    if[not `where in key params; :params];
    if[not 99h=type params`where; '"where must be a dict"];
    wf:params`where;
    wfk:$[11h=type key wf; key wf; `$key wf];
    unknown:wfk except key schema;
    if[count unknown; '"Unknown where col(s) for ",what,": ",(" " sv string unknown)," - allowed: "," " sv string key schema];
    {if[99h=type x; nk:$[11h=type key x; key x; `$key x]; bad:nk except .api.whereOps;
        if[count bad; '"Unknown filter operator(s): "," " sv string bad]]} each value wf;
    casted:.api.castFilterValues[schema; wfk!value wf];
    params[`where]:.api.buildWhereClause[schema; casted];
    params
 };

.api.i.searchCommon:{[params]
    if[not `table in key params;
        if[`strict=.api.searchParamMode; '"Missing required param: table"];
        params[`table]:.dm.vectors];
    if[not -11h=type params`table; '"table must be a symbol"];
    .api.validateTable[params`table];
    if[`n in key params; if[not -7h=type params`n; '"n must be a long"]; if[1>params`n; '"n must be >= 1"]];
    if[`n_overfetch in key params;
        if[not -7h=type params`n_overfetch; '"n_overfetch must be a long"];
        if[1>params`n_overfetch; '"n_overfetch must be >= 1"];
        if[32<params`n_overfetch; '"n_overfetch must be <= 32"]];
    if[`query in key params; if[not 10h=type params`query; '"query must be a string"]];
    params
 };

// @desc Dense vector search. params: `vector (real/float list, required), `table (default the
// vectors role) and `index (default `hnsw0) — both required under SEARCH_PARAM_MODE=strict, `database, `n, `where (vectorID/date/distance),
// `n_overfetch, `includeVector, `includeDuplicates, `searchParams (backend-specific, see
// .api.validateSearchParams), `query (logged). Returns the .aiu envelope `success`result`error,
// or `error`msg!(text;"") for a validation failure.
.api.searchVec:{[params] .api.i.guard[.api.i.searchVec; enlist params]};
.api.i.searchVec:{[params]
    if[not 99h=type params; '"params must be a dict"];
    if[not `vector in key params; '"Missing required param: vector"];
    if[not type[params`vector] in 8 9h; '"vector must be a real or float list"];
    if[0=count params`vector; '"vector cannot be empty"];
    params:.api.i.searchCommon params;
    if[not `index in key params;
        if[`strict=.api.searchParamMode; '"Missing required param: index"];
        params[`index]:`hnsw0];
    if[not -11h=type params`index; '"index must be a symbol"];
    if[`database in key params; if[not -11h=type params`database; '"database must be a symbol"]];
    if[`includeVector in key params; if[not -1h=type params`includeVector; '"includeVector must be a boolean"]];
    if[`includeDuplicates in key params; if[not -1h=type params`includeDuplicates; '"includeDuplicates must be a boolean"]];
    if[`searchParams in key params;
        if[not 99h=type params`searchParams; '"searchParams must be a dict"];
        params:.api.validateSearchParams params];
    params:.api.i.searchWhere[.api.searchVecResultSchema; params; "searchVec"];
    if[`query in key params; .log.info[("searchVec: table=%s index=%s query=[%s]"; string params`table; string params`index; params`query)]];
    .kxgw.query[.api.searchTargetFor params; params]
 };

// @desc Sparse (BM25) search. params: `tokens (`long$id -> `long$count, required), `table
// (the vectors role; required under SEARCH_PARAM_MODE=strict), `n, `where (vectorID/date/score), `n_overfetch, `query. Returns a table,
// or `error`msg!(text;"") for a validation failure.
.api.searchTokens:{[params] .api.i.guard[.api.i.searchTokens; enlist params]};
.api.i.searchTokens:{[params]
    if[not 99h=type params; '"params must be a dict"];
    if[not `tokens in key params; '"Missing required param: tokens"];
    if[not 99h=type params`tokens; '"tokens must be a dict (`long$tokenID->`long$count)"];
    if[0=count params`tokens; '"tokens cannot be empty"];
    params:.api.i.searchCommon params;
    if[params[`table]<>.dm.vectors; '"No BM25 index for requested table"];
    params:.api.i.searchWhere[.api.searchTokensResultSchema; params; "searchTokens"];
    if[`query in key params; .log.info[("searchTokens: n_tokens=%d query=[%s]"; count params`tokens; params`query)]];
    .kxgw.query[`searchTokens; params]
 };

// @desc Indexes advertised by the answering HDB: (table; index; kind; column; dims; metric)
.api.listIndexes:{[params] .api.i.guard[.api.i.listIndexes; enlist params]};
.api.i.listIndexes:{[params]
    if[not ((::)~params) or 99h=type params; '"params must be a dict or (::)"];
    .kxgw.query[`hdb; ({[x] .hdb.indexList[]}; ::)]
 };

// ROUTED targets: under the core's synchronous dispatch the handler below is the implementation
// (an HDB-side call on the hdb tier); under query-scaling the GW skips it and sends the target
// to a vector-capable worker, whose executor is .qp.handlers[`searchVec|`searchTokens] in
// src/qp-ext.q. Both registrations add the target to .kxgw.targets.
.kxgw.addRoutedTarget[`searchVec;    {[p] .kxgw.i.one[`hdb; (`.hdb.search; p)]}];
.kxgw.addRoutedTarget[`searchTokens; {[p] .kxgw.i.one[`hdb; (`.hdb.searchTokens; p)]}];
// The search entry points end in .kxgw.query, so a direct call of one may be suspended by the
// deferred-sync GW (core 1.2.0 .kxgw.addEntryPoint)
.kxgw.addEntryPoint each `.api.searchVec`.api.searchTokens`.api.listIndexes;

.log.info["Dual-mode search API installed: .api.searchVec .api.searchTokens .api.listIndexes .api.searchConfig (SEARCH_PARAM_MODE=",string[.api.searchParamMode],")"];
