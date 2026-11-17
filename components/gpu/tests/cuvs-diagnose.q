// ════════════════════════════════════════════════════════════════════════
// cuvs-diagnose.q — why does the CAGRA build fail on THIS corpus?
// ════════════════════════════════════════════════════════════════════════
// One-shot. Read-only: never writes CAGRA_INDEX_HOME, never touches the AIU
// dir, never calls .hdb.cuvs.build. Safe to run while the cluster is up.
//
// Diagnoses the RAFT build error
//   "Could not generate an intermediate CAGRA graph because the initial kNN
//    graph contains too many invalid or duplicated neighbor nodes. ... if too
//    many overflows occur during the norm computation between the dataset
//    vectors."
// by checking, in order of suspicion:
//   1. NORMALIZATION — .hdb.cuvs.normalize calls .cuvs.cagra.normalize whenever
//      the module is resident (the q fallback is only for a host without it). If
//      that function normalizes the wrong axis or returns the input untouched,
//      no error is raised, the q fallback never fires, and RAFT gets
//      un-normalized data (→ norm overflow).
//   2. DUPLICATES — readCorpus drops zero-norm/non-finite rows but not exact
//      duplicate vectors, which are what "duplicated neighbor nodes" means.
//      A --fake enriched corpus is full of them.
//   3. BUILD ALGO — IVF_PQ is less tolerant of degenerate neighbourhoods than
//      nn_descent. -trybuild proves or disproves this on a small sample.
//
// It loads the REAL components/gpu/src/hdb-gpu-ext.q, so it exercises the same
// normalize/readCorpus code the failing build used — not a copy that can drift.
//
// RUN (needs libcuvs on LD_LIBRARY_PATH for this process only):
//   source .env
//   source components/gpu/scripts/cuvs-env.sh
//   cuvs_run q components/gpu/tests/cuvs-diagnose.q -procName CUVS_DIAG -date 2026.04.17
//
// ARGS
//   -date <date>      partition to sample. Default: the LAST vectors date.
//                     One date on purpose — .hdb.cuvs.readCorpus reads the whole
//                     corpus and that is its own memory problem.
//   -sample <n>       cap rows for the exact-duplicate scan (default 50000;
//                     comparing full 2048-float vectors is O(n) over ~8KB each)
//   -trybuild <n>     ALSO attempt a real CAGRA build on n rows (default off).
//                     Trapped: reports pass/fail per variant instead of dying.
//                     Try 50000 first. Uses GPU VRAM; do not run against a card
//                     that vLLM is saturating.
// ════════════════════════════════════════════════════════════════════════

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

// `\l <hdbdir>` CHANGES the working directory, so capture the repo root before
// it — the hdb-gpu-ext.q load below must be absolute (same reason hdb.q keeps
// HDBQ_HOME).
REPO_HOME:first system"pwd";

