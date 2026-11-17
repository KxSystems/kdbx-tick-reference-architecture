// components/query-api/src/api-cmp.q — .api.compareWindows: aggregate two date windows of a
// table, join them per by-group, compute deltas, optionally filter by direction, sort and limit.
// Runs as one self-contained parse tree on the database (eval on the chosen tier). Loaded into
// the GW by gw-ext.q after api.q.
//
// params: `table`target`dateCol`current`prior`aggs (required; windows are (start;end) pairs of
//         the dateCol's type), `by, `filters, `having (`mode`conds!(`and|`or; agg!`up|`down)),
//         `sort, `sortDir (`asc|`desc), `limit
//   h (`.api.compareWindows; `table`target`dateCol`current`prior`aggs!(`energy;`hdb;`date;
//       (2026.01.01;2026.01.07);(2025.12.25;2025.12.31);(enlist `tot)!enlist (`sum;`consumption)))
// The table must be placed on the target (.catalog.allowed, the same rejection as .api.query);
// `all runs the comparison on every tier the catalog places the table on. Returns the
// .kxgw.query result, or `error`msg!(text;"") for a validation failure (never signals: see
// .api.i.guard in api.q).


.api.cmpDirections:`up`down;
.api.cmpModes:`and`or;
.api.cmpSortDirs:`asc`desc;

// ── Validation ───────────────────────────────────────────────────────────

.api.validateCmpWindow:{[name;w]
    if[not 2=count w; '(string[name]," window must be (start; end)")];
    if[not type[w 0]=type w 1; '(string[name]," window endpoints must be same type")];
 };

.api.validateCmpHaving:{[aggNames;having]
    if[0=count having; :()];
    if[not 99h=type having; '"having must be a dict"];
    if[not all `mode`conds in key having; '"having must have keys `mode and `conds"];
    if[not having[`mode] in .api.cmpModes; '"having.mode must be `and or `or"];
    conds:having`conds;
    if[not 99h=type conds; '"having.conds must be a dict"];
    if[not 11h=type key conds; '"having.conds keys must be symbols (agg names)"];
    unknown:(key conds) except aggNames;
    if[count unknown; '"having.conds references unknown aggs: "," " sv string unknown];
    bad:where not (value conds) in .api.cmpDirections;
    if[count bad; '"having.conds direction must be `up or `down for: "," " sv string (key conds) bad];
 };

// ── Entry point ──────────────────────────────────────────────────────────

.api.compareWindows:{[params] .api.i.guard[.api.i.compareWindows; enlist params]};
.api.i.compareWindows:{[params]
    if[not 99h=type params; '"params must be a dict"];
    required:`table`target`dateCol`current`prior`aggs;
    missing:required except key params;
    if[count missing; '"compareWindows missing required params: "," " sv string missing];

    tab:params`table;
    target:params`target;
    dateCol:params`dateCol;
    .api.validateTable[tab];
    .api.validateTarget[target];
    if[not .catalog.allowed[tab;target]; '"Table is not available on requested target: ",string tab];
    if[not -11h=type dateCol; '"dateCol must be a symbol"];
    if[not dateCol in key .api.schema[tab];
        '"Unknown dateCol for ",string[tab],": ",string dateCol];

    .api.validateCmpWindow[`current; params`current];
    .api.validateCmpWindow[`prior;   params`prior];

    byCols :$[`by      in key params; (),params`by;     `$()];
    aggs   :params`aggs;
    filters:$[`filters in key params; params`filters;   ()!()];
    having :$[`having  in key params; params`having;    ()!()];
    sortBy :$[`sort    in key params; params`sort;      `];
    sortDir:$[`sortDir in key params; params`sortDir;   `desc];
    lim    :$[`limit   in key params; params`limit;     0N];

    .api.validateBy[tab;byCols];
    .api.validateAggs[tab;aggs];
    .api.validateFilters[tab;filters];
    .api.validateCmpHaving[key aggs;having];
    if[not sortDir in .api.cmpSortDirs;
        '"sortDir must be `asc or `desc: ",string sortDir];
    if[not 0N~lim;
        if[not -7h=type lim; '"limit must be a long"];
        if[lim<1;            '"limit must be >= 1"]];

    // Layer the date-window predicate onto the user filters per side.
    // .api.buildQuery already treats a 2-elt list as `within`.
    fCur  :filters,(enlist dateCol)!enlist params`current;
    fPrior:filters,(enlist dateCol)!enlist params`prior;

    qCur  :.api.buildQuery[tab;fCur;  `$();byCols;aggs];
    qPrior:.api.buildQuery[tab;fPrior;`$();byCols;aggs];

    // Whole pipeline as a single parse tree to the QP. The runner is
    // self-contained — no helper symbols need to exist on the QP.
    runner:({[qC;qP;byList;aggNames;havingSpec;sortByCol;sortDirSym;limN]
        // `value`, not `eval`: eval recurses into every nested list and would try to evaluate
        // the where-clause triples ((within;`date;...)) as code. value applies the head lambda
        // to the remaining items as data, which is exactly what the parse tree means.
        tC:0!value qC;
        tP:0!value qP;

        // Suffix agg cols per side so the join doesn't collide
        curCols  :`$string[aggNames],\:"_cur";
        priorCols:`$string[aggNames],\:"_prior";
        tCur  :(aggNames!curCols)   xcol tC;
        tPrior:(aggNames!priorCols) xcol tP;

        // Full outer join on by-cols (no by-cols → 1-row each, just bind)
        joined:$[0=count byList;
            tCur,'tPrior;
            [bks:distinct (byList#tCur),byList#tPrior;
             bks lj (byList xkey tCur) lj (byList xkey tPrior)]];

        // Null-fill agg cols → 0 (numeric promotion handles ints/floats)
        aggCols:curCols,priorCols;
        joined:![joined;();0b;aggCols!{(^;0;x)}each aggCols];

        // Deltas: d_<agg> = <agg>_cur - <agg>_prior
        deltaCols:`$"d_",/:string aggNames;
        joined:![joined;();0b;deltaCols!{(-;x;y)}'[curCols;priorCols]];

        // Optional having filter (per-agg direction, AND/OR across)
        if[count havingSpec;
            mode :havingSpec`mode;
            conds:havingSpec`conds;
            checks:{[a;dir;t]
                c:t `$string[a],"_cur";
                p:t `$string[a],"_prior";
                $[dir=`up; c>p; dir=`down; c<p; 0b]
            }[;;joined] ./: flip(key conds; value conds);
            keep:$[mode=`and; &/[checks]; |/[checks]];
            joined:joined where keep];

        // Optional sort + limit
        if[not null sortByCol;
            joined:$[sortDirSym=`desc; sortByCol xdesc joined; sortByCol xasc joined]];
        if[not null limN; joined:limN sublist joined];

        joined
     }; qCur; qPrior; byCols; key aggs; having; sortBy; sortDir; lim);

    // `all: the placed tiers only, as .api.query fans out (the plain runner when that is every
    // registered tier, else the runner keyed by the placed tiers)
    if[target=`all;
        tiers:.api.tiersFor tab;
        :.kxgw.query[`all; $[tiers~.kxgw.tiers[]; runner; tiers!count[tiers]#enlist runner]]];
    .kxgw.query[target;runner]
 };
