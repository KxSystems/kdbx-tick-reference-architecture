// components/query-api/src/api.q — the structured query API
//
// Loaded into the GW by gw-ext.q after the schema files. Provides the validated, structured
// query entry points that non-q callers (REST adapters, the MCP server, applications) use.
// Builds safe functional selects from validated parameters so upstream clients never execute
// arbitrary q; the raw .kxgw.query stays available for trusted callers.
//
// Surface area:
//   .api.query     — structured `?[t;w;b;c]` builder (table/target/where/by/aggs/cols)
//   .api.qsql      — free-form q select/exec passthrough with a parse-tree allowlist walk
//   .api.meta      — table inventory and column metadata from the hdb tier
//   .api.compareWindows (api-cmp.q) — two-window aggregate comparison
//
// Registry state owned here (read by the MCP server's live schema resource):
//   .api.schema            — table -> col!typeChar (plus the virtual `date on partitioned tables)
//   .api.tables            — queryable table names (the catalog's placement keys minus its
//                            staging tables, which no tier serves)
//   .api.partitionedTables — the catalog's partitioned tables
//   .api.heavyCols         — table -> columns dropped from an all-columns projection unless asked
//                            (empty here; the dual-mode component registers its vector columns)
//
// Targets are the GW's registered tiers plus `all (.kxgw.targets); placement comes from the
// deployment catalog (.catalog.allowed) and is enforced by every entry point: a table is sent
// only to a tier the catalog places it on, and `all fans out over the placed tiers only. Every
// entry point ends in .kxgw.query so it works with the core's synchronous dispatch and with
// query-scaling's deferred-sync dispatch unchanged.
//
// Error contract (the gateway's): an entry point NEVER signals to the client. A validation
// failure is returned as `error`msg!(text;"") — the shape .kxgw.query returns for an unknown
// target — and a tier or worker runtime failure keeps the shape the tier gives it,
// `error`msg!("RDB query failed";"type"). A direct caller tests `error in key r; the MCP
// server maps the text to its error classes. The validation helpers below still signal (a
// signal short-circuits the rest of a check with a clear message); the entry points are
// trampolines through .api.i.guard, the single boundary that turns a signal into the dict.

// Schema registry: table -> dict of (col -> type char)
.api.schema:()!();
// Allowed table names
.api.tables:`$();

// Tables that are date-partitioned on disk. The GW doesn't mount the HDB,
// so it can't infer this from `meta` — declare it explicitly here. For each
// table listed, .api.init augments .api.schema with the virtual `date`
// partition column (type char "d") so callers can filter / group / select
// by `date` exactly like a real schema column. Splayed/flat tables not in
// this list still need an explicit `date` column in their schema file to
// accept a `date` predicate.
.api.partitionedTables:.catalog.partitioned;

// Heavy columns: large per-row payloads (dense embedding vectors, sparse token
// dicts) that bloat the wire and are useless to most callers (especially LLMs).
// When a query projects ALL columns (empty `cols`) and hasn't opted in via
// `includeHeavy`, .api.query drops these so the DB never ships them. Explicit
// `cols` always win — list a heavy column there to get it regardless.
.api.heavyCols:(`symbol$())!();

// Initialise from loaded schema files
// Every column name across every table (for the bare-column exception in .api.qsqlCheck).
// Indexed per table: a dictionary of same-shaped dictionaries collapses into a table, so
// `value .api.schema` is not a safe way to enumerate it.
.api.allCols:`symbol$();
.api.i.refreshCols:{[] .api.allCols::distinct raze {[t] key .api.schema t} each .api.tables};

.api.init:{[]
    if[count (key .catalog.placement) except tables[]; '"Catalog table missing from SCHEMA_DIR"];
    // Queryable tables only: a staging table (empty placement — it rides the tickerplant into the
    // RTE and is served by no tier) is not exposed, so .api.tables, .api.meta and .api.query
    // agree on what a client may ask for
    .api.tables:(key .catalog.placement) except .catalog.staging[];
    .api.schema:.api.tables!{(cols x)!(value meta[x])`t} each .api.tables;
    // Augment partitioned tables with the virtual `date` column. Skip any
    // listed table that isn't actually in the schema (typo / future drift).
    {[t]
        if[not t in key .api.schema; :()];
        .api.schema[t]:.api.schema[t],(enlist`date)!enlist "d";
     } each .api.partitionedTables;
    .api.i.refreshCols[];
    .log.info[("API layer initialised. Tables: %s; partitioned: %s";
        .api.tables; .api.partitionedTables inter .api.tables)];
 };

// ── Entry-point boundary ─────────────────────────────────────────────────
// The one place a signal becomes the client's `error`msg!(text;"") dictionary. Every entry point
// (.api.query, .api.qsql, .api.meta, .api.compareWindows, and dual-mode's search entry points)
// is `{[args] .api.i.guard[.api.i.<body>; enlist args]}`: the body validates with signalling
// helpers and ends in .kxgw.query; the guard traps the body with `.`, so a signal anywhere in it
// — a validation helper, a type error on garbage input, a dispatch that cannot reach the router
// — is returned, never raised. A body that completes returns the .kxgw.query reply untouched
// (under query-scaling that is the .kxgw.deferred marker: the client's message is already
// suspended with -30!, which a trap around the call does not disturb). A tier's own failure
// arrives through .kxgw.i.one as `error`msg!("RDB query failed";"type") and passes through.
.api.i.fail:{[e] `error`msg!(e;"")};
.api.i.guard:{[body;args] .[body; args; .api.i.fail]};
// Render a parameter key for a message: symbols plain, anything else as q would print it
.api.i.str:{[x] $[-11h=type x; string x; 10h=type x; x; .Q.s1 x]};

// ── Validation ───────────────────────────────────────────────────────────

.api.validateTable:{[tab]
    if[not tab in .api.tables; '"Unknown table: ",string tab];
 };

.api.validateTarget:{[target]
    if[not target in .kxgw.targets; '"Invalid target: must be one of ",", " sv string .kxgw.targets];
 };

// Tiers an `all request actually touches for a table: the registered tiers the catalog places it on
.api.tiersFor:{[tab] t:.kxgw.tiers[]; t where .catalog.allowed[tab] each t};

// Structured where-clause operators. A filter value may be a tag-dict of the
// form `op!arg (e.g. (enlist`in)!enlist `AAPL`MSFT, or `gte`lte!(d1;d2)) —
// one or more ops, each producing a single parse-tree triple. Legacy forms
// (bare scalar = equality, bare 2-element list = within) still work.
.api.whereOps:`in`within`gte`lte`gt`lt`eq;

.api.validateFilters:{[tab;filters]
    if[count filters;
        unknown:(key filters) except key .api.schema[tab];
        if[count unknown; '"Unknown filter column(s) for ",string[tab],": "," " sv string unknown];
        // A 99h-typed filter value is interpreted as a tag-dict (op->arg);
        // any key outside .api.whereOps is rejected here so callers see the
        // typo before parse-tree construction. Inner keys may arrive as
        // char vectors from pykx — normalise to syms before the membership
        // check.
        {if[99h=type x;
            nk:$[11h=type key x; key x; `$key x];
            badOps:nk except .api.whereOps;
            if[count badOps; '"Unknown filter operator(s): "," " sv string badOps]];
         } each value filters;
    ];
 };

