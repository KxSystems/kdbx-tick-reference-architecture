// ════════════════════════════════════════════════════════════════════════
// vbench/bench-cagra.q — GPU CAGRA sweep: recall@k, latency, QPS.
// ════════════════════════════════════════════════════════════════════════
// The GPU twin of bench-hnsw.q. Same fixture, same .vb.recall, same
// .vb.latency, same ledger — so a CAGRA row and an HNSW row differ ONLY in
// the index, not in how they were measured. That is the entire point: the
// pre-existing components/gpu/tests/cuvs-cagra-bench.q measured recall against in-corpus
// queries (self-hit => recall@1 ~1.0) while components/gpu/tests/recall-eval.q measured
// HNSW against held-out truth, so the two were never comparable.
//
// Exact-duplicate base rows are collapsed BEFORE the GPU sees them (-dedup 0
// disables) and every returned neighbour is mapped back to fixture row-id
// space after search: bit-identical rows are guaranteed PQ-code collisions,
// and enough of them abort IVF_PQ's initial kNN graph ("invalid or duplicated
// neighbor nodes"). Duplicates share one distance, so expanding a unique hit
// over its group in rank order reconstructs the full-base result exactly.
//
// GPU-specific reporting:
//   * batched QPS is the headline GPU throughput number — a single query
//     cannot saturate the device, so serial latency UNDERSELLS CAGRA while
//     batch QPS OVERSELLS it versus a request/response service. Both are
//     recorded; quote the one that matches the deployment.
//   * GPU memory is sampled via nvidia-smi around the build.
//   * the cuVS context is torn down by process exit inside a protected block
//     — a lingering context makes the NEXT run stall on the same device.
//
// RUN (GPU server only; needs kx.cuvs):
//   q components/gpu/tests/vbench/bench-cagra.q -fixture .../s500k -graph 64 -itopk 128
//   q components/gpu/tests/vbench/bench-cagra.q -fixture .../s500k -graph 32,64,96 \
//       -itopk 64,128,256 -buildAlgo IVF_PQ -topk 10 -ks 1,10
//   q components/gpu/tests/vbench/bench-cagra.q -fixture .../s500k -buildAlgo nn_descent
//   / nn_descent_niter sweep — more iterations = better initial kNN graph
//   q components/gpu/tests/vbench/bench-cagra.q -fixture .../s2m -buildAlgo nn_descent \
//       -graph 64 -niter 20,40 -itopk 256,512
//   / SINGLE_CTA vs MULTI_CTA search-algo A/B, same build:
//   q components/gpu/tests/vbench/bench-cagra.q -fixture .../s500k -graph 64 -itopk 128 \
//       -searchAlgo SINGLE_CTA,MULTI_CTA -searchWidth 1,4
//
// NOT TUNABLE: IVF_PQ codebook/search knobs (n_lists, pq_dim, n_probes,
// refinement_rate) travel inside `graph_build_params, which the module documents
// as unavailable — "compression and graph_build_params are not currently
// available; passing either will return a 'nyi error"
// (code.kx.com/kdb-x/modules/cuvs/reference.html#index-parameters), and 'nyi is
// exactly what the shipped build returns. The corresponding -nlists/-pqdim/
// -nprobes/-refine flags were REMOVED rather than left to look effective.
// ════════════════════════════════════════════════════════════════════════

SCRIPTDIR:{d:"/" vs x; $[1=count d; "."; "/" sv -1_d]} string .z.f;
system"l ",SCRIPTDIR,"/lib.q";

