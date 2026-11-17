// API layer test script — ORACLE COPY of dual-mode-reference-architecture/dual-mode/tests/api-test.q
// Tests .api.query validation, query building, and end-to-end dispatch
// Usage: q tests/oracle/api-test.q -gwPort $GW_PORT -procName api-test   (see tests/oracle/README.md for every edit)

args:.Q.opt .z.x;

// TLS prefix resolved from env (matches .tls.dial in dual-mode/utils/main.q)
tlsMode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
tlsHost:$[0<count getenv`TLS_HOST; getenv`TLS_HOST; "localhost"];
prefix:$[tlsMode>0; ":tcps://",tlsHost,":"; "::"];

h:@[hopen; `$prefix,first args`gwPort; {-2 "Failed to connect to GW: ",x; exit 1}];

// Pre-flight: the entry points under test must actually EXIST on the GW.
//
// Without this the negative tests pass vacuously. `expected~`error` is satisfied
// by ANY error, and a missing function signals just like a validation rejection —
// so the ~20 searchVec/searchTokens rejection cases below would still go green if
// those functions were deleted outright. (.api.search is deliberately NOT listed:
// it is intentionally absent, with embedding owned by the MCP layer.)
requiredApi:`query`qsql`searchVec`searchTokens`meta`listIndexes;
definedApi:@[h; "key `.api"; {`$()}];
missingApi:requiredApi except definedApi;
if[count missingApi;
    -2 "FATAL: .api entry points missing on GW: ",", " sv string missingApi;
    -2 "       negative tests would pass vacuously — aborting";
    @[hclose; h; ::];
    exit 1];
-1 "Pre-flight: all ",string[count requiredApi]," required .api entry points present";
tiers:h ".kxgw.tiers[]";

pass:0;
fail:0;
total:0;
skipped:0;
// ORACLE: a check that cannot apply to Tick-X by design is reported, not counted
skip:{[name;reason] -1 "  [SKIP] ",name," — ",reason; skipped+:1};

// Test runner. ORACLE: the Tick-X entry points RETURN a validation failure as
// `error`msg!(text;"") and never signal (the reference signalled); a signal is therefore
// recorded under `signalled, which `error does NOT accept, so a rejection must arrive as the
// dictionary to pass.
run:{[name;expr;expected]
    total+:1;
    res:@[expr; ::; {`signalled`msg!(1b;x)}];
    // A keyed table (`select … by …` output) has type 99h with a flipped
    // table as its value — distinguish from a plain dict (and from an error
    // dict, where the value is a 2-element list of strings). Short-circuit
    // with $[…] because q's `and` evaluates both sides, and `value` on a
    // plain 98h table signals 'type — we must skip it unless type is 99h.
    isKeyed:{$[99h=type x; 98h=type value x; 0b]};
    isErr:{$[99h=type x; `error in key x; 0b]};
    // The assertion itself must be trapped. `key` on a plain 98h table signals
    // 'type (as `expected~`both` did whenever the fan-out returned a bare table),
    // and an uncaught error in a q script leaves the exit code at 0 — so the run
    // aborted partway through and the shell saw SUCCESS. Now an assertion that
    // signals is a FAIL, and the exit code still reflects it.
    ok:.[{[expected;res;isKeyed;isErr]
        $[
            type[expected] within 100 112h; 1b~expected res;   // ORACLE: custom predicate (mode-dependent checks)
            expected~`any;      not isErr res;             // any NON-ERROR result
            expected~`error;    isErr res;                 // expect the `error`msg dict (a signal fails)
            expected~`table;    (98h=type res) or isKeyed res;   // table or keyed table
            expected~`dict;     (99h=type res) and not isErr res;
            expected~`all;      (99h=type res) and $[99h=type res; (key res)~tiers; 0b];
            res~expected                                   // exact match
        ]};
        (expected;res;isKeyed;isErr);
        {[e] -2 "         (assertion errored: ",e,")"; 0b}];
    $[ok;
        [-1 "  [PASS] ",name; pass+:1];
        [-2 "  [FAIL] ",name," — got: ",(-3!res); fail+:1]
    ];
 };

// ============================================================
-1 "\n=== .api.query Validation Tests ===\n";

// Missing required params
run["Missing table param";
    {h (`.api.query; enlist[`target]!enlist `rdb)};
    `error];

run["Missing target param";
    {h (`.api.query; enlist[`table]!enlist `energy)};
    `error];

// Invalid table
run["Unknown table";
    {h (`.api.query; `table`target!(`nonexistent;`rdb))};
    `error];

// Invalid target
run["Invalid target";
    {h (`.api.query; `table`target!(`energy;`invalid))};
    `error];

// Invalid filter column
run["Unknown filter column";
    {h (`.api.query; `table`target`where!(`energy;`rdb;(enlist `badcol)!(enlist 42)))};
    `error];

// Invalid select column
run["Unknown select column";
    {h (`.api.query; `table`target`cols!(`energy;`rdb;`badcol))};
    `error];

// ============================================================
-1 "\n=== .api.query RDB Tests ===\n";

// Basic select all
run["RDB select all from trade";
    {h (`.api.query; `table`target!(`energy;`rdb))};
    `table];

// Select with column filter
run["RDB select specific columns";
    {h (`.api.query; `table`target`cols!(`energy;`rdb;`time`consumption))};
    `table];

