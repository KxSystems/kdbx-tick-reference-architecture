// REST API test script — ORACLE COPY of dual-mode-reference-architecture/dual-mode/tests/rest-test.q
// Exercises the /energy/* endpoints (the reference's /trade/*) and the /content/* endpoints
// served by the REST_GW processes (samples/analytics/content-analytics.q, registered when the
// dual-mode component is attached), asserting HTTP status + JSON body shape for success and
// 404 paths. The reference's /content/rdb cases stay SKIP: that route never existed (its D4
// stale-route failures) and content is hdb-only by catalog placement — see tests/oracle/README.md.
// Usage: q tests/oracle/rest-test.q -gwPort $REST_PORT -procName rest-test
//   -gwHost  (optional, default: localhost)

args:.Q.opt .z.x;

gwHost:$[`gwHost in key args; first args`gwHost; "localhost"];
gwPort:"J"$first args`gwPort;

// TLS scheme resolved from env. With TLS_MODE>0 the REST listener flips to
// HTTPS on the same port, so curl needs -k for the self-signed local cert.
tlsMode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
httpScheme:$[tlsMode>0; "https"; "http"];
curlFlags:$[tlsMode>0; "-k "; ""];

base:httpScheme,"://",gwHost,":",string gwPort;

pass:0;
fail:0;
total:0;
skipped:0;
skip:{[name;reason] -1 "  [SKIP] ",name," — ",reason; skipped+:1};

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

// An endpoint is "reachable" on 200, or on a 500 that is specifically the
// no-partition/no-data condition documented below. Plain `status in 200 500`
// accepted ANY server-side error — a bad functional select, an .api rename or a
// dead HDB all passed as success. Verified against a live stack: an HDB with no
// matching partition returns 200 with [], so 500 is the exceptional case and
// must justify itself.
reachableOrNoData:{[r]
    if[200=r`status; :1b];
    if[not 500=r`status; :0b];
    b:lower r`body;
    // `like` for substring matching — `"par" in b` would compare char-by-char
    // and yield a boolean VECTOR, not a match.
    hit:any b like/: ("*par*";"*no data*";"*not found*");
    if[not hit; -2 "         (500 body did not look like a no-data condition: ",(120#r`body),")"];
    hit };

// ── /content/meta ──────────────────────────────────────────────────────────
-1 "\n=== /content/meta ===\n";
run["content meta returns 200 JSON array";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/content/meta"]];
run["content meta body has time column";
    // .j.k parses single-char JSON strings as enlisted chars (count-1 lists),
    // so compare t against `enlist "n"` or take first.
    {[r] (is200 r) and any {(x[`c]~"time") and (first x[`t])~"n"} each .t.parse r`body};
    .t.httpGet["/content/meta"]];

// ── /trade/meta ─────────────────────────────────────────────────────────
-1 "\n=== /energy/meta (reference: /trade/meta) ===\n";
run["trade meta returns 200 JSON array";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/energy/meta"]];
run["trade meta body has source column";
    {[r] any {x[`c]~"consumption"} each .t.parse r`body};
    .t.httpGet["/energy/meta"]];

// ── /content/rdb ───────────────────────────────────────────────────────────
-1 "\n=== /content/rdb ===\n";
skip["content rdb returns 200 JSON array"; "no /content/rdb route in either design (reference D4 stale case; content is hdb-only by catalog placement)"];
skip["content rdb filter by sym returns matching rows"; "no /content/rdb route in either design (reference D4 stale case, noted vacuous there)"];

// ── /content/hdb ───────────────────────────────────────────────────────────
// /content/hdb requires a date partition that exists in the HDB. If no content
// data has been batch-loaded yet this will 500 with "no partitions", which
// we still treat as a structural success (endpoint reachable). ORACLE: a
// malformed d is now a 400 (D7), so the no-data acceptance only covers 200/500.
-1 "\n=== /content/hdb ===\n";
run["content hdb endpoint reachable";
    reachableOrNoData;
    .t.httpGet["/content/hdb?d=",string .z.D]];

// ── /trade/rdb ──────────────────────────────────────────────────────────
-1 "\n=== /energy/rdb (reference: /trade/rdb) ===\n";
run["trade rdb returns 200 JSON array";
    {[r] (is200 r) and isJsonArray r};
    .t.httpGet["/energy/rdb"]];
// ORACLE: energy has no client/source column; the sym filter (?s=) is the equivalent narrowing parameter
run["trade rdb filter by client narrows results";
    {[r]
        if[not is200 r; :0b];
        rows:.t.parse r`body;
        // 0 rows is acceptable (no matching sym) but every returned row
        // must have that exact sym.
        (0=count rows) or all {x[`sym]~"BLOWER78_1"} each rows
    };
    .t.httpGet["/energy/rdb?s=BLOWER78_1"]];

// ── /trade/hdb ──────────────────────────────────────────────────────────
-1 "\n=== /energy/hdb (reference: /trade/hdb) ===\n";
run["trade hdb endpoint reachable";
    reachableOrNoData;
    .t.httpGet["/energy/hdb?d=",string .z.D]];

// ── Unknown path ────────────────────────────────────────────────────────
-1 "\n=== 404 path ===\n";
run["unknown endpoint returns 404";
    {[r] 404=r`status};
    .t.httpGet["/nonexistent"]];

// ── Concurrent-call sanity check ────────────────────────────────────────
// Fires N curl clients in parallel, asserts all 200s. Real HTTP concurrency
// comes from running multiple REST_GWs (SO_REUSEPORT) — scale with
// `./dual-mode/scripts/scale.sh rest-up N`. Wall-clock is printed for human inspection;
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
-1 "  Skip:  ",string skipped;
-1 "";

exit $[fail>0; 1; 0];