FIX    :.vb.getC[`fixture; ""];
GRAPHS :.vb.getIL[`graph;    enlist 64];
IGRAPHS:.vb.getIL[`intgraph; enlist 0];    / 0 = auto: 2x graph_degree per build
ALGOS  :.vb.getSL[`buildAlgo; enlist `IVF_PQ];   / see .vb.i.ALGOS below
NITERS :.vb.getIL[`niter; enlist 0];       / nn_descent_niter; 0 = module default (20)
ITOPKS :.vb.getIL[`itopk; enlist 128];     / search width; clamped to >= topk
SEARCHALGOS:.vb.getSL[`searchAlgo; enlist `SINGLE_CTA]; / search-time algo; see .vb.i.SEARCHALGOS
SEARCHWIDTHS:.vb.getIL[`searchWidth; enlist 1];         / graph nodes explored/iteration; 1 = cuVS default
GPUID  :.vb.getI[`gpuid;  0];
INSB   :.vb.getI[`insBatch; 250000];
DEDUP  :1=.vb.getI[`dedup; 1];             / collapse exact-duplicate rows pre-GPU
TOPK   :.vb.getI[`topk;   10];
KS     :.vb.getIL[`ks;    1 10];
ITERS  :.vb.getI[`iters;  1000];
WARM   :.vb.getI[`warmup; 100];
NQ     :.vb.getI[`nq;     0];
QREPS  :.vb.getI[`qpsReps; 3];
BREPS  :.vb.getI[`batchReps; 5];
LEDGER :.vb.getC[`ledger; SCRIPTDIR,"/results.psv"];
LABEL  :.vb.getC[`label;  ""];
PERSIST:.vb.getC[`persist; ""];            / optional stem for an on-disk size probe
METRIC :`IP;                               / fixture is unit-norm: IP == cosine
DESC   :1b;

if[0=count FIX; .vb.die"-fixture <dir> is required"];
if[TOPK < max KS; .vb.die"-topk ",string[TOPK]," < max(-ks) ",string max KS];

// Reject an unknown -buildAlgo instead of letting cuVS fall back to its default
// and labelling the ledger row with an algorithm that never ran. `nn-descent`
// (hyphen) is the easy typo and it is NOT a valid value.
.vb.i.ALGOS:`AUTO_SELECT`IVF_PQ`nn_descent;
if[count bad:ALGOS except .vb.i.ALGOS;
    .vb.die"-buildAlgo ",(", " sv string bad)," invalid — accepted: ",
        " " sv string .vb.i.ALGOS];

// Search-time algo (distinct from -buildAlgo above): SINGLE_CTA/MULTI_CTA/
// MULTI_KERNEL/AUTO, per code.kx.com/kdb-x/modules/cuvs/reference.html#search-parameters
.vb.i.SEARCHALGOS:`SINGLE_CTA`MULTI_CTA`MULTI_KERNEL`AUTO;
if[count bad:SEARCHALGOS except .vb.i.SEARCHALGOS;
    .vb.die"-searchAlgo ",(", " sv string bad)," invalid — accepted: ",
        " " sv string .vb.i.SEARCHALGOS];

// itopk_size maxes out at 512 under `SINGLE_CTA (now an explicit -searchAlgo
// sweep dimension, not just the module default) — flag it only when SINGLE_CTA
// is actually in play.
if[(`SINGLE_CTA in SEARCHALGOS) and count hi:ITOPKS where ITOPKS > 512;
    .vb.out"";
    .vb.out"  *** itopk ",(", " sv string hi)," exceeds the documented SINGLE_CTA";
    .vb.out"  *** maximum of 512. cuVS may reject or silently clamp it; treat any";
    .vb.out"  *** resulting row as unverified. ***"];

.vb.openReport[SCRIPTDIR;"cagra"];

.vb.hdr"config";
.vb.show `fixture`graph`intgraph`buildAlgo`niter`itopk`searchAlgo`searchWidth`topk`ks`gpuid`dedup`ledger!(
    FIX; GRAPHS; IGRAPHS; ALGOS; NITERS; ITOPKS; SEARCHALGOS; SEARCHWIDTHS; TOPK; KS; GPUID; DEDUP; LEDGER);
if[(any NITERS>0) and not `nn_descent in ALGOS;
    .vb.log["note: -niter is nn_descent-only — it will be ignored for ",
        ", " sv string ALGOS]];

// Guarded so cagra-stub.q can pre-load a CPU stand-in and exercise this whole
// driver without a GPU (see components/gpu/tests/vbench/cagra-stub.q).
if[not `cuvs in key `; .cuvs:use`kx.cuvs];

.vb.i.gpuMB:{[what]
    @[{"J"$first system x};
      "nvidia-smi --query-gpu=memory.",what," --format=csv,noheader,nounits --id=",string GPUID;
      0N] };

// ── fixture ─────────────────────────────────────────────────────────────
.vb.hdr"fixture";
F:.vb.loadFixture FIX;
base:F`base; gtI:F`gtIds; gtD:F`gtDists;
queries:F`queries;
if[NQ>0; queries:NQ sublist queries; gtI:NQ sublist gtI; gtD:NQ sublist gtD];
nBase:count base; nQ:count queries;
.vb.log["base ",string[nBase]," rows, ",string[nQ]," queries in play"];

// Exact-duplicate rows are guaranteed PQ-code collisions: enough of them and
// IVF_PQ's initial kNN graph cannot fill intermediate_graph_degree DISTINCT
// slots per node, which is the "invalid or duplicated neighbor nodes" abort.
// Fixtures can carry them even though make-fixture.q dedups — it dedups BEFORE
// normalization, and scale-twins (same direction, different magnitude) only
// become bit-identical after it. Collapse them here, build on the unique
// rows, and map every returned neighbour back to fixture row ids in runSearch
// so recall stays in ground-truth id space.
NU:nBase; UIX:til nBase; DUPGRP:()!(); DEDUPED:0b;
$[not DEDUP;
    .vb.log["dedup DISABLED (-dedup 0): building on the raw base"];
  [st0:.z.p;
   can:base?base;                          / row -> first row holding its vector
   UIX:where can=til nBase;                / unique rows, fixture order
   NU:count UIX;
   DEDUPED:NU<nBase;
   $[DEDUPED;
       [DUPGRP:group can;                  / rep row -> every row with that vector
        .vb.log["dedup: ",string[nBase-NU]," exact-duplicate row(s) collapsed in ",
            .vb.f[1;.vb.ms[st0]%1000],"s -> building on ",string[NU]," unique rows; ",
            "neighbours are mapped back to fixture row ids"]];
       .vb.log["dedup: no exact-duplicate rows (",.vb.f[1;.vb.ms[st0]%1000],"s scan)"]]]];
ubase:$[DEDUPED; base UIX; base];
// intermediate_graph_degree is how many DISTINCT neighbours each node must
// find in the initial kNN graph, so it is the binding constraint on a small or
// heavily-duplicated corpus. `2x graph_degree` is the usual pairing; a fixed 128
// against graph_degree 32 is 4x and needlessly strict.
.vb.i.igraph:{[graph;igraph0] $[igraph0>0; igraph0; 64 | 2*graph]};
maxIG:max .vb.i.igraph ./: GRAPHS cross IGRAPHS;   / pairs are (graph;igraph0)
if[NU < 1 + maxIG;
    .vb.die"base has ",string[NU]," unique rows; CAGRA needs > intermediate_graph_degree (",
        string[maxIG],")"];

results:();
FAILED:();

// The RAFT message blames "overflows during the norm computation". That cannot
// be the cause here — vbench fixtures are unit-normalized and selftest asserts
// it — which leaves the duplicate/unfilled-neighbour branch. Say so, and give
// the remedies in the order they are worth trying.
.vb.i.cagraAdvice:{[e]
    if[not any e like/: ("*invalid or duplicated neighbor*"; "*intermediate CAGRA graph*"); :()];
    .vb.out"";
    .vb.out"  +- CAGRA could not build its intermediate graph ------------------";
    .vb.out"  | The error text blames norm overflow. That is NOT the cause here:";
    .vb.out"  | this fixture is unit-normalized, so every norm is exactly 1.0";
    .vb.out"  | (selftest step 2 asserts it). What remains is the INITIAL kNN";
    .vb.out"  | graph having too many duplicate or unfilled neighbour slots.";
    if[DEDUP;
        .vb.out"  | Exact duplicates were ALREADY collapsed before this build, so";
        .vb.out"  | the collisions are NEAR-twins: distinct vectors whose lossy";
        .vb.out"  | PQ codes still coincide. Remedy 1 is the one that fixes that."];
    .vb.out"  |";
    .vb.out"  | Try, in this order:";
    .vb.out"  |  1. --build-algo nn_descent    <- biggest lever";
    .vb.out"  |     IVF_PQ builds the initial graph from LOSSY PQ codes. With";
    .vb.out"  |     near-duplicate vectors those codes collide and the neighbour";
    .vb.out"  |     lists degenerate. nn_descent uses full-precision vectors;";
    .vb.out"  |     it costs more GPU memory, which a 97GB card has spare.";
    .vb.out"  |  2. --intgraph 64  (or just omit it: auto = 2x graph_degree)";
    .vb.out"  |     A fixed 128 against graph_degree 32 demands 4x distinct";
    .vb.out"  |     neighbours per node. 2x is the normal pairing.";
    .vb.out"  |  3. There is NO IVF_PQ tuning available: n_lists/pq_dim/n_probes/";
    .vb.out"  |     refinement_rate live in `graph_build_params, which the module";
    .vb.out"  |     documents as unavailable ('nyi). If IVF_PQ must be used, the";
    .vb.out"  |     only remaining levers are graph_degree and intgraph.";
    .vb.out"  |  4. Suspect the DATA if 1-3 fail: selftest step 5b reports how";
    .vb.out"  |     many of each query's top-k true neighbours are near-twins.";
    .vb.out"  |     Large counts mean big boilerplate clusters — a property of";
    .vb.out"  |     the corpus, not a parameter to tune.";
    .vb.out"  +----------------------------------------------------------------";
    };

// ── one (algo, graph, intgraph, niter) build, swept over itopk ─────────
runBuild:{[algo;graph;igraph0;niter]
    igraph:.vb.i.igraph[graph;igraph0];
    .vb.hdr["build algo=",string[algo]," graph=",string[graph]," intgraph=",string[igraph],
        $[igraph0>0; ""; " (auto = 2x graph)"],
        $[niter>0; "  niter=",string niter; ""]];
    g0:.vb.i.gpuMB"used";
    .vb.log["GPU ",string[GPUID]," used before: ",string[g0],"MiB   free: ",
        string[.vb.i.gpuMB"free"],"MiB"];

    // This build's .cuvs.cagra.init rejects the documented `dims key (fixed by
    // the first insert instead) — see components/gpu/tests/cuvs-cagra-bench.q:110.
    // These five plus nn_descent_niter are the ONLY build params the module
    // accepts, so graph_degree / intermediate_graph_degree / niter are the whole
    // build-side tuning surface — see the graph_build_params note in the header.
    // niter is documented as nn_descent-ONLY, so it is attached only for that
    // algo; sending it with IVF_PQ risks another 'nyi for no benefit.
    ip:`gpuid`metric`build_algo`graph_degree`intermediate_graph_degree!(
        GPUID; METRIC; algo; graph; igraph);
    if[(niter>0) and algo=`nn_descent;
        ip[`nn_descent_niter]:niter;
        .vb.log["nn_descent_niter: ",string niter]];

    // Guarded init: this build has rejected documented keys before, so on
    // rejection retry with the minimal dict and say so LOUDLY rather than
    // silently reporting a config that was never applied.
    idx::@[.cuvs.cagra.init; ip;
        {[e] .vb.out"  *** init rejected graph/intermediate degree (",e,
            ") — falling back to minimal init; graph degree NOT applied ***";
         .cuvs.cagra.init[`gpuid`metric`build_algo!(GPUID;METRIC;algo)]}];

    st:.z.p;
    {[m;rows] .cuvs.cagra.insert[idx; m rows]}[ubase] each INSB cut til NU;
    buildSec:.vb.ms[st] % 1000;
    inserted:.cuvs.cagra.count idx;
    gpuMB:(.vb.i.gpuMB"used") - g0;
    .vb.log["built in ",.vb.f[2;buildSec],"s   inserted ",string[inserted],
        " rows   GPU +",string[gpuMB],"MiB"];
    if[inserted <> NU;
        .vb.log["  *** WARNING: inserted ",string[inserted]," != unique base ",string[NU],
            " — CAGRA neighbours are ROW INDICES, so recall is INVALID ***"]];

    // On-disk footprint. .cuvs.cagra.write has failed to serialize on this
    // build (mdspan) — non-fatal, we just lose the size.
    diskMB:0n;
    if[0<count PERSIST;
        system"mkdir -p ","/" sv -1_ "/" vs PERSIST;
        if[@[{.cuvs.cagra.write[idx;x];1b}; PERSIST; {[e] .vb.log["persist failed: ",e]; 0b}];
            diskMB:(%[;1048576] sum {@[{hcount hsym`$x};x;0]} each PERSIST,/:(".cagra";".kdb"));
            .vb.log["on-disk: ",.vb.f[1;diskMB],"MiB"]]];

    // (itopk; searchAlgo; searchWidth) triples — SEARCHCOMBOS is the search-time
    // sweep, orthogonal to this build. Folded into ONE arg (`sc`) rather than
    // widening runSearch's signature: 8 params is q's maximum for an explicit
    // signature and it's already at that limit.
    runSearch[algo;graph;igraph;buildSec;gpuMB;diskMB;niter] each SEARCHCOMBOS;
    idx::(::); .Q.gc[];
 };

// NB: 8 params is q's maximum for an explicit signature — the search-time sweep
// axes (itopk/searchAlgo/searchWidth) are folded into ONE `sc` triple, not three
// more params.
runSearch:{[algo;graph;igraph;buildSec;gpuMB;diskMB;niter;sc]
    itopk0:sc 0; searchAlgo:sc 1; searchWidth:sc 2;
    itopk:TOPK | itopk0;                    / cuVS raises 'value when itopk < k
    if[itopk<>itopk0; .vb.log["  itopk ",string[itopk0]," clamped to topk ",string itopk]];
    / niter rides in the ALGO label rather than a new ledger column: results.psv is
    / append-only and .vb.emit only writes a header to a FRESH file, so widening
    / .vb.LEDCOLS would misalign every new row against an existing ledger. The
    / label flows straight into report.q's `config` column, which is where you
    / want to read it anyway. searchAlgo/searchWidth DO get their own ledger
    / columns (cagraSearchAlgo/cagraSearchWidth, appended at the end of
    / .vb.LEDCOLS) since they're a real sweep dimension worth pivoting on.
    algoLbl:$[niter>0; string[algo],"/niter=",string niter; string algo];
    sp:`itopk_size`max_iterations`min_iterations`algo`search_width!(
        itopk; 0; 0; searchAlgo; searchWidth);

    // Single-query path — the request/response shape a service actually serves.
    // A BARE vector, matching the form cuvs-cagra-bench.q:174 exercised on real
    // hardware. Used for TIMING only: nothing unpacks its result, because the
    // shipped module COLLAPSES a single-query return to (distances;neighbours)
    // -- 2 x K -- rather than wrapping it as 1 x 2 x K. The old `first r[;1]`
    // unpack therefore silently produced a long ATOM (index 1 of each of the two
    // vectors), which survives `sublist` and then signals 'type inside `inter` in
    // .vb.recallOne -- a crash 3 frames from its cause. Verified 2026-08-04 on
    // RTX PRO 6000 / cuVS 13.1 at 20k and 2M rows.
    f:{[ix;n;p;qv] .cuvs.cagra.search[ix; qv; n; p]}[idx;TOPK;sp];

    // Candidates come from the BATCH call, whose shape IS verified: NQ x 2 x K,
    // so res[;1] is the NQ x K neighbour block (cuvs-cagra-bench.q:159-164).
    // Recall is a property of the index and itopk, not of batching, so measuring
    // it here and latency via `f` above is equivalent — and it keeps the one
    // unverified return shape out of the correctness path entirely.
    cands:"j"$(.cuvs.cagra.search[idx; queries; TOPK; sp])[;1];
    if[nQ<>count cands;
        '"cagra: search returned ",string[count cands]," row(s) for ",string[nQ],
         " queries — neighbour block is not NQ x K, recall would be invalid"];
    // Neighbours index the DEDUPED insert set. UIX maps each back to its
    // fixture row; DUPGRP expands it over its duplicate group. Group members
    // share one vector, hence one distance, so rank-order expansion
    // reconstructs the full-base top-k exactly and tie-aware recall scores any
    // member as a hit. Without this remap recall is measured in the wrong id
    // space and silently collapses.
    if[DEDUPED; cands:{[k;c] k sublist raze DUPGRP UIX c}[TOPK] each cands];
    rec:.vb.recall[gtI;gtD;cands;;DESC] each KS;

    lat:.vb.latency[f; queries; ITERS; WARM];
    qs :.vb.qps[f; queries; QREPS];

    // Batched: the GPU's real throughput mode. A single 2048-D query cannot
    // saturate the device, so this is 1-2 orders above the serial figure —
    // quote it ONLY for batch workloads.
    st:.z.p; do[BREPS; .cuvs.cagra.search[idx; queries; TOPK; sp]]; bel:.vb.ms st;
    bqps:(BREPS * nQ) % bel % 1000;

    .vb.log[""];
    .vb.log["  ",algoLbl," graph=",string[graph]," itopk=",string[itopk],
        " searchAlgo=",string[searchAlgo]," searchWidth=",string[searchWidth],
        "  ",("  " sv {"recall@",string[x 0],"=",.vb.f[4; x 1]} each KS,'rec)];
    .vb.log["    p50=",.vb.f[3;lat`p50],"ms  p95=",.vb.f[3;lat`p95],
        "ms  p99=",.vb.f[3;lat`p99],"ms   QPS ",.vb.f[0;qs]," serial / ",
        .vb.f[0;bqps]," batched(",string[nQ],"/call)"];

    r:.vb.row[];
    r[`ts`host`git`label`backend`fixture]:(string .z.p; .vb.HOST; .vb.GIT; LABEL;
        "cagra"; F[`meta]`name);
    r[`rows`dims`metric`topk]:(nBase; F[`meta]`dims; string METRIC; TOPK);
    / cagraNlists/Pqdim/Nprobes/Refine are left BLANK — the knobs are unavailable
    / ('nyi), so there is never a value to record. The COLUMNS stay in
    / .vb.LEDCOLS on purpose: results.psv is append-only, and dropping fields
    / would misalign every new row against an existing file's header.
    r[`cagraAlgo`cagraGraph`cagraIntGraph`cagraItopk]:(algoLbl; graph; igraph; itopk);
    r[`cagraSearchAlgo`cagraSearchWidth]:(searchAlgo; searchWidth);
    r[`buildSec`gpuMemMB`idxDiskMB]:(buildSec; gpuMB; diskMB);
    r[`recall1`recall10`recall100]:{[ks;rec;k] $[k in ks; rec ks?k; 0n]}[KS;rec] each 1 10 100;
    r[`latMeanMs`latP50Ms`latP95Ms`latP99Ms]:lat`mean`p50`p95`p99;
    r[`qpsSerial`qpsPeach`threads`nq`iters]:(qs; bqps; .vb.THREADS; nQ; ITERS);
    .vb.emit[LEDGER; r];

    results,:enlist (`algo`graph`itopk`searchAlgo`searchWidth`buildSec`gpuMB!
        (`$algoLbl;graph;itopk;searchAlgo;searchWidth;buildSec;gpuMB)),
        ((`$"recall",/:string KS)!rec),
        (`p50`p95`p99`qps`batchQps!(lat`p50; lat`p95; lat`p99; qs; bqps));
 };

// (itopk; searchAlgo; searchWidth) triples — the search-time sweep, crossed
// independently of the build-time COMBOS below and run once per build.
SEARCHCOMBOS:raze {[i] (i,) each SEARCHALGOS cross SEARCHWIDTHS} each ITOPKS;
.vb.log[string[count SEARCHCOMBOS]," search config(s) per build (itopk x searchAlgo x searchWidth)"];

// Flat (algo; graph; igraph; niter) tuples in runBuild's parameter order.
// `cross` only pairs, so an N-way cross nests — (a;n) pairs are crossed first and
// applied with ./:, while `ps` stays the (ig;g) pair list.
COMBOS:raze {[a;n;ps] {[a;n;p] (a; p 1; p 0; n)}[a;n] each ps}[;;IGRAPHS cross GRAPHS]
    ./: ALGOS cross NITERS;
// niter only affects nn_descent, so zero it elsewhere and dedupe — otherwise
// `-buildAlgo IVF_PQ -niter 20,30` would build the identical index twice.
COMBOS:distinct {$[`nn_descent=x 0; x; @[x; 3; :; 0]]} each COMBOS;
.vb.log[string[count COMBOS]," build(s) x ",string[count ITOPKS]," itopk = ",
    string[(count COMBOS)*count ITOPKS]," config(s)"];

// The GPU work runs under a protected block so the process ALWAYS exits and
// tears the cuVS context down — a q prompt keeps the context (and its device
// allocation) alive, and the next run then stalls initialising a second one.
// -trace 1 bypasses the guard to get a real backtrace while debugging (leaves
// the context resident, so kill the process before the next run).
//
// Each BUILD is trapped individually: a config that cuVS refuses (typically the
// initial-kNN-graph failure) is recorded and the sweep moves on, instead of
// throwing away the other configs' results. Exploring a grid is the whole point.
TRACE:1=.vb.getI[`trace;0];
runOne:{[c]
    $[TRACE;
        runBuild . c;
        @[{[cc] runBuild . cc}; c;
          {[cc;e]
            .vb.out"";
            .vb.out"  *** BUILD FAILED — algo=",string[cc 0]," graph=",string[cc 1],
                " intgraph=",string[.vb.i.igraph[cc 1; cc 2]],
                $[0<cc 3; "  niter=",string cc 3; ""];
            .vb.out"  *** ",e;
            .vb.i.cagraAdvice e;
            FAILED,::enlist cc;
            idx::(::); .Q.gc[]; }[c]]] };

// -trace 1 must bypass BOTH traps, or the per-build handler's rethrow is just
// swallowed here and there is still no backtrace.
$[TRACE;
    runOne each COMBOS;
    @[{[cs] runOne each cs}; COMBOS; {[e] -2 "SWEEP ABORTED: ",e; .vb.closeReport[]; exit 1}]];

if[0<count FAILED;
    .vb.hdr"failed builds";
    .vb.show flip `algo`graph`intgraph`niter!flip
        {(x 0; x 1; .vb.i.igraph[x 1; x 2]; x 3)} each FAILED];
if[0=count results;
    .vb.out"";
    .vb.out"  NO CONFIG SUCCEEDED — nothing was written to the ledger.";
    .vb.closeReport[]; exit 1];

.vb.hdr"all configs";
t:flip (key first results)!flip value each results;
.vb.show `algo`graph`itopk xasc t;
.vb.log[""];
.vb.log["ledger: ",LEDGER];
.vb.closeReport[];
exit 0