// Select with sym equality filter
run["RDB filter by sym";
    {h (`.api.query; `table`target`where!(`energy;`rdb;(enlist `sym)!(enlist `BLOWER78_1)))};
    `table];

// Select with time range (within)
run["RDB filter by time range";
    {h (`.api.query; `table`target`where!(`energy;`rdb;(enlist `time)!(enlist (00:00; 23:59))))};
    `table];

// Combined filters + columns
run["RDB combined filters and columns";
    {h (`.api.query; `table`target`where`cols!(`energy;`rdb;(enlist `sym)!(enlist `BLOWER78_1);`time`consumption))};
    `table];

// ============================================================
-1 "\n=== .api.query HDB Tests ===\n";

// HDB targets on a date-partitioned table (trade/content/vectors) require
// a `date` predicate — enforced via .api.validateDateFilter. We pass a wide
// open-ended `gte` so any data on disk lands in the result; the shape is
// what matters for these tests, not row count.
run["HDB select all from trade";
    {h (`.api.query; `table`target`where!(`energy;`hdb;
        (enlist `date)!enlist (enlist `gte)!enlist 2020.01.01))};
    `table];

run["HDB select specific columns";
    {h (`.api.query; `table`target`where`cols!(`energy;`hdb;
        (enlist `date)!enlist (enlist `gte)!enlist 2020.01.01;
        `time`consumption))};
    `table];

run["HDB without date filter is rejected";
    {h (`.api.query; `table`target!(`energy;`hdb))};
    `error];

// ============================================================
-1 "\n=== .api.query All (Fan-out) Tests ===\n";
// `all` hits HDB too, so the date-required rule applies. (ORACLE: `both -> `all)

run["Both select all from energy";
    {h (`.api.query; `table`target`where!(`energy;`all;
        (enlist `date)!enlist (enlist `gte)!enlist 2020.01.01))};
    `all];

run["Both select with columns";
    {h (`.api.query; `table`target`where`cols!(`energy;`all;
        (enlist `date)!enlist (enlist `gte)!enlist 2020.01.01;
        `time`consumption))};
    `all];

run["Both select with filter";
    {h (`.api.query; `table`target`where!(`energy;`all;
        `sym`date!(`BLOWER78_1; (enlist `gte)!enlist 2020.01.01)))};
    `all];

run["Both without date filter is rejected";
    {h (`.api.query; `table`target!(`energy;`all))};
    `error];

// ============================================================
-1 "\n=== .api.query By/Aggs Tests ===\n";

// Group-by + aggregation on RDB
run["RDB by + aggs (avg price by sym)";
    {h (`.api.query; `table`target`by`aggs!(
        `energy;`rdb;`sym;
        `avgPx`tot!((`avg;`consumption);(`sum;`consumption))))};
    `table];

// Multi-col by + count i
run["RDB multi-col by + count i";
    {h (`.api.query; `table`target`by`aggs!(
        `energy;`rdb;`sym`timeWindow;
        (enlist `n)!enlist (`count;`i)))};
    `table];

// by + aggs + where
run["RDB by + aggs + where filter";
    {h (`.api.query; `table`target`where`by`aggs!(
        `energy;`rdb;
        (enlist `sym)!(enlist `BLOWER78_1);
        `sym;
        (enlist `avgPx)!enlist (`avg;`consumption)))};
    `table];

// HDB by + aggs (with required date filter)
run["HDB by + aggs";
    {h (`.api.query; `table`target`where`by`aggs!(
        `energy;`hdb;
        (enlist `date)!enlist (enlist `gte)!enlist 2020.01.01;
        `sym;
        (enlist `avgPx)!enlist (`avg;`consumption)))};
    `table];

// ── Negative validation ─────────────────────────────────
run["Reject forbidden agg function (set)";
    {h (`.api.query; `table`target`by`aggs!(
        `energy;`rdb;`sym;
        (enlist `bad)!enlist (`set;`consumption)))};
    `error];

run["Reject unknown by column";
    {h (`.api.query; `table`target`by!(`energy;`rdb;`bogus))};
    `error];

run["Reject unknown agg source column";
    {h (`.api.query; `table`target`aggs!(
        `energy;`rdb;
        (enlist `x)!enlist (`avg;`bogus)))};
    `error];

// ============================================================
-1 "\n=== .api.query list-typed column tests (content.vectorID) ===\n";
// content.vectorID is a list-of-syms per row (one message can map to multiple
// chunks). The where-builder must use per-cell membership (`any each x in\: y`)
// and coerce string filter values to syms — these tests guard both behaviours
// against regressions.

// First, find a real (date, vectorID) pair we can filter against. `date` is
// the virtual partition column — `.api.init` registers it for tables in
// `.api.partitionedTables` so callers can pass it like any normal schema
// column. vectors is splayed-partitioned; pull one row directly. Sync-IPC
// must use juxtaposition (h LIST) — `.[h;LIST;trap]` is `.` apply, which does
// something different and fails with `'length on a list-of-3.
findVec:{
    pds:@[{h (`.kxgw.query; `hdb; "1#select date, vectorID from vectors")};
          ::;
          {`error`msg!("vid probe failed";x)}];
    // q's `and` is not short-circuit; guard the dict-only branch with $[].
    if[$[99h=type pds; `error in key pds; 0b]; '"vectors probe errored: ",pds`msg];
    if[0=count pds; '"vectors empty"];
    `date`vectorID!(first pds`date; first pds`vectorID)
 };

probe:@[findVec; ::; {`SKIP`}];
$[probe~`SKIP`;
    -1 "  [SKIP] no vectors data populated — skipping list-typed tests";
    [
        run["content.vectorID list-membership (char-vector filter)";
            {h (`.api.query; `table`target`where`cols!(
                `content; `hdb;
                `date`vectorID!(probe`date; probe`vectorID);
                `recordID`content))};
            `table];

        // Same query but pass the vectorID as a SYM — exercises the toMatch
        // sym->string normalisation in api.q (q clients may naturally pass
        // syms; cells are strings).
        run["content.vectorID list-membership (sym filter)";
            {h (`.api.query; `table`target`where`cols!(
                `content; `hdb;
                `date`vectorID!(probe`date; `$probe`vectorID);
                `recordID`content))};
            `table];

        run["content.vectorID list-membership (list of strings)";
            {h (`.api.query; `table`target`where`cols!(
                `content; `hdb;
                `date`vectorID!(probe`date; enlist probe`vectorID);
                `recordID`content))};
            `table];
    ]
 ];

// ============================================================
-1 "\n=== .api.searchVec Validation Tests ===\n";
// .api.search (text-in) is intentionally absent: embedding now happens
// in the MCP server (Python), and the resulting vector is sent via
// .api.searchVec — no model is loaded on QP or RTE.

run["searchVec: missing vector";
    {h (`.api.searchVec; `table`index!(`content;`hnsw0))};
    `error];

run["searchVec: empty vector";
    {h (`.api.searchVec; `vector`table`index!(`float$(); `content; `hnsw0))};
    `error];

// ORACLE: SEARCH_PARAM_MODE (components/dual-mode/component.env, read by gw-ext.q). The
// reference always required `table and `index; Tick-X does so under strict mode (same messages)
// and under permissive mode (the default) resolves them to the vectors role / hnsw0 — asserted
// here as a successful search envelope, which needs a vector of the index's dimension (EMBED_DIMS,
// 384 when unset) and a populated vectors table (the oracle stack loads one before this suite).
searchMode:@[h; ".api.searchParamMode"; {`permissive}];
-1 "  search param mode on the GW: ",string searchMode;
strictMode:`strict=searchMode;
dims:$[0<count getenv`EMBED_DIMS; "J"$getenv`EMBED_DIMS; 384];
isMissing:{[what;res] $[99h=type res; (`error in key res) and res[`error]~"Missing required param: ",what; 0b]};   / ORACLE: the text is in `error, `msg is ""
resolved:{[res] $[99h=type res; (1b~res`success) and 98h=type res`result; 0b]};

run[$[strictMode; "searchVec: missing table (strict: rejected)"; "searchVec: missing table (permissive: resolves to the vectors role)"];
    {h (`.api.searchVec; `vector`index`n!(dims?1f; `hnsw0; 1))};
    $[strictMode; isMissing["table"]; resolved]];

run[$[strictMode; "searchVec: missing index (strict: rejected)"; "searchVec: missing index (permissive: resolves to hnsw0)"];
    {h (`.api.searchVec; `vector`table`n!(dims?1f; `vectors; 1))};
    $[strictMode; isMissing["index"]; resolved]];

run["searchVec: unknown table";
    {h (`.api.searchVec; `vector`table`index!(10?1f; `nonexistent; `hnsw0))};
    `error];

run["searchVec: invalid n (<1)";
    {h (`.api.searchVec; `vector`table`index`n!(10?1f; `content; `hnsw0; 0))};
    `error];

run["searchVec: query must be a string";
    {h (`.api.searchVec; `vector`table`index`query!(10?1f; `content; `hnsw0; `notAString))};
    `error];

run["searchVec: where must be a dict";
    {h (`.api.searchVec; `vector`table`index`where!(10?1f; `content; `hnsw0; `bogus))};
    `error];

run["searchVec: unknown where column";
    {h (`.api.searchVec; `vector`table`index`where!(10?1f; `content; `hnsw0;
        (enlist `sym)!enlist `BLOWER78_1))};
    `error];

run["searchVec: unknown where operator";
    {h (`.api.searchVec; `vector`table`index`where!(10?1f; `content; `hnsw0;
        (enlist `date)!enlist (enlist `like)!enlist 2026.04.17))};
    `error];

run["searchVec: n_overfetch too large";
    {h (`.api.searchVec; `vector`table`index`n_overfetch!(10?1f; `content; `hnsw0; 100))};
    `error];

// ============================================================
-1 "\n=== .api.searchTokens Validation Tests ===\n";

run["searchTokens: missing tokens";
    {h (`.api.searchTokens; (enlist `table)!enlist `vectors)};
    `error];

run["searchTokens: empty tokens";
    {h (`.api.searchTokens; `tokens`table!((`long$())!`long$(); `vectors))};
    `error];

run[$[strictMode; "searchTokens: missing table (strict: rejected)"; "searchTokens: missing table (permissive: resolves to the vectors role)"];
    {h (`.api.searchTokens; `tokens`n!((`long$1 2 3)!`long$4 5 6; 1))};
    $[strictMode; isMissing["table"]; {98h=type x}]];

run["searchTokens: unknown table";
    {h (`.api.searchTokens; `tokens`table!((`long$1 2 3)!`long$4 5 6; `nonexistent))};
    `error];

run["searchTokens: invalid n (<1)";
    {h (`.api.searchTokens; `tokens`table`n!((`long$1 2 3)!`long$4 5 6; `vectors; 0))};
    `error];

run["searchTokens: query must be a string";
    {h (`.api.searchTokens; `tokens`table`query!((`long$1 2 3)!`long$4 5 6; `vectors; `notAString))};
    `error];

run["searchTokens: where must be a dict";
    {h (`.api.searchTokens; `tokens`table`where!((`long$1 2 3)!`long$4 5 6; `vectors; `bogus))};
    `error];

run["searchTokens: unknown where column";
    {h (`.api.searchTokens; `tokens`table`where!((`long$1 2 3)!`long$4 5 6; `vectors;
        (enlist `sym)!enlist `BLOWER78_1))};
    `error];

// ============================================================
-1 "\n=== .api.listIndexes Tests ===\n";

run["listIndexes: empty params";
    {h (`.api.listIndexes; ()!())};
    `table];

run["listIndexes: with `::` params";
    {h (`.api.listIndexes; ::)};
    `table];

// ============================================================
-1 "\n=== .api.query structured WHERE operators ===\n";
// Tag-dict form: {col: {op: arg}} supports `in / within / gte / lte / gt /
// lt / eq. Legacy 2-list = within still works (covered above).

run["where: in (single sym)";
    {h (`.api.query; `table`target`where!(`energy;`rdb;
        (enlist `sym)!enlist (enlist `in)!enlist enlist `BLOWER78_1))};
    `table];

run["where: in (multi sym)";
    {h (`.api.query; `table`target`where!(`energy;`rdb;
        (enlist `sym)!enlist (enlist `in)!enlist `BLOWER78_1`BLOWER78_2`BLOWER78_3))};
    `table];

// HDB targets require a `date` predicate (date-required rule). These exercise
// gte / gte+lte on the virtual partition column.
run["where: gte open-ended date";
    {h (`.api.query; `table`target`where!(`energy;`hdb;
        (enlist `date)!enlist (enlist `gte)!enlist 2020.01.01))};
    `table];

run["where: combined gte + lte";
    {h (`.api.query; `table`target`where!(`energy;`hdb;
        (enlist `date)!enlist `gte`lte!(2020.01.01;2030.12.31)))};
    `table];

run["where: within via tag";
    {h (`.api.query; `table`target`where!(`energy;`rdb;
        (enlist `time)!enlist (enlist `within)!enlist (00:00:00.000000000;23:59:59.999999999)))};
    `table];

run["where: reject unknown operator";
    {h (`.api.query; `table`target`where!(`energy;`rdb;
        (enlist `sym)!enlist (enlist `like)!enlist `BLOWER78_1))};
    `error];

// ============================================================
-1 "\n=== Temporal casts (.api.i.castScalar covers all kdb+ types) ===\n";
// .api.i.castScalar lives on GW only (api.q is loaded by GW). The test
// runner evaluates `expr ::` locally, so we route each cast as a string
// sent to the GW handle — q evaluates the string on GW where the helper
// exists. Strings flow through pykx as CharVector in the real MCP path;
// this exercises the underlying cast directly.

run["cast: timestamp (p)";
    {h ".api.i.castScalar[\"p\";\"2026.04.17D15:30:00.000000000\"]"};
    2026.04.17D15:30:00.000000000];

run["cast: month (m)";
    {h ".api.i.castScalar[\"m\";\"2026.04\"]"};
    2026.04m];

run["cast: date (d)";
    {h ".api.i.castScalar[\"d\";\"2026.04.17\"]"};
    2026.04.17];

run["cast: datetime (z, deprecated)";
    {h ".api.i.castScalar[\"z\";\"2026.04.17T15:30:00.000\"]"};
    `any];

run["cast: timespan (n)";
    {h ".api.i.castScalar[\"n\";\"0D15:30:00.000000000\"]"};
    0D15:30:00.000000000];

run["cast: minute (u)";
    {h ".api.i.castScalar[\"u\";\"15:30\"]"};
    15:30];

run["cast: second (v)";
    {h ".api.i.castScalar[\"v\";\"15:30:00\"]"};
    15:30:00];

run["cast: time (t)";
    {h ".api.i.castScalar[\"t\";\"15:30:00.000\"]"};
    15:30:00.000];

run["cast: guid (g)";
    {h ".api.i.castScalar[\"g\";\"00000000-0000-0000-0000-000000000001\"]"};
    `any];

run["cast: symbol (s)";
    {h ".api.i.castScalar[\"s\";\"AAPL\"]"};
    `AAPL];

// ORACLE: .api.i.castScalar is a helper, not an entry point: it signals (the entry point's
// guard turns that into the client's dictionary — see "bad date literal" in the e2e)
run["cast: invalid literal signals with friendly message";
    {h ".api.i.castScalar[\"d\";\"not-a-date\"]"};
    {[res] $[99h=type res; (`signalled in key res) and res[`msg] like "Invalid kdb+ literal 'not-a-date' for type 'd' - produced null"; 0b]}];

run["cast: scalar non-string passes through";
    {h ".api.i.castScalar[\"d\";2026.04.17]"};
    2026.04.17];

// ============================================================
-1 "\n=== .kxgw.query Raw Tests ===\n";

run["Raw RDB string query";
    {h (`.kxgw.query; `rdb; "select from energy")};
    `table];

run["Raw HDB string query";
    {h (`.kxgw.query; `hdb; "d:first date;10?select from energy where date=d")};
    `table];

run["Raw both fan-out";
    {h (`.kxgw.query; `all; tiers!{$[x=`hdb; "d:first date; 10?select from energy where date=d"; "select from energy"]} each tiers)};
    `all];

// ============================================================
-1 "\n=== Dispatch target allowlist ===\n";

// gw.q's .kxgw.targets must accept every target api.q can EMIT. The two live in
// separate files with no shared constant, so they drift silently — and did:
// `searchVecGpu was dead on main because .api.searchVec retargets to it while the
// allowlist predated it by 41 commits. Nothing failed loudly, because CUVS_ENABLE
// defaults off and no other case in this gate exercises that target.
apiEmits:`rdb`hdb`all`searchVec`searchTokens;   / ORACLE: `both->`all; searchVecGpu is registered by the gpu component only

run["allowlist: covers every target api.q emits";
    {[] apiEmits except @[h; ".kxgw.targets"; {`$()}]};
    `$()];

// The structural check above only compares two lists. Also prove the GW actually
// forwards it: any error must come from QR (capability) or the HDB, never from
// the GW's own target validation. Passes whether or not cuVS is enabled here.
skip["allowlist: searchVecGpu reaches QR, not rejected at the GW"; "gpu component not attached (searchVecGpu is its target)"];

// ============================================================
-1 "\n=== Results ===\n";
-1 "  Total: ",string total;
-1 "  Pass:  ",string pass;
-1 "  Fail:  ",string fail;
-1 "  Skip:  ",string skipped;
-1 "";

hclose h;
exit $[fail>0; 1; 0];
