// cuVS enable-gate regression test — PURE LOGIC, no live cluster needed.
// Run: q components/gpu/tests/cuvs-enable-test.q   (exit code = number of failures)
//
// Guards components/gpu/src/hdb-gpu-ext.q (CUVS_ENABLED) against the atom-vs-vector `~getenv` gotcha
// that silently disabled cuVS in EVERY deployment before the "J"$ fix:
//   "1" is a char ATOM (-10h); getenv returns a char VECTOR (,"1", 10h);
//   `"1"~getenv X` is therefore ALWAYS 0b (the classic `"5"~string 5` trap).
// The correct idiom parses the value to a long: 1=first "J"$getenv X.

// EXACT gate expression from hdb-gpu-ext.q's CUVS_ENABLED (BUILD_INDEX and CUVS_SERVE
// passed in as `bi`/`serve`). KEEP IN SYNC — if hdb.q's gate changes, change it
// here too (tests/e2e-test.q also runs this file). CUVS_SERVE is the -cuvsServe 1 GPU-server designation: only the
// first CUVS_HDB_COUNT vector HDBs get it, so at most that many processes ever
// hold the CAGRA index in VRAM (they all share the env-global CUVS_GPU_ID).
gate:{[bi;serve] bi and serve and $[0<count getenv`CUVS_ENABLE; 1=first "J"$getenv`CUVS_ENABLE; 0b]};

// getenv/setenv deal in char VECTORS; enlist a single-char ATOM so setenv
// doesn't signal 'type (that atom/vector split is the whole point of this test).
setE:{[v] setenv[`CUVS_ENABLE; $[0>type v; enlist v; v]]};

pass:0; fail:0;
run:{[name;bi;serve;v;expected]
    setE v;
    got:@[gate[bi]; serve; {`err}];
    $[got~expected;
        [-1 "  [PASS] ",name; pass+:1];
        [-2 "  [FAIL] ",name," — got ",(-3!got)," expected ",-3!expected; fail+:1]] };

-1 "=== cuVS enable-gate regression ===";
run["env=1 on designated index HDB enables";  1b; 1b; "1";    1b];
run["env=0 disables";                          1b; 1b; "0";    0b];
run["env empty disables (off by default)";     1b; 1b; "";     0b];
run["env=1 but non-index HDB stays off";       0b; 1b; "1";    0b];
run["CRLF value (WSL .env) still enables";     1b; 1b; "1\r";  1b];
run["non-numeric (true) does NOT enable";      1b; 1b; "true"; 0b];

// GPU-server designation: a vector HDB WITHOUT -cuvsServe 1 must never load
// hdb-gpu-ext.q, or every vector HDB ends up with its own copy of the CAGRA graph
// in the VRAM of the one CUVS_GPU_ID device.
run["env=1 but NOT designated stays off";      1b; 0b; "1";    0b];
run["designated + env=0 stays off";            1b; 0b; "0";    0b];
run["designated non-index HDB stays off";      0b; 1b; "1";    0b];

// Pin the ORIGINAL bug in place: the pre-fix idiom must be provably 0b for a
// set value, so nobody "simplifies" the gate back to it.
setE "1";
oldIdiom:"1"~getenv`CUVS_ENABLE;
$[0b~oldIdiom;
    [-1 "  [PASS] old \"1\"~getenv idiom is always 0b (bug documented)"; pass+:1];
    [-2 "  [FAIL] expected old idiom 0b, got ",-3!oldIdiom; fail+:1]];

-1 "";
-1 string[pass]," passed, ",string[fail]," failed";
exit fail;
