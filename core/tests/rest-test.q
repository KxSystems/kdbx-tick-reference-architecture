// REST API test script
// Exercises the /energy/* and /weather/* endpoints served by the core GW (or a query-scaling
// REST adapter), asserting HTTP status + JSON body shape for success, the 400 paths (missing or
// malformed typed parameters, an unknown target) and 404.
// Usage: q core/tests/rest-test.q -gwPort 5013 -procName rest-test
//   -gwHost  (optional, default: localhost)

args:.Q.opt .z.x;

gwHost:$[`gwHost in key args; first args`gwHost; "localhost"];
gwPort:"J"$first args`gwPort;
// Tiers attached to the GW (comma list), so the /…/idb case knows what to expect
tiers:`$"," vs $[`tiers in key args; first args`tiers; "rdb,hdb"];

curlFlags:"--max-time 10 ";
base:"http://",gwHost,":",string gwPort;

pass:0;
fail:0;
total:0;

// ── HTTP helper ─────────────────────────────────────────────────────────
// Shell out to curl and capture both status code and body. Returns a dict
// `status`body!(httpStatusInt; bodyString). curl -w writes "<status>\n<body>".
.t.httpGet:{[path]
    cmd:"curl ",curlFlags,"-s -o - -w '\\n%{http_code}' '",base,path,"' 2>/dev/null";
    raw:system cmd;
    // Split: last line is status, everything before is body
    if[0=count raw; :`status`body!(0; "")];
    statusLine:last raw;
    body:"\n" sv -1_raw;
    `status`body!("J"$statusLine; body)
 };

// JSON-parse helper (needs kx.rest's output which is valid JSON)
.t.parse:{.j.k x};

// ── Test runner ─────────────────────────────────────────────────────────
// Each check takes (name; predicate; response).
// predicate is applied to the response; true => pass.
run:{[name;pred;resp]
    total+:1;
    ok:@[pred; resp; {0b}];
    $[ok;
        [-1 "  [PASS] ",name; pass+:1];
        [-2 "  [FAIL] ",name," — got: ",(-3!resp); fail+:1]
    ];
 };

// Predicates
is200:{200=x`status};
isJsonArray:{"["=first x`body};

