// GW query test script — core tick architecture
// Tests .kxgw.query against single tiers, the `all fan-out (atom and per-tier dictionary
// forms), tier discovery and error handling. Tier-count independent: the `all assertions
// compare against .kxgw.tiers[] so the same suite passes with components attached.
// Usage: q core/tests/api-test.q -gwPort 5013 -procName api-test

args:.Q.opt .z.x;
h:@[hopen; `$"::",first args`gwPort; {-2 "Failed to connect to GW: ",x; exit 1}];

pass:0;
fail:0;
total:0;

tiers:h ".kxgw.tiers[]";
isErr:{$[99h=type x; `error in key x; 0b]};

run:{[name;expr;expected]
    total+:1;
    res:@[expr; ::; {`error`msg!("test error";x)}];
    ok:$[
        expected~`any;   1b;
        expected~`error; isErr res;
        expected~`table; 98h=type res;
        expected~`dict;  99h=type res;
        expected~`all;   (99h=type res) and (key res)~tiers;
        res~expected
    ];
    $[ok;
        [-1 "  [PASS] ",name; pass+:1];
        [-2 "  [FAIL] ",name," — got: ",(-3!res); fail+:1]
    ];
 };

-1 "\n=== Tier discovery ===\n";
run["tiers include rdb and hdb"; {all `rdb`hdb in tiers}; 1b];

// ── RDB queries ──────────────────────────────────────────────────────────
-1 "\n=== .kxgw.query RDB Tests ===\n";

run["RDB string query returns table";
    {h (`.kxgw.query; `rdb; "select from energy")};
    `table];

run["RDB parse-tree query returns table";
    {h (`.kxgw.query; `rdb; (?;`energy;enlist (within;`time;(0D00:00:00.000000000;0D23:59:59.999999999));0b;()))};
    `table];

run["RDB sym filter returns table";
    {h (`.kxgw.query; `rdb; ({[t;s] select from t where sym=s}; `energy; `BLOWER78_1))};
    `table];

run["RDB weather query returns table";
    {h (`.kxgw.query; `rdb; "select from weather")};
    `table];

run["RDB query error is returned as an error dict, not thrown";
    {h (`.kxgw.query; `rdb; "select from nosuchtable")};
    `error];

// ── HDB queries ──────────────────────────────────────────────────────────
-1 "\n=== .kxgw.query HDB Tests ===\n";

run["HDB string query returns";
    {h (`.kxgw.query; `hdb; "select from energy where date=first date")};
    `any];

run["HDB weather query returns";
    {h (`.kxgw.query; `hdb; "select from weather where date=first date")};
    `any];

run["HDB presents the date column on a partitioned table";
    {`date in h (`.kxgw.query; `hdb; "cols energy")};
    1b];

// ── all (fan-out over every registered tier) ─────────────────────────────
-1 "\n=== .kxgw.query all (fan-out) Tests ===\n";

run["all with one string query returns tier!result over every tier";
    {h (`.kxgw.query; `all; "select from energy")};
    `all];

run["all with a parse tree applies it to every tier (not split)";
    {r:h (`.kxgw.query; `all; (?;`energy;();0b;())); ((key r)~tiers) and all 98h=type each value r};
    1b];

run["all with a tier!query dictionary runs each tier's own query";
    {r:h (`.kxgw.query; `all; tiers!count[tiers]#enlist "count energy"); ((key r)~tiers) and all -7h=type each value r};
    1b];

run["all dictionary with a subset of tiers returns only those tiers";
    {r:h (`.kxgw.query; `all; (enlist `rdb)!enlist "count energy"); (key r)~enlist `rdb};
    1b];

run["all dictionary with an unknown tier is an error";
    {h (`.kxgw.query; `all; `nosuchtier`rdb!("1";"1"))};
    `error];


run["all with a per-tier failure keeps the other tiers' results";
    {r:h (`.kxgw.query; `all; "select from nosuchtable"); ((key r)~tiers) and all isErr each value r};
    1b];

// ── Error handling ────────────────────────────────────────────────────────
-1 "\n=== Error Handling Tests ===\n";

run["Unknown target returns error dict";
    {h (`.kxgw.query; `invalid; "select from energy")};
    `error];

run["Legacy `both target is rejected";
    {h (`.kxgw.query; `both; "select from energy")};
    `error];

// ── Results ──────────────────────────────────────────────────────────────
-1 "\n=== Results ===\n";
-1 "  Total: ",string total;
-1 "  Pass:  ",string pass;
-1 "  Fail:  ",string fail;
-1 "";

hclose h;
exit $[fail>0; 1; 0];