// Hard rule: queries against a date-partitioned table on `target=hdb`
// must include a `date` predicate. Without one, q walks every partition on
// disk before the where-clause runs — fatal for chatbot latency on a
// multi-year HDB. Enforced HERE (q-side) so direct q clients can't bypass
// what the MCP layer already enforces. RDB has no partitioning so the rule
// only applies to HDB-touching targets.
.api.validateDateFilter:{[tab;target;filters]
    if[not tab in .api.partitionedTables; :()];
    if[not target in `hdb`all; :()];
    if[`date in key filters; :()];
    '"HDB queries on '",string[tab],"' must include a `date` filter to avoid ",
     "scanning every partition. Example: `where!enlist (enlist `date)!enlist ",
     "(enlist`gte)!enlist 2026.01.01 (i.e. date >= 2026.01.01)."
 };

.api.validateCols:{[tab;c]
    if[count c;
        unknown:c except key .api.schema[tab];
        if[count unknown; '"Unknown select column(s) for ",string[tab],": "," " sv string unknown];
    ];
 };

// Aggregation function allowlist. Resolves to the actual function value at
// parse-tree build time via .api.aggFuncMap. Anything outside this list is
// rejected before the parse tree is constructed — no `set`, `value`, etc.
.api.aggFuncs:`avg`sum`min`max`count`dev`var`first`last`med;
.api.aggFuncMap:.api.aggFuncs!(avg;sum;min;max;count;dev;var;first;last;med);

.api.validateBy:{[tab;byCols]
    if[0=count byCols; :()];
    bc:(),byCols;
    if[not 11h=type bc; '"by columns must be symbol(s)"];
    unknown:bc except key .api.schema[tab];
    if[count unknown; '"Unknown by column(s) for ",string[tab],": "," " sv string unknown];
 };

// Validate a single (funcSym;colSym) tuple against the agg-function allowlist
// and the table's schema. `i is allowed as the source col (q's implicit row
// index — used by row-counting aggs like (count;`i)).
.api.i.checkAgg:{[schemaCols;v]
    if[not 2=count v; '"each agg value must be (func;col)"];
    if[not 11h=type v; '"each agg value must be (funcSym;colSym)"];
    f:v 0; c:v 1;
    if[not f in .api.aggFuncs; '"Forbidden agg function: ",string f];
    if[(c<>`i) and not c in schemaCols; '"Unknown agg column: ",string c];
 };

// aggs is a dict: name!(funcSym;colSym), e.g. `avgPx`n!((`avg;`price);(`count;`i)).
// Validates: shape (dict of 2-element sym lists); func in allowlist; col in
// schema OR is `i.
.api.validateAggs:{[tab;aggs]
    if[0=count aggs; :()];
    if[not 99h=type aggs; '"aggs must be a dict"];
    if[not 11h=type key aggs; '"aggs keys must be symbols"];
    .api.i.checkAgg[key .api.schema[tab];] each value aggs;
 };

// ── Filter coercion + where-clause building ──────────────────────────────
// .api.castFilterValues and .api.buildWhereClause are factored so the search
// dispatch (.api.searchVec / .api.searchTokens) can reuse the same coercion
// and parse-tree builder against the search-result row shape, not just full
// table schemas.

// Cast a scalar string to a q type by its type char (matches .api.schema).
// Covers every kdb+ temporal type so callers can pass dates / timestamps /
// months / datetimes / timespans / seconds / minutes / times verbatim — the
// q literal parser does the heavy lifting (`"D"$x`, `"P"$x` etc). Bad input
// is trapped and rethrown with the type char in the message so the LLM /
// caller learns which format was expected. Non-string inputs (real atoms,
// pre-cast values from pykx) pass through untouched.
//   s  symbol      g  guid                 p  timestamp (P)
//   m  month (M)   d  date (D)             z  datetime  (Z, deprecated)
//   n  timespan(N) u  minute (U)           v  second    (V)
//   t  time (T)
.api.i.castScalar:{[ty;v]
    if[not 10h=type v; :v];
    if[0=count v; :v];                              // empty string: pass through (intent: null)
    r:.[{[t;val]
        $[t="s"; `$val;
          t="g"; "G"$val;
          t="p"; "P"$val;
          t="m"; "M"$val;
          t="d"; "D"$val;
          t="z"; "Z"$val;
          t="n"; "N"$val;
          t="u"; "U"$val;
          t="v"; "V"$val;
          t="t"; "T"$val;
          val]};
      (ty;v);
      {[v;t;err] '"Invalid kdb+ literal '",v,"' for type '",enlist[t],"': ",err}[v;ty]];
    // q's temporal casts return null (0Nd, 0Np, …) for unparseable strings
    // instead of signalling — convert that to a friendly error so bad input
    // doesn't silently produce null and miss every row at query time. Only
    // applies to the temporal casts: `s`/`g` yield meaningful values for ""
    // (back-tick empty / null-guid), and passthrough types (string columns,
    // " ") return the char vector itself — `null` on that is a bool vector.
    // Nested if: q's `and` is not short-circuit, and `null r` on a passthrough
    // char vector is itself a bool vector. Plain ASCII in the message: an em dash was
    // garbled on its way through the MCP server.
    if[ty in "pmdznuvt";
        if[null r;
            '"Invalid kdb+ literal '",v,"' for type '",enlist[ty],"' - produced null"]];
    r
 };

// Cast a single filter value (scalar, list, or tag-dict) by the column type.
// Tag-dict op values are themselves scalars or lists, so we descend one
// level — `in`/`within` get their inner list element-wise; `gte`/`lte`/etc
// get their inner scalar cast. Inner tag-dict keys may arrive as char
// vectors from pykx — normalise to syms before recognising the op set.
.api.i.castValue:{[ty;val]
    castInner:{[ty;iv]
        $[(0h=type iv) and (0<count iv) and 10h=type first iv;
              .api.i.castScalar[ty;] each iv;
              .api.i.castScalar[ty;iv]]};
    if[99h=type val;
        nk:$[11h=type key val; key val; `$key val];
        if[(0<count nk) and all nk in .api.whereOps;
            :nk!castInner[ty;] each value val]];
    $[
        (0h=type val) and (0<count val) and 10h=type first val;
            .api.i.castScalar[ty;] each val;
        .api.i.castScalar[ty;val]
    ]};

// Cast every filter value against a schema dict (col -> type char). Returns
// a normalised filter dict with sym keys + cast values. Char-vector keys
// (from pykx side) are folded to symbols.
.api.castFilterValues:{[schema;filters]
    if[0=count filters; :filters];
    k:$[11h=type key filters; key filters; `$key filters];
    k!.api.i.castValue '[schema k; value filters]
 };

// Convenience: cast using a registered table's schema.
.api.castFilters:{[tab;filters]
    .api.castFilterValues[.api.schema tab; filters]
 };

// Row-wise match for " "-typed (nested / string) columns, embedded as a
// self-contained lambda in the parse tree (the remote DB doesn't load api.q,
// so it must not reference any .api globals). Handles both cell shapes:
//   - list-of-strings cells (content.vectorID)          -> per-cell membership
//   - flat string cells (sourceDealId, content, ...) -> exact-match `in`
.api.i.cellMatchFn:{[x;y] $[0=count x; 0#0b; 0h=type first x; any each x in\: y; x in y]};

// Normalise one (col, value) into a list of parse-tree (op; col; arg)
// triples. Tag-dict values emit one triple per op; legacy values fall
// through the original equality / within / list-membership inference.
// Inner tag-dict keys may arrive as char vectors from pykx — normalise
// to syms before deciding which branch applies.
.api.i.normaliseFilter:{[listCols;toSyms;toMatch;col;val]
    listCol:col in listCols;
    if[99h=type val;
        nk:$[11h=type key val; key val; `$key val];
        if[(0<count nk) and all nk in .api.whereOps;
            :{[col;listCol;toSyms;toMatch;op;arg]
                $[op=`in;
                    $[listCol;
                        // Project the match values INTO the lambda rather than
                        // passing them as a parse-tree arg — a bare general
                        // list (mixed syms+strings) in arg position would be
                        // re-evaluated as a sub-parse-tree by the functional
                        // WHERE evaluator and error.
                        (.api.i.cellMatchFn[;toMatch arg]; col);
                        // Wrap the sym list in `enlist` so the functional-WHERE
                        // evaluator treats it as a literal. A bare sym list
                        // (type 11h) gets interpreted as a list of column
                        // references and errors with the first unknown sym.
                        // `enlist syms` is a 1-element generic list — q's `in`
                        // unboxes it correctly. Works for both single-elt and
                        // multi-elt cases (verified empirically).
                        (in; col; enlist toSyms arg)];
                  op=`within;
                    (within; col; arg);
                  op=`eq;
                    $[-11h=type arg; (=; col; enlist arg); (=; col; arg)];
                  op=`gte; (>=; col; arg);
                  op=`lte; (<=; col; arg);
                  op=`gt;  (>;  col; arg);
                  op=`lt;  (<;  col; arg);
                    '"unreachable filter op: ",string op]
             }[col;listCol;toSyms;toMatch] ./: flip (nk; value val)]];
    enlist $[listCol;
        // Projection embeds the literal match list — see the `in` branch note.
        (.api.i.cellMatchFn[;toMatch val]; col);
      (2=count val) and 0h<=type val;
        (within; col; val);
      -11h=type val;
        (=; col; enlist val);
        (=; col; val)
    ]
 };

// Build a where-clause (list of parse-tree triples) from a filter dict
// against an arbitrary schema (col!typeChar). Used by .api.buildQuery
// (full table schema) and the search dispatch (search-result shape).
.api.buildWhereClause:{[schema;filters]
    if[0=count filters; :()];
    // " " = in-memory general-list columns (schema templates); "C" = the same
    // columns when meta is taken from an on-disk splay (nested char reports C).
    listCols:where schema in " C";
    toSyms:{
        $[10h=type x;                                          enlist `$x;
          (0h=type x) and (0<count x) and all 10h=type each x; `$x;
          -11h=type x;                                         enlist x;
          11h=type x;                                          x;
                                                                (),x]};
    // For " "-typed columns: normalise the filter value to a list of strings
    // (sym inputs from q clients are stringified) for .api.i.cellMatchFn.
    toMatch:{[toSyms;x] string each toSyms x}[toSyms];
    raze .api.i.normaliseFilter[listCols;toSyms;toMatch;] ./: flip (key filters; value filters)
 };

// ── Query building ───────────────────────────────────────────────────────

// Build a functional select projection from validated inputs.
// Returns a projection that QP sends to the DB for remote execution:
//   ({[t;w;g;c] ?[t;w;g;c]}; tab; whereClause; byClause; colDict)
//
// byClause:
//   0b                     — no group-by
//   `sym!`sym dict          — group by sym
//   `sym`day!`sym`day dict  — group by sym, day
//   never 1b — that would make it a functional exec; assertion below.
//
// colDict mixes passthrough columns and aggregations. Passthrough cols
// project as name!name (the column itself); aggs project as
// name!(funcRef;`col), where funcRef is resolved from the .api.aggFuncs
// allowlist via .api.aggFuncMap. Anything outside that allowlist has
// already been rejected by .api.validateAggs.
.api.buildQuery:{[tab;filters;selCols;byCols;aggs]
    // Partition pruning: q applies where sub-phrases left-to-right, so on a
    // date-partitioned table the `date` constraint must be the FIRST phrase or
    // q can't eliminate partitions before the other predicates run. Float any
    // `date` filter to the front regardless of the order the caller (e.g. the
    // LLM) supplied. No-op when there's no `date` predicate.
    if[`date in key filters; filters:(`date,(key filters) except `date)#filters];
    wc:.api.buildWhereClause[.api.schema tab; filters];

    // By clause
    bcl:(),byCols;
    bc:$[0=count bcl; 0b; bcl!bcl];

    // Column dict: passthrough cols + agg expressions. Aggs use the
    // resolved function value (avg, sum, ...) — never the symbol — so the
    // remote DB sees a plain parse tree, not something it has to re-evaluate.
    cd:();
    if[count selCols; sc:(),selCols; cd:sc!sc];
    if[count aggs;
        aggTrees:{(.api.aggFuncMap[x 0]; x 1)} each value aggs;
        cd:$[0=count cd; key[aggs]!aggTrees; cd,key[aggs]!aggTrees];
    ];

    // Sanity: never produce a functional exec (1b in the by slot).
    if[bc~1b; '"buildQuery sanity: by-clause must not be 1b"];

    ({[t;w;g;c] ?[t;w;g;c]}; tab; wc; bc; cd)
 };

// ── Structured query entry point ─────────────────────────────────────────

// Structured query - validates inputs then dispatches via .kxgw.query.
// Params dict:
//   `table   (sym, required)      - table name (must exist in schema registry)
//   `target  (sym, required)      - `rdb or `hdb (`both is rejected: one tier per call)
//   `where   (dict, optional)     - col!value filters. Three accepted shapes:
//                                     1. Bare scalar      - equality
//                                     2. Bare 2-elt list  - within range (legacy)
//                                     3. Tag-dict op->arg - structured operator
//                                        ops: `in `within `gte `lte `gt `lt `eq
//                                        e.g. `sym!enlist (enlist`in)!enlist `AAPL`MSFT
//                                             `timeWindow!enlist `gte`lte!(d1;d2)
//   `cols    (sym list, optional) - columns to return (empty = all)
//   `by      (sym/sym list, opt)  - group-by columns
//   `aggs    (dict, optional)     - name!(funcSym;colSym). Allowed funcs:
//                                   avg sum min max count dev var first last med.
//                                   Use `i for the implicit row-index col.
//   `includeHeavy (bool, optional)- when 1b, an all-columns query (empty `cols`)
//                                   keeps the heavy columns (.api.heavyCols,
//                                   e.g. vectors denseVector/tokens). Default
//                                   0b: they're dropped so the big columns never
//                                   cross the wire. No effect when `cols` is set
//                                   (list a heavy column there to get it).
// Any other key is rejected (.api.queryParams), so a misspelt or unsupported key — `limit`,
// which the MCP server applies on its side — fails loudly instead of being ignored.
//
// Returns the .kxgw.query result, or `error`msg!(text;"") for a validation failure (never
// signals: see .api.i.guard).
//
// Usage:
//   h (`.api.query; `table`target!(`energy;`rdb))
//   h (`.api.query; `table`target`where!(`energy;`rdb;`time`sym!((15:34;15:35);`AAPL)))
//   h (`.api.query; `table`target`where!(`energy;`hdb;
//       (enlist `sym)!enlist (enlist `in)!enlist `AAPL`MSFT`GOOG))
//   h (`.api.query; `table`target`where!(`energy;`hdb;
//       (enlist `timeWindow)!enlist `gte`lte!(2026.01.01;2026.06.30)))
//   h (`.api.query; `table`target`cols!(`energy;`hdb;`time`consumption))
//   h (`.api.query; `table`target`by`aggs!(`energy;`rdb;`sym;
//       `avgC`n!((`avg;`consumption);(`count;`i))))
.api.queryParams:`table`target`where`cols`by`aggs`includeHeavy;
.api.query:{[params] .api.i.guard[.api.i.query; enlist params]};
.api.i.query:{[params]
    if[not 99h=type params; '"params must be a dict"];
    if[not `table in key params; '"Missing required param: table"];
    if[not `target in key params; '"Missing required param: target"];
    if[count bad:(key params) except .api.queryParams;
        '"Unknown param(s): ",(" " sv .api.i.str each bad),"; allowed: "," " sv string .api.queryParams];
    tab:params`table;
    target:params`target;
    .api.validateTable[tab];
    .api.validateTarget[target];
    if[not .catalog.allowed[tab;target]; '"Table is not available on requested target: ",string tab];
    filters:$[`where in key params; params`where; ()!()];
    selCols:$[`cols in key params; params`cols; `$()];
    byCols :$[`by    in key params; params`by;    `$()];
    aggs   :$[`aggs  in key params; params`aggs;  ()!()];
    includeHeavy:$[`includeHeavy in key params; params`includeHeavy; 0b];
    .api.validateFilters[tab;filters];
    // String literals are cast by column type (dates, timestamps, symbols given as text);
    // already-typed values pass through untouched
    filters:.api.castFilters[tab;filters];
    .api.validateCols[tab;selCols];
    .api.validateBy[tab;byCols];
    .api.validateAggs[tab;aggs];
    .api.validateDateFilter[tab;target;filters];
    // Heavy-column default drop. When the caller projects all columns (empty
    // `cols`, no `aggs`) and hasn't set includeHeavy, replace the implicit
    // all-cols projection with all-EXCEPT-heavy so the DB never ships the big
    // denseVector/tokens columns. Explicit `cols` / `aggs` are left untouched.
    if[(0=count selCols) and (0=count aggs) and not includeHeavy;
        heavy:$[tab in key .api.heavyCols; .api.heavyCols tab; `$()];
        if[count heavy; selCols:(key .api.schema tab) except heavy]];
    // Fan-out: the same logical query on every tier the catalog places the table on. Only the
    // hdb tier has the virtual `date` partition column, so the `date` predicate (and a `date`
    // projection) is stripped from every other leg; the hdb leg keeps it for partition pruning.
    if[target=`all;
        tiers:.api.tiersFor tab;
        legs:{[tab;filters;selCols;byCols;aggs;t]
            f:$[t=`hdb; filters; filters _ `date];
            c:$[(t=`hdb) or 0=count selCols; selCols; selCols except `date];
            .api.buildQuery[tab;f;c;byCols;aggs]}[tab;filters;selCols;byCols;aggs] each tiers;
        :.kxgw.query[`all; tiers!legs]];
    q:.api.buildQuery[tab;filters;selCols;byCols;aggs];
    .kxgw.query[target;q]
 };

// ── Free-form q-SQL passthrough ──────────────────────────────────────────
// Dispatch a parsed select/exec against rdb or hdb. Lighter than .api.query
// (no schema validation), heavier than raw .kxgw.query (each query must parse
// to a read-only select).
//
// Defence in depth, all run on GW before -30! is invoked:
//   1. Top-level parse-tree head must be `?  (select / exec).
//      Catches: delete / update / upsert (parse to `!), `:` assignment,
//      `system`, raw value/eval calls, etc. when at the top.
//   2. Stringified parse tree is searched for forbidden tokens, catching
//      nested side-effects like `select x:0:":/etc/passwd" from t` or
//      `select system"…" from t` that survive the head check because the
//      head is still `?.
// Last expression must be `.kxgw.query` so the GW's deferred-sync owns the
// IPC response — do not append code below it.
//
// Usage:
//   h (`.api.qsql; `rdb;  "select from energy where sym=`BLOWER78_1")
//   h (`.api.qsql; `hdb;  "select count i by sym from energy where date=2026.04.01")
//   h (`.api.qsql; `all;  "select count i from energy")                     / every tier
//   h (`.api.qsql; `all;  `rdb`hdb!("select from energy"; "select from energy where date=.z.d-1"))

// ── Parse-tree validation: allowlist, by identity ────────────────────────
//
// This replaces a blocklist of forbidden symbol NAMES
//   `system`value`eval`set`hopen`hclose`hdel`hcount`read0`read1`exit`…
// which could never fire: every one of those words parses to a function VALUE,
// not a -11h symbol (system→105h, value/hopen/hclose/hdel/read0/read1/exit→101h,
// eval/hcount/upsert→104h, set→100h, insert→102h). Measured: none is -11h, so
// the blocklist branch was unreachable for all 15 entries. The walk also only
// recursed into type 0h — leaving lambdas opaque and never descending the
// select's own column dict (99h) — and was backed by a substring scan of
// .Q.s1, which truncates its output, so a payload could simply be pushed past
// the truncation boundary.
//
// Verified bypasses that passed every old check and executed on the DB:
//   select b:{system"id"}[] from tab
//   select from t where a=count value "getenv`HOME"
//   select from t where a=count hcount`:/etc/passwd
//   select from t where a=hopen `::5000
//   exec {`PWNED set 42}[] from tab
//
// So: deny by default, on two axes.
//
// 1. A function VALUE is permitted only if it is IDENTICAL (~) to something on
//    the allowlist. An inline lambda is therefore rejected unless it is literally
//    the same value as a declared function (`{x+y}` is .func.addition — same
//    value, same semantics, so permitting it gains an attacker nothing).
//
// 2. A NAME in applied position is permitted only if it is a declared function
//    in .api.qsqlAllowedNamespaces. This axis is not optional: `parse` does not
//    resolve a dotted name at all, so `.q.value`, `.hdb.reload` and
//    `.func.addition` all arrive as bare symbols and cannot be told apart by
//    identity. Applied position means head position (`.Q.dd[`a;`b]` parses to
//    (`.Q.dd;`a;`b)) AND the function slot of anything higher-order —
//    `select `.q.value each c from t` was a full eval that passed the
//    head-only check. See .api.qsqlHigherOrderSrc.
//
// A symbol NOT in applied position is data and is left alone — it has to be:
// `.z.d` does not resolve at parse either, so `select from t where d=.z.d-1`
// carries it as a symbol.

// Read-only primitives permitted in a query. Deliberately excluded: anything
// that evaluates (value/eval/reval/get/parse), touches the filesystem or
// network (0:/1:/2:/read0/read1/save/load/dsave/hopen/hclose/hdel/hcount/key),
// mutates (set/insert/upsert/delete/update/!/xasc/xdesc — `sym xasc `:/path`
// sorts a table ON DISK), shells out (system/exit), or dispatches dynamically
// (@ and . apply a name, so `.[`x;…]` would amend by name).
.api.qsqlAllowedFnNames:(
    "=";"<>";"<";">";"<=";">=";"~";"not";"and";"or";"any";"all";"null";
    "+";"-";"*";"%";"neg";"abs";"sqrt";"log";"exp";"xexp";"floor";"ceiling";
    "signum";"reciprocal";"mod";"div";"sum";"prd";
    "count";"avg";"min";"max";"first";"last";"dev";"var";"med";"sdev";"svar";
    "wavg";"wsum";"cor";"cov";"distinct";
    "sums";"prds";"maxs";"mins";"avgs";"deltas";"ratios";"fills";"xbar";
    "mavg";"msum";"mcount";"mmax";"mmin";"mdev";
    "like";"ss";"upper";"lower";"trim";"ltrim";"rtrim";"string";"sv";"vs";
    "til";"enlist";"reverse";"asc";"desc";"iasc";"idesc";"rank";"sublist";
    "raze";"except";"inter";"union";"where";"group";"flip";"cols";"xcol";"xcols";
    "in";"within";"type";"cast";
    "each";"over";"scan";"prior");

// Known-safe example queries. Every function node reachable in these is added
// to the allowlist, which picks up the internal forms that q's own keywords
// expand to (e.g. `count each x` contains the k-lambda k){x'y}, and the ' each
// adverb as a 103h primitive) without having to name them.
.api.qsqlSafeExprSrc:(
    "select from t";
    "select from t where 0<count each c";
    "select sum p, cnt:count i by 5 xbar t.minute from t";
    "select from t where s in `A`B, p within 1 100, c like \"*x*\"";
    "select from t where d=.z.d-1, d>=.z.d-7";
    "select from t where d=first d";
    "exec distinct s from t";
    "select avg p, max p by s from t";
    "select count i by s from t");

// Non-table symbols permitted in applied (head) position. `by` is a parse-tree
// marker in the `by`-after-`from` select form, not a callable — see the head
// check in .api.qsqlCheck.
.api.qsqlHeadSyms:enlist `by;

// Namespaces whose functions may be called from a query. A function defined
// here is permitted by IDENTITY (the same ~ test as a primitive), so declaring
// one is just defining it — there is no second list to maintain.
//
// Two conditions, both load-bearing: the namespace must be listed here, and it
// must be loaded IN THE GW (parse resolves a name to its value only where that
// name is defined — an unresolved name stays a symbol and is rejected below as
// dynamic dispatch). Never add `.q`, `.Q` or `.z`: those hold value/eval/system
// and the file and handle primitives.
.api.qsqlAllowedNamespaces:`.func`.analytics;

// Higher-order functions APPLY an argument, so a symbol passed to one is
// dispatch by name just as surely as a symbol in head position — this is the
// bypass the head-only check missed:
//
//   select `.q.value each c from t     -> full eval on the DB
//   select `.hdb.reload each p from t  -> arbitrary named function on the HDB
//
// Both parse to a general list whose HEAD is the allowlisted each k-lambda and
// whose ARGUMENT is a bare symbol, so every node passed. Verified: the parse
// tree keeps `.q.value as a plain symbol, and at runtime
// `.q.value each enlist "6*7" returns 42.
//
// A blanket ban on symbols is not available: `.z.d does NOT resolve at parse
// either (`select from t where d=.z.d` carries `.z.d as a symbol, resolved on
// the DB), and that is a normal query. So the rule has to be positional —
// symbols are data everywhere EXCEPT as an argument to something that applies
// them.
// Only the keyword forms are listed: the ADVERBS are matched by type instead.
// `parse "x'y"` signals, so harvesting them from source text is not available —
// and it isn't needed, because 103h IS the iterator/adverb type (102h is binary
// operators like `=`, which are not higher-order, so don't widen this to 102h).
.api.qsqlHigherOrderSrc:("x each y";"x over y";"x scan y";"x prior y");

// Is this node something that APPLIES an argument?
.api.i.isHigherOrder:{[f] (103h=type f) or any .api.qsqlHigherOrderFns ~\: f};

// Collect every function-valued node in a parse tree (used to build the
// allowlist from the safe examples above).
.api.i.treeFns:{[pt]
    t:type pt;
    $[t in 100 101 102 103h; enlist pt;
      t in 104 105 106 107h; raze .api.i.treeFns each value pt;
      0h=t;                  raze .api.i.treeFns each pt;
      99h=t;                 raze .api.i.treeFns each (key pt; value pt);
      ()]
 };

// Resolve names to values, dropping any this q build doesn't define. The trap handler receives
// the error TEXT, so it is the handler that drops the name (Q1: @[value;x;::] kept the text on
// the list as a string) and warns with it — a missing optional module must not stop the GW
// (decision D2, reports/2026-11-04-unit-findings-requirements.md).
.api.i.resolveFnNames:{[names]
    r:{@[value; x; {[n;e] .log.warn["qsql allowlist: dropping unresolved function name ",.Q.s1[n]," (",e,")"]; (::)}[x]]} each names;
    r where not (::)~/: r
 };

// Fully-qualified names of the functions defined in an allowlisted namespace.
//
// Matching NAMES, not values, is deliberate and required: `parse` does not
// resolve a dotted name at all. `select .func.addition[p;p] from t` carries
// `.func.addition as a bare SYMBOL, exactly like `.z.d does — so an
// identity-only allowlist could never permit it. (Undotted globals DO resolve,
// which is why `value`/`hopen` arrive as function values.)
//
// Membership is precomputed, so a query-time check never calls `value` on a
// client-supplied symbol.
.api.i.nsFnSyms:{[nss]
    raze {[ns]
        d:@[value; ns; ()!()];
        if[not 99h=type d; :`$()];
        nm:key d;
        nm:nm where (0<count each string nm) and (type each value d) in 100 101 102 103 104 105 106 107h;
        `$(string[ns],"."),/:string nm
     } each nss
 };

// Every function VALUE defined in an allowlisted namespace — for the undotted
// case and for a value that reaches the walk already resolved.
.api.i.nsFns:{[nss]
    raze {[ns]
        d:@[value; ns; ()!()];
        if[not 99h=type d; :()];
        // the namespace dictionary's empty-symbol entry is :: (101h): excluded by key, as
        // .api.i.nsFnSyms does, so the identity primitive is never allowlisted (Q2)
        nm:key d; v:value d;
        v where (0<count each string nm) and (type each v) in 100 101 102 103 104 105 106 107h
     } each nss
 };

.api.qsqlAllowedFns: distinct
    (.api.i.resolveFnNames .api.qsqlAllowedFnNames),
    (.api.i.nsFns .api.qsqlAllowedNamespaces),
    raze .api.i.treeFns each @[parse; ; ()] each .api.qsqlSafeExprSrc;

// Names callable from a query (see .api.i.nsFnSyms).
.api.qsqlAllowedFnSyms: .api.i.nsFnSyms .api.qsqlAllowedNamespaces;

// Functions that APPLY an argument — see .api.qsqlHigherOrderSrc.
.api.qsqlHigherOrderFns: distinct
    raze .api.i.treeFns each @[parse; ; ()] each .api.qsqlHigherOrderSrc;

// Re-collect the namespace functions. Call after loading a namespace of
// query-callable analytics, so its functions become permitted without a restart.
.api.qsqlRefreshAllowed:{[]
    .api.qsqlAllowedFns::    distinct .api.qsqlAllowedFns,
        .api.i.nsFns .api.qsqlAllowedNamespaces;
    .api.qsqlAllowedFnSyms:: distinct .api.qsqlAllowedFnSyms,
        .api.i.nsFnSyms .api.qsqlAllowedNamespaces;
    count .api.qsqlAllowedFnSyms
 };

// Reference value for the select/exec parse-tree head. Both `select` and
// `exec` parse to a 5-element list starting with the q operator `?` (the
// functional select/exec primitive, type 102h). We capture it ONCE at init
// time and compare with match (`~`) — `parse` returns the operator VALUE
// (not the symbol \`?), so an `=`/sym comparison silently rejects every
// valid select. Captured against `select from x` so we don't depend on any
// runtime-defined table.
.api.qsqlSelectHead: first parse "select from x";

// Validate one query string: must parse, must be a select/exec, must pass the allowlist walk.
// Returns the parse tree (for the placement check).
.api.i.qsqlValidate:{[query]
    if[not 10h=type query; '"query must be a string"];
    pt:@[parse;query;{'"Parse error: ",x}];
    head:$[0h=type pt; first pt; pt];
    if[not head ~ .api.qsqlSelectHead;
       '"Only select/exec queries allowed; got head: ",.Q.s1 head];
    .api.qsqlCheck pt;
    pt
 };

// ── Placement of a free-form query ───────────────────────────────────────
// The tables a validated select/exec reads are the table slot (element 1) of every select node
// in the tree: the outer one, a select nested in the table slot (`select from select from t`)
// and one nested in a where clause (`... where p in exec p from q`). A symbol directly in the
// slot is the table named — known or not, it is checked, so `select from nosuch` is rejected
// here with "Unknown table" instead of failing on the tier. Inside a table-slot EXPRESSION
// (`5#trade`, the `by`-after-`from` form (`trade;(`by;`sym))) a symbol counts only when it
// names a registered table: the others are function names or the `by marker.
.api.i.isSelect:{[x] $[0h=type x; (1<count x) and (first x)~.api.qsqlSelectHead; 0b]};
.api.i.qsqlTables:{[pt]
    if[99h=type pt; :distinct raze .api.i.qsqlTables each value pt];
    if[not 0h=type pt; :`$()];
    own:$[.api.i.isSelect pt; .api.i.tableSlot pt 1; `$()];
    distinct own,raze .api.i.qsqlTables each pt
 };
.api.i.tableSlot:{[s] $[-11h=type s; enlist s; .api.i.tableRefs s]};
.api.i.tableRefs:{[x]
    $[-11h=type x;        $[x in .api.tables; enlist x; `$()];
      .api.i.isSelect x;  .api.i.qsqlTables x;
      0h=type x;          distinct raze .api.i.tableRefs each x;
      99h=type x;         distinct raze .api.i.tableRefs each value x;
      `$()]
 };
// Every table read must be known and placed on the tier the query goes to (the rejection and
// its text are .api.query's)
.api.i.qsqlAllowed:{[tier;tabs]
    {[tier;t]
        .api.validateTable t;
        if[not .catalog.allowed[t;tier]; '"Table is not available on requested target: ",string t]
     }[tier] each tabs;
 };
// The tiers an `all query fans out to: those the catalog places every table it reads on
// (every registered tier when it names none)
.api.i.qsqlTiers:{[tabs]
    .api.validateTable each tabs;
    tiers:.kxgw.tiers[];
    placed:tiers where {[tabs;tier] all .catalog.allowed[;tier] each tabs}[tabs] each tiers;
    if[0=count placed; '"Table is not available on requested target: "," " sv string tabs];
    placed
 };

// Free-form select/exec on one target. Returns the .kxgw.query result, or `error`msg!(text;"")
// for a validation failure (never signals: see .api.i.guard).
.api.qsql:{[target;query] .api.i.guard[.api.i.qsql; (target;query)]};
.api.i.qsql:{[target;query]
    .api.validateTarget[target];
    // `all accepts one string for every tier, or a tier!string dictionary
    if[99h=type query;
        if[not target=`all; '"A tier!query dictionary is only valid with target `all"];
        if[count bad:((),key query) except .kxgw.tiers[]; '"Unknown tier(s): "," " sv string bad];
        pts:.api.i.qsqlValidate each value query;
        .api.i.qsqlAllowed'[(),key query; .api.i.qsqlTables each pts];
        :.kxgw.query[`all;query]];
    tabs:.api.i.qsqlTables .api.i.qsqlValidate query;
    if[target=`all;
        // One string for every placed tier: the plain string when that is every registered
        // tier (the core's fan-out), else the same string keyed by the placed tiers
        tiers:.api.i.qsqlTiers tabs;
        :.kxgw.query[`all; $[tiers~.kxgw.tiers[]; query; tiers!count[tiers]#enlist query]]];
    .api.i.qsqlAllowed[target;tabs];
    .kxgw.query[target;query]
 };

.api.qsqlCheck:{[pt]
    t:type pt;
    // Inline lambdas are opaque to any structural walk — their body is
    // compiled, so `{system"id"}` shows no forbidden node. Permitted only when
    // identical to an allowlisted value (q's own keywords expand to internal
    // k-lambdas, e.g. `each` is k){x'y}).
    if[100h=t;
        if[not any .api.qsqlAllowedFns ~\: pt;
           '"Forbidden inline function in query: ",.Q.s1 pt];
        :pt];
    // Primitives: allowlisted by identity, never by name.
    if[t in 101 102 103h;
        if[not any .api.qsqlAllowedFns ~\: pt;
           '"Forbidden function in query: ",.Q.s1 pt];
        :pt];
    // Projections / compositions / derived functions: validate the components
    // they were built from (e.g. a projection of `set` still carries `set`).
    // A symbol curried into one of these is in applied position by construction
    // (`each[`.q.value]`), so reject it here rather than letting the -11h branch
    // below treat it as data.
    if[t in 104 105 106 107h;
        if[any (type each v:value pt) in -11 11h;
           '"Forbidden dynamic dispatch in query: ",.Q.s1 first v where (type each v) in -11 11h];
        .api.qsqlCheck each v;
        :pt];
    // File / process handle symbols (`:/etc/passwd, `::5000) have no place in a
    // read-only query, and this is load-bearing rather than belt-and-braces:
    // several primitives overload on a handle argument, and kdb's `hdel` is the
    // SAME VALUE as `not` (both render `~:`), so `not` cannot be allowlisted
    // without also permitting file deletion. Blocking the handle blocks the
    // dangerous overload while leaving `not b` on a boolean intact. Also stops
    // read0/read1/0:/1:/2:/save/load/hopen reaching a path or endpoint.
    if[t in -11 11h;
        bad:where ":" = first each string (),pt;
        if[count bad; '"Forbidden file/handle symbol in query: ",.Q.s1 pt[first bad]];
        :pt];
    // General list. A symbol in applied (head) position is dispatch by name:
    // `.q.value["…"]` parses to (`.q.value;"…") and would hand back exactly the
    // eval primitive the allowlist exists to deny. The one legitimate case is
    // the `by`-after-`from` form, which encodes the table and a `by` marker as
    // list heads — `select count i from trade by sym` parses to
    // (?;(`energy;(`by;`sym));…) — so permit a head symbol only when it names a
    // known table or is that marker.
    if[0h=t;
        // A one-element list whose only item is a schema column (`exec col from t` parses the
        // column list to (,`col)) is data, not a call — the bare-column exception below.
        isCol:$[(1=count pt) and -11h=type first pt; (first pt) in .api.allCols; 0b];
        if[(0<count pt) and -11h=type first pt;
           if[not isCol or (first pt) in .api.tables,.api.qsqlHeadSyms,.api.qsqlAllowedFnSyms;
              '"Forbidden dynamic dispatch in query: ",.Q.s1 first pt]];
        // A symbol ARGUMENT to a function that applies it is dispatch by name
        // too — the head-only check above missed `select `.q.value each c from t`.
        // Only the FUNCTION slot is checked. `count each c` is
        // (each;count;`c) — arg 1 is the function, arg 2 is the COLUMN `c, which
        // is data. Rejecting every symbol argument would reject that query.
        // NB the ifs are NESTED, not joined with `and`: `and` is min, so both
        // sides always evaluate, and the membership test signals 'type when the
        // function slot holds a function value rather than a symbol (`count each c`).
        if[(1<count pt) and .api.i.isHigherOrder first pt;
           if[(type a:pt 1) in -11 11h;
              if[not all (),a in .api.qsqlAllowedFnSyms;
                 '"Forbidden dynamic dispatch in query: ",.Q.s1 a]]];
        .api.qsqlCheck each pt;
        :pt];
    // Dictionaries carry the select's column and by clauses — the old walk
    // never descended these at all.
    // Each value is an INDEPENDENT expression root, so walk them one at a time.
    // Passing `value pt` as a single object made it a 0h list whose head is the
    // first column expression — so `select s, string p from t` (value list
    // (`s;($:;`p))) had the bare column symbol `s in apparent head position and
    // was rejected as dynamic dispatch. Any ordinary query mixing a bare column
    // with a computed one hit this.
    if[99h=t; .api.qsqlCheck key pt; .api.qsqlCheck each value pt; :pt];
    pt
 };

// ── Meta entry point ─────────────────────────────────────────────────────
// .api.meta gives MCP / q clients a structured way to introspect the tables.
// Two modes:
//   no `table key       — list the hdb tier's tables (one column `table, a sym list); the
//   ((::) or ()!())       argument may be (::) or an empty dictionary
//   `table=<sym>        — return meta of that table (cols, t, f, a) as a regular
//                         (un-keyed) table so .j.j on the MCP side is straightforward
//
// Placement: the meta of a table comes from the hdb tier when the catalog places it there
// (the on-disk shape is the source of truth), otherwise from the first tier it is placed on
// (an rdb-only table has no partition to describe). An unknown table is rejected like
// everywhere else. Returns the .kxgw.query result, or `error`msg!(text;"") for a validation
// failure (never signals: see .api.i.guard).
//
// Usage:
//   h (`.api.meta; ()!())
//   h (`.api.meta; (enlist `table)!enlist `energy)
.api.meta:{[params] .api.i.guard[.api.i.meta; enlist params]};
.api.i.meta:{[params]
    if[(99h<>type params) and not (::)~params; '"params must be a dict"];
    // nested conditional, not `and`: q's `and` evaluates both sides and `key (::)` signals
    hasT:$[99h=type params; `table in key params; 0b];
    if[hasT;
        if[not -11h=type params`table; '"table must be a symbol"];
        .api.validateTable[params`table]];
    tier:`hdb;
    if[hasT; placed:.api.tiersFor params`table; tier:$[`hdb in placed; `hdb; first placed]];
    // Both branches use the `(fn; arg)` parse-tree form so q-IPC evaluates the
    // call on the tier instead of echoing the lambda back unevaluated. `::` is a
    // no-op arg the niladic branch ignores.
    q:$[hasT;
        ({[t] 0!meta t}; params`table);
        ({[x] ([] table:tables`.)}; ::)];
    .kxgw.query[tier; q]
 };
