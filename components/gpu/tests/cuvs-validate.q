// ════════════════════════════════════════════════════════════════════════
// cuvs-validate.q — validate a CAGRA index is correct (not just "runs").
// ════════════════════════════════════════════════════════════════════════
// Answers "does the cuVS index work properly?" with three checks, bottom-up:
//   1. SELF-QUERY  — search vectors that ARE in the index; each must return
//      ITSELF as the #1 neighbour. Cheapest "not garbage" signal.
//   2. RECALL@K     — CAGRA top-k vs exact brute-force cosine truth, compared
//      by ROW POSITION (CAGRA neighbours are row indices, no vectorID map
//      needed). Same methodology as cuvs-cagra-bench.q / recall-eval.q.
//   3. HNSW AGREEMENT — CAGRA top-k vs the incumbent HNSW (.aiu / hnsw0) for
//      the SAME queries, compared by vectorID. "Would swapping cagra0 for
//      hnsw0 change what users see?" — the production-relevant test, and the
//      first one that exercises the row-index -> vectorID mapping.
//
// The index dispatch flip (.qp.execSearchVec) is NOT required — this drives
// .cuvs.cagra.search and .aiu.search directly in-process on the HDB.
//
// INDEX SOURCE (two modes):
//   default        — REBUILD in-process from the corpus. Self-consistent
//                    (M and the index share insert order), robust, validates
//                    params + data + recall + HNSW agreement.
//   -persisted STEM — LOAD the on-disk index written by cuvs-cagra-bench.q
//                    (.cagra/.kdb files at STEM). Additionally proves the
//                    serialize/deserialize round-trip. The corpus is read the way
//                    the HDB build reads it (partitions oldest first, degenerate
//                    rows dropped, exact duplicates collapsed to the first
//                    occurrence), so row positions line up with the artifact the
//                    gpu component wrote; a -sample or a -date that differs from
//                    what was built makes recall + self-query meaningless.
//
// RUN (on the GPU server, HDB loaded so `vectors` exists):
//   q cuvs-validate.q -hdb $HDB_DIR -sample 500000 -queries 200 -kval 10
//   q cuvs-validate.q -hdb $HDB_DIR -queries 200 -kval 10                 / full corpus
//   q cuvs-validate.q -hdb $HDB_DIR -persisted /tmp/cagra_bench/index -sample 500000
// ════════════════════════════════════════════════════════════════════════