// ── /energy/meta ────────────────────────────────────────────────────────
-1 "\n=== /energy/meta ===\n";
run["energy meta returns 200 JSON array";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/energy/meta"]];
run["energy meta body has consumption column";
    {[r] (is200 r) and any {(x[`c]~"consumption") and (first x[`t])~"f"} each .t.parse r`body};
    .t.httpGet["/energy/meta"]];

// ── /weather/meta ───────────────────────────────────────────────────────
-1 "\n=== /weather/meta ===\n";
run["weather meta returns 200 JSON array";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/weather/meta"]];
run["weather meta body has temp column";
    {[r] any {x[`c]~"temp"} each .t.parse r`body};
    .t.httpGet["/weather/meta"]];

// ── /energy/rdb ─────────────────────────────────────────────────────────
-1 "\n=== /energy/rdb ===\n";
run["energy rdb returns 200 JSON array";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/energy/rdb"]];
run["energy rdb filter by sym narrows results";
    {[r]
        if[not is200 r; :0b];
        rows:.t.parse r`body;
        // 0 rows is acceptable (no matching sym yet) but every returned row
        // must have that exact sym.
        (0=count rows) or all {x[`sym]~"BLOWER78_1"} each rows
    };
    .t.httpGet["/energy/rdb?s=BLOWER78_1"]];

// ── /energy/hdb ─────────────────────────────────────────────────────────
// /energy/hdb requires a date partition that exists in the HDB. If no energy
// data has been batch-loaded yet this will 500 with "no partitions", which
// we still treat as a structural success (endpoint reachable).
-1 "\n=== /energy/hdb ===\n";
run["energy hdb endpoint reachable";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/energy/hdb?d=",string .z.D]];

// ── /weather/rdb ────────────────────────────────────────────────────────
-1 "\n=== /weather/rdb ===\n";
run["weather rdb returns 200 JSON array";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/weather/rdb"]];
run["weather rdb filter by sym narrows results";
    {[r]
        if[not is200 r; :0b];
        rows:.t.parse r`body;
        (0=count rows) or all {x[`sym]~"SanDiego"} each rows
    };
    .t.httpGet["/weather/rdb?s=SanDiego"]];

// ── /weather/hdb ────────────────────────────────────────────────────────
-1 "\n=== /weather/hdb ===\n";
run["weather hdb endpoint reachable";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/weather/hdb?d=",string .z.D]];

// ── Required parameter missing ──────────────────────────────────────────
-1 "\n=== /energy/hdb without d ===\n";
run["missing required date parameter returns 400";
    {[r] 400=r`status};
    .t.httpGet["/energy/hdb"]];

// ── Malformed required date ─────────────────────────────────────────────
// kx.rest casts an unparseable literal to a null date instead of rejecting it; the shared
// guard (.restgw.requireDate, core/utils/rest.q) turns that into a tagged 400, never a 200 [].
-1 "\n=== /energy/hdb with a malformed d ===\n";
run["malformed date parameter returns 400 tagged BAD_REQUEST";
    {[r] (400=r`status) and (r[`body] like "*BAD_REQUEST:*") and ("bad_request"~(.t.parse r`body)`text)};
    .t.httpGet["/energy/hdb?d=notadate"]];
run["malformed date on the weather route returns 400 too";
    {[r] (400=r`status) and r[`body] like "*BAD_REQUEST:*"};
    .t.httpGet["/weather/hdb?d=2025-13-99"]];

// ── Malformed typed parameters (t1/t2) ──────────────────────────────────
// kx.rest casts an unparseable timespan literal to 0Nn as well; .restgw.require (core/utils/rest.q)
// turns that into a 400 on every route instead of a 200 with rows matched against a null bound.
-1 "\n=== malformed t1/t2 ===\n";
isBad:{[r] (400=r`status) and (r[`body] like "*BAD_REQUEST:*") and ("bad_request"~(.t.parse r`body)`text)};
run["energy rdb with t1=garbage returns 400 BAD_REQUEST naming t1";
    {[r] (isBad r) and r[`body] like "*t1 must be a valid timespan*"};
    .t.httpGet["/energy/rdb?t1=garbage"]];
run["energy rdb with t2=garbage returns 400 naming t2";
    {[r] (isBad r) and r[`body] like "*t2 must be*"};
    .t.httpGet["/energy/rdb?t2=notatimespan"]];
run["energy hdb with a good date but t1=garbage returns 400";
    isBad;
    .t.httpGet["/energy/hdb?d=",string[.z.D],"&t1=garbage"]];
run["weather rdb with t1=garbage returns 400";
    isBad;
    .t.httpGet["/weather/rdb?t1=garbage"]];
run["a well-formed t1/t2 window still returns 200";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/energy/rdb?t1=0D00:00:00&t2=0D23:59:59.999999999"]];

// ── /energy/idb ─────────────────────────────────────────────────────────
// The sample analytics register /<table>/idb for the intraday-writedown component. With the
// tier attached it is a normal query; without it the target is unknown, a validation error:
// 400 bad_request with the target named in the details, on the core GW and on a REST adapter
// (query-scaling) alike — never a 200 carrying the error dictionary.
-1 "\n=== /energy/idb ===\n";
$[`idb in tiers;
    run["energy idb returns 200 JSON array (idb tier attached)";
        {[r] (is200 r) and isJsonArray r};
        .t.httpGet["/energy/idb"]];
    run["unattached idb tier is a 400 whose details name the unknown target";
        {[r] (400=r`status) and ("bad_request"~(.t.parse r`body)`text) and (r[`body]) like "*Unknown target: idb*"};
        .t.httpGet["/energy/idb"]]];
if[`idb in tiers;
    run["energy idb with t1=garbage returns 400";
        isBad;
        .t.httpGet["/energy/idb?t1=garbage"]]];

// ── Unknown path ────────────────────────────────────────────────────────
-1 "\n=== 404 path ===\n";
run["unknown endpoint returns 404";
    {[r] 404=r`status};
    .t.httpGet["/nonexistent"]];

// ── Concurrent-call sanity check ────────────────────────────────────────
// Fires N curl clients in parallel, asserts all 200s. Wall-clock is printed for human inspection;
// a strict "elapsed >= N * baseline" assertion is unreliable since curl fork
// + TCP overhead dominates the baseline.
-1 "\n=== Concurrent-call sanity check ===\n";

.t.timeCurl:{[path]
    t0:.z.P;
    .t.httpGet path;
    .z.P - t0
 };

.t.timeMany:{[path;n]
    cmd:"seq ",(string n)," | xargs -P ",(string n)," -I{} ",
        "curl ",curlFlags,"-s -o /dev/null -w '%{http_code}\\n' '",base,path,"'";
    t0:.z.P;
    out:system cmd;
    elapsed:.z.P - t0;
    codes:"J"$out;
    `elapsed`codes!(elapsed; codes)
 };

.t.ms:{[ns] string `long$(`long$ns) div 1000000};

// Warm the pool so the first-post-restart race is gone, then baseline.
.t.httpGet["/energy/rdb"];
baseline:.t.timeCurl["/energy/rdb"];

n:5;
r:.t.timeMany["/energy/rdb"; n];

-1 "  baseline single-call:       ",.t.ms[baseline]," ms";
-1 "  ",(string n)," concurrent total:         ",.t.ms[r`elapsed]," ms";
-1 "  (if strictly serialised: ~",.t.ms[n*`long$baseline]," ms; lower wall-clock is from client-side fan-out, not GW parallelism)";

run[(string n)," concurrent calls all return 200";
    {[n;r] (n=count r`codes) and all 200=r`codes}[n;];
    r];

// ── Results ─────────────────────────────────────────────────────────────
-1 "\n=== Results ===\n";
-1 "  Total: ",string total;
-1 "  Pass:  ",string pass;
-1 "  Fail:  ",string fail;
-1 "";

exit $[fail>0; 1; 0];