hdbDir:$[`hdbDir in key CLI_ARGS; first CLI_ARGS`hdbDir; getenv`HDB_DIR];
if[0=count hdbDir; .log.fatal["no -hdbDir and HDB_DIR unset — source .env first"]; exit 1];
.log.info[("Loading HDB from [%s]";hdbDir)];
system"l ",hdbDir;
if[not `vectors in tables`.; .log.fatal["vectors not in this HDB"]; exit 1];

// The real thing — brings in .cuvs, .hdb.cuvs.dims/metric/buildAlgo/normalize,
// readCorpus. Fatals here (missing CAGRA_INDEX_HOME / no libcuvs) are the same
// ones the HDB would hit, so they are a diagnosis too.
// hdb-gpu-ext.q expects dual-mode's hdb-ext.q state: stand in for it as a designated writer so the
// gates open (CUVS_ENABLE must be 1 in the env) and the build code is armed without a build.
BUILD_INDEX:1b; VECTOR_WRITER:1b; CLI_ARGS[`cuvsServe]:enlist "1";
.dm.vectors:`vectors;
if[not `capabilities in key `.hdb; .hdb.capabilities:()!()];
if[not `hooks in key `.hdb; .hdb.hooks.afterLoad:()!()];
.hdb.capability:{[n] $[n in key .hdb.capabilities; 1b~@[.hdb.capabilities n; ::; 0b]; 0b]};
.hdb.searchBackends:(`symbol$())!(); .hdb.indexSources:(`symbol$())!();
.hdb.cuvs.autoStart:0b;          / read-only: the extension must not build or load at startup
system"l ",REPO_HOME,"/components/gpu/src/hdb-gpu-ext.q";
if[not .hdb.cuvs.available; .log.fatal["kx.cuvs unavailable in this process — run through cuvs_run (components/gpu/scripts/cuvs-env.sh)"]; exit 1];

d:$[`date in key CLI_ARGS;
    "D"$first CLI_ARGS`date;
    last exec distinct date from vectors];
smp:$[`sample in key CLI_ARGS; "J"$first CLI_ARGS`sample; 50000];
tryN:$[`trybuild in key CLI_ARGS; "J"$first CLI_ARGS`trybuild; 0];

// ASCII rule on purpose — "#" over a multi-byte UTF-8 box char repeats BYTES.
hdr:{[s] -1"";-1"-- ",s," ",(60-count s)#"-"};
kv :{[k;v] -1"  ",(-14$k),": ",$[10h=abs type v; v; -3!v]};

hdr"corpus";
kv["date";d];
kv["EMBED_DIMS";.hdb.cuvs.dims];
kv["metric";.hdb.cuvs.metric];
kv["buildAlgo";.hdb.cuvs.buildAlgo];
kv["insBatch";.hdb.cuvs.batch];
kv["gpuid";.hdb.cuvs.gpuid];

// Mirror readCorpus's vector pipeline (materialize the "e"$ projection, THEN
// filter on length — the anymap count-each-in-WHERE nyi guard), scoped to one
// date. vectorID is omitted: nothing here reconstructs the row map, and it is a
// list-of-strings column that would cost memory for no diagnostic value.
p:select vector:"e"$denseVector from vectors where date=d;
nAll:count p;
p:select from p where .hdb.cuvs.dims = count each vector;
nDim:count p;
raw:p`vector;

finite:{all (not null x) and (x>-0w) and x<0w};
norms :sum each raw*raw;
zeroN :where not 1e-12 < norms;
nonFin:where not finite each raw;
good  :(1e-12 < norms) and finite each raw;
raw:raw where good;

kv["rows(date)";nAll];
kv["dim-matched";nDim];
kv["zero-norm";count zeroN];
kv["non-finite";count nonFin];
kv["survivors";count raw];
if[0=count raw; .log.fatal["nothing survives the readCorpus filters on this date"]; exit 1];

// ── 1. normalization ────────────────────────────────────────────────────
hdr"1. NORMALIZATION (prime suspect)";
kv["pre  min|max";(min min each raw; max max each raw)];
ng:norms where good;
kv["pre  norm2";(min ng; max ng)];
kv["pre  overflow";count where not (ng > -0w) and ng < 0w];
usedFallback:0b;
@[{.cuvs.cagra.normalize x}; 1#raw; {[e] usedFallback::1b; e}];
kv[".cuvs.norm";$[usedFallback; "SIGNALS -> the q fallback is what actually runs"; "returns without signalling"]];
M:.hdb.cuvs.normalize raw;
kv["M type";type M];
kv["M count";count M];
n2:sum each M*M;
kv["post norm2";(min n2; max n2)];
kv["post non-fin";count where not finite each M];
kv["post zero-row";count where all each M=0e];
// An overflowing row is the literal case RAFT names. 1e20 is a FINITE real, so
// the zero-norm/finite guards in readCorpus pass it — but 1e20² is +inf in fp32,
// so its norm² overflows, sqrt(inf)=inf, and the q fallback divides to an
// ALL-ZERO row. Degenerate under IP, and indistinguishable to CAGRA from a
// duplicate. Check both the raw norms and the post-normalize rows.
ovf:count where not (ng > -0w) and ng < 0w;   / rows whose norm2 blew past fp32
verdict:$[(count M) <> count raw;
    "*** BROKEN: normalize changed the ROW COUNT (the row->vectorID map would be wrong too)";
  ovf > 0;
    "*** BROKEN: some norm2 OVERFLOWED to inf in fp32 — this is RAFT's 'overflows during the norm computation' verbatim";
  any not finite each M;
    "*** BROKEN: normalize produced NaN/inf rows";
  any all each M=0e;
    "*** BROKEN: normalize produced all-ZERO rows (overflowed norm -> divide by inf)";
  0.01 < max abs 1f - n2;
    "*** BROKEN: rows are NOT unit-norm after normalize (this is your bug)";
    "ok: rows are unit-norm"];
-1"  => ",verdict;

// ── 2. duplicates ───────────────────────────────────────────────────────
hdr"2. DUPLICATE VECTORS";
s:$[smp < count M; smp#M; M];
grp:count each group s;
u:count grp;
kv["scanned";count s];
kv["distinct";u];
kv["dup rows";(count s) - u];
kv["dup %";(100 * ((count s) - u) % count s)];
kv["dup groups";count where 1 < grp];
kv["biggest grp";max grp];
-1"  => ",$[0=(count s)-u; "ok: no exact duplicates in the sample";
    0.01 < ((count s)-u) % count s;
        "*** SUSPECT: material duplication — 'duplicated neighbor nodes' fits. --fake data?";
        "minor duplication; unlikely to be the sole cause"];

// ── 3. real build attempt (opt-in) ──────────────────────────────────────
if[tryN > 0;
    hdr"3. BUILD ATTEMPT (GPU)";
    // Trapped so a RAFT failure REPORTS instead of killing this process — the
    // exact protection hdb.q's ensureBuilt call site is missing today.
    att:{[algo;m]
        idx:@[{.cuvs.cagra.init[`gpuid`metric`build_algo!(.hdb.cuvs.gpuid; .hdb.cuvs.metric; x)]}; algo;
              {[e] `init!e}];
        if[99h=type idx; :"init FAILED: ",idx`init];
        r:@[{[i;mm] .cuvs.cagra.insert[i;mm]; "OK (",string[.cuvs.cagra.count i]," rows on GPU)"}[idx]; m;
            {[e] "insert FAILED: ",e}];
        r };
    m0:$[tryN < count M; tryN#M; M];
    kv["sample rows";count m0];
    -1"  as-is            / ",string[.hdb.cuvs.buildAlgo],": ",att[.hdb.cuvs.buildAlgo; m0];
    -1"  as-is            / nn_descent: ",att[`nn_descent; m0];
    dm:distinct m0;
    kv["deduped rows";count dm];
    -1"  deduped          / ",string[.hdb.cuvs.buildAlgo],": ",att[.hdb.cuvs.buildAlgo; dm];
    // THE CANDIDATE FIX, all three parts together:
    //   drop rows whose norm2 overflows fp32 (they normalize to all-zero rows —
    //   the q fallback does NOT rescue them, it divides by inf),
    //   normalize in pure q (bypassing .cuvs.cagra.normalize entirely),
    //   then dedup. If this passes where "as-is" fails, that IS the fix.
    nr:sum each raw*raw;
    dr:raw where (nr > -0w) and nr < 0w;
    dr:distinct {"e"$x%'sqrt sum each x*x} dr;   / "e"$: sqrt promotes to float; insert needs reals
    kv["fix-candidate";count dr];
    dr:$[tryN < count dr; tryN#dr; dr];
    -1"  drop-ovf+qnorm+dd/ ",string[.hdb.cuvs.buildAlgo],": ",att[.hdb.cuvs.buildAlgo; dr];
 ];

hdr"summary";
-1"  normalization: ",verdict;
-1"  duplication  : ",string[(count s)-u]," of ",string[count s]," sampled rows";
if[0=tryN; -1"  (re-run with -trybuild 50000 to prove which fix clears the RAFT error)"];
-1"";
exit 0