args:.Q.opt .z.x;
getI:{[k;d] $[k in key args; "J"$first args k; d]};
getS:{[k;d] $[k in key args; `$first args k; d]};
ms:{`long$(.z.p-x)%1000000};

HDB      :getS[`hdb;      `$getenv`HDB_DIR];
SAMPLE   :getI[`sample;    0];                 / 0 = whole corpus
NQ       :getI[`queries;   200];
K        :getI[`kval;      10];
BUILDALGO:getS[`buildAlgo; `nn_descent];       / match the build under test
GPUID    :getI[`gpuid;     0];
BATCH    :getI[`insBatch;  250000];
HNSWIDX  :getS[`hnswIndex; `hnsw0];            / incumbent index name in .aiu.registry
PERSISTED:$[`persisted in key args; `$first args`persisted; `];  / stem to load, else rebuild
// recall/agreement thresholds — informational pass/fail lines, not hard exits
MINSELF  :"f"$getI[`minSelf;   99] % 100;      / self-query top-1 rate  (default 0.99)
MINRECALL:"f"$getI[`minRecall; 90] % 100;      / recall@K vs brute force (default 0.90)

-1"── config ─────────────────────────────────────────────────";
show `hdb`sample`queries`k`hnswIndex`gpuid`mode!(
    HDB;SAMPLE;NQ;K;HNSWIDX;GPUID;$[null PERSISTED;`rebuild;`load]);

.cuvs:use`kx.cuvs;
if[not `vectors in tables`.; -1 "loading HDB ",string HDB; system"l ",string HDB];

// ── load corpus (denseVector + aligned vectorID), newest-partition first ──
// vectors is DATE-PARTITIONED — read partition-by-partition (never a bare
// `select from vectors`). Keep denseVector and vectorID in lockstep so a
// CAGRA row index maps back to a vectorID for the HNSW-agreement check.
// Partition order matters for -persisted: the HDB build (.hdb.cuvs.readCorpus) reads .dm.vectors in
// partition order (oldest first) and this mode compares by ROW POSITION, so read it the same way. A
// -sample'd in-process rebuild takes the newest partitions first instead (the slice operators care about).
parts:$[`date in key args; enlist "D"$first args`date; (null PERSISTED) and SAMPLE>0; reverse .Q.pv; .Q.pv];
if[0=count parts; '"vectors has no partitions (.Q.pv empty) — HDB loaded?"];
M:();
VIDS:();
i:0;
while[(i<count parts) and $[SAMPLE>0; SAMPLE>count M; 1b];
    t:?[`vectors; enlist (=;`date;parts[i]); 0b; `denseVector`vectorID!(`denseVector;`vectorID)];
    if[count t; M,:"e"$t`denseVector; VIDS,:t`vectorID];
    i+:1];
if[SAMPLE>0; M:SAMPLE sublist M; VIDS:SAMPLE sublist VIDS];
-1 "read ",string[i]," of ",string[count parts]," partition(s)   raw rows: ",string count M;

// drop degenerate vectors (zero-norm / non-finite) — same filter the build
// uses, so M/VIDS here match the built index's usable set.
finite:{all (not null x) and (x>-0w) and x<0w};
nrm2:sum each M*M;
good:(nrm2>1e-12) and finite each M;
if[0<nDrop:(count M)-sum good; -1 "dropped ",string[nDrop]," degenerate vectors"];
M:M where good;
VIDS:VIDS where good;
// Collapse exact duplicates to their FIRST occurrence, as the HDB build does (.hdb.cuvs.i.collapse):
// the persisted index holds one row per distinct vector, so positions here must be the collapsed
// ones or every neighbour after the first duplicate is off by one (recall collapses, self-query may not)
fp:{md5 "c"$-8!x} each M;
keep:asc first each value group fp;
if[0<nDup:(count M)-count keep; -1 "collapsed ",string[nDup]," exact-duplicate row(s) to their first occurrence (positions follow the collapsed order, as in the HDB build)"];
M:M keep; VIDS:VIDS keep;
N:count M;
DIMS:count first M;
-1 "usable rows: ",string[N],"   dims: ",string DIMS;
if[N<K+1; '"need >= ",string[K+1]," usable vectors"];

step:1|N div NQ;                               / 1| = max with 1 (1& would be MIN: step 1 = the first NQ rows, not a spread)
qIdx:asc distinct NQ sublist (til N) where 0=(til N) mod step;
qRaw:M qIdx;
-1 "queries: ",string count qIdx;

// unit-normalize the corpus (cosine == IP on unit vectors) — CAGRA build +
// brute-force truth both operate on this. cuVS helper, q fallback if absent.
M:@[{.cuvs.cagra.normalize x};M;{[m] "e"$m%'sqrt sum each m*m}];   / "e"$: the q fallback must stay real (8h) for insert
Q:M qIdx;                                      / normalized queries for CAGRA/truth
symV:`$VIDS;                                    / row -> sym vectorID (for agreement)

// ── obtain the index: LOAD persisted, else REBUILD in-process ─────────────
// Both set the GLOBAL `idx` (not a local): the `each`-insert nested lambda in
// buildIdx resolves free vars against globals, not the function's locals (the
// exact gotcha cuvs-cagra-bench.q documents), so a local index would be
// undefined inside it. runValidate then reads the global `idx` too.
// LOAD via .cuvs.cagra.read[stem; gpuid] — deserializes onto GPUID.
loadIdx:{[stem]
    -1 "loading persisted index via .cuvs.cagra.read <- ",string[stem]," (gpu ",string[GPUID],")";
    idx::.cuvs.cagra.read[stem; GPUID]; };
buildIdx:{[]
    -1 "rebuilding index in-process (build_algo=",string[BUILDALGO],", gpuid=",string[GPUID],")";
    idx::.cuvs.cagra.init[`gpuid`metric`build_algo!(GPUID;`IP;BUILDALGO)];
    st:.z.p;
    {.cuvs.cagra.insert[idx; M x]} each BATCH cut til N;
    -1 "  build: ",string[ms st]," ms   inserted: ",string .cuvs.cagra.count idx; };

runValidate:{[]
    $[null PERSISTED; buildIdx[]; loadIdx PERSISTED];

    // .cuvs.cagra.search wants a params dict 4th arg; itopk_size must be >= K.
    SP:`itopk_size`max_iterations`min_iterations!(128|K;0;0);
    res:.cuvs.cagra.search[idx; Q; K; SP];      / NQ pairs: res[i]0=dists, res[i]1=rows
    cand:"j"$res[;1];                            / NQ×K neighbour ROW indices (0-based)

    // ── 1. self-query ────────────────────────────────────────────────────
    -1"── 1. self-query (top-1 == self) ─────────────────────────";
    selfRate:avg qIdx = cand[;0];
    -1 "  self top-1 rate: ",string[selfRate],"   ",$[selfRate>=MINSELF;"PASS";"FAIL (index likely broken / wrong order)"];

    // ── 2. recall@K vs brute-force cosine truth (by row position) ─────────
    -1"── 2. recall@",string[K]," vs brute force ───────────────────────────";
    truth:{[qv;k] k sublist iasc neg sum each M*\:qv}'[Q; K];
    recall:avg {(count x inter y)%count x}'[truth; cand];
    -1 "  recall@",string[K],": ",string[recall],"   ",$[recall>=MINRECALL;"PASS";"FAIL (tune graph_degree / itopk_size / build_algo)"];

    // ── 3. HNSW agreement by vectorID ─────────────────────────────────────
    -1"── 3. agreement vs HNSW (",string[HNSWIDX],", by vectorID) ─────────";
    // q's `and` is not short-circuiting, so test the chain conditionally — a bare `.aiu.registry`
    // reference in a process without the AIU library is an undefined-variable signal, not 0b
    haveAiu:$[not `aiu in key `.; 0b; not `search in key `.aiu; 0b; not `registry in key `.aiu; 0b;
        not `default in key .aiu.registry; 0b; `vectors in key .aiu.registry`default];
    $[not haveAiu;
        -1 "  SKIP — .aiu / ",string[HNSWIDX]," not loaded in this process (start HDB with -buildIndex 1)";
      [
        // query HNSW per raw query vector; extract its vectorID hit-list
        hnswVids:{[qv]
            ps:`database`table`vectors`n!(`default; `vectors; (enlist HNSWIDX)!enlist enlist qv; K);
            out:.aiu.search ps;
            $[not out`success; `$();
              `vectorID in cols out`result; `$(out`result)`vectorID; `$()] } each qRaw;
        cagraVids:symV cand;                     / NQ×K syms via the row->vectorID map
        agree:avg {(count x inter y)%count x}'[cagraVids; hnswVids];
        emptyH:sum 0=count each hnswVids;
        -1 "  mean top-",string[K]," vectorID overlap: ",string agree;
        if[0<emptyH; -1 "  (",string[emptyH]," queries returned no HNSW rows — filtered from meaning)"];
        -1 "  interpretation: overlap ~1.0 => cagra0 is a safe swap for ",string[HNSWIDX],"; low overlap => investigate row->vectorID mapping BEFORE trusting the API path";
      ]];

    -1"════ SUMMARY ══════════════════════════════════════════════";
    show `mode`rows`queries`k`selfTop1`recallAtK!(
        $[null PERSISTED;`rebuild;`load]; N; count qIdx; K; selfRate; recall);
    };

// .Q.trp so a failure prints the backtrace (which call signalled), not just the error word
.Q.trp[runValidate; ::; {[e;bt] -2 "VALIDATE FAILED: ",e; -2 .Q.sbt bt; exit 1}];
exit 0;
