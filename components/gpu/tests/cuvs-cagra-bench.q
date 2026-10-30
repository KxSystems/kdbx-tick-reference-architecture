
args:.Q.opt .z.x;
getI:{[k;d] $[k in key args; "J"$first args k; d]};
getS:{[k;d] $[k in key args; `$first args k; d]};
ms:{`long$(.z.p-x)%1000000};                 / ns-timestamp delta → ms

HDB      :getS[`hdb;    `$getenv`HDB_DIR];
SAMPLE   :getI[`sample;  0];                 / 0 = whole corpus
NQ       :getI[`queries; 100];
K        :getI[`kval;    10];
GRAPH    :getI[`graph;   64];
IGRAPH   :getI[`intgraph;128];
BUILDALGO:getS[`buildAlgo;`IVF_PQ];          / default IVF_PQ (memory-frugal); the degenerate-vector drop below removes the historical "invalid/duplicated neighbor" build trigger. -buildAlgo nn_descent to compare
NLISTS   :getI[`nlists;  0];                 / IVF_PQ #inverted lists (0 = cuVS default ~sqrt N). Only applied when buildAlgo=IVF_PQ
PQDIM    :getI[`pqdim;   0];                 / IVF_PQ PQ subspace count (0 = cuVS default). Only applied when buildAlgo=IVF_PQ
GPUID    :getI[`gpuid;   0];
BATCH    :getI[`insBatch;250000];            / insert chunk size
ITOPK    :getI[`itopk;   0];                 / 0 = auto (128|K); else swept search-width
OUT      :getS[`out;    `$":/tmp/cagra_bench/index"];  / path STEM: writer appends .cagra/.kdb → files land INSIDE cagra_bench/
JSONOUT  :$[`json in key args; first args`json; ""];  / machine-readable summary for the harness ledger
itk      :K | $[ITOPK>0; ITOPK; 128];        / itopk_size, always >= K (cuVS raises 'value otherwise)

-1"── config ─────────────────────────────────────────────────";
show `hdb`sample`queries`k`graph`buildAlgo`nlists`pqdim`gpuid`out!(HDB;SAMPLE;NQ;K;GRAPH;BUILDALGO;NLISTS;PQDIM;GPUID;OUT);

nvsmi:{[tag] r:@[{"J"$first system x};"nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits --id=",string GPUID;0N];
    -1 "  [",tag,"] GPU",string[GPUID]," used=",string[r]," MiB | host used=",string[.Q.w[]`used]," heap=",string[.Q.w[]`heap]," peak=",string[.Q.w[]`peak]; };
statSz:{@[{"J"$first system "stat -c%s ",x};x;0N]};

// ── load corpus ────────────────────────────────────────────────────────
.cuvs:use`kx.cuvs;
if[not `vectors in tables`.; -1 "loading HDB ",string HDB; system"l ",string HDB];

parts:$[`date in key args; enlist "D"$first args`date; reverse .Q.pv];
if[0=count parts; '"vectors has no partitions (.Q.pv empty) — HDB loaded?"];
M:();
i:0;
while[(i<count parts) and $[SAMPLE>0; SAMPLE>count M; 1b];
    v:exec denseVector from select denseVector from vectors where date=parts[i];   / reads ONE partition
    if[count v; M,:"e"$v];                       / skip empty partitions — appending `real$() flattens M's type and breaks later joins
    i+:1];
if[SAMPLE>0; M:SAMPLE sublist M];            / n × 2048, real (8h)
-1 "read ",string[i]," of ",string[count parts]," partition(s)   raw rows: ",string[count M];

// Drop degenerate vectors (zero-norm / non-finite). They NaN under
// normalization and are the classic trigger for the CAGRA build error
// "initial kNN graph contains too many invalid or duplicated neighbor nodes".
finite:{all (not null x) and (x>-0w) and x<0w};
nrm2:sum each M*M;
good:(nrm2>1e-12) and finite each M;
if[0<nDrop:(count M)-sum good; -1 "dropped ",string[nDrop]," degenerate (zero/NaN) vectors"];
M:distinct M where good;
N:count M;
-1 "usable rows: ",string N;
DIMS:count first M;                          / 2048
-1 "dims: ",string DIMS;
if[N<IGRAPH+1; '"need >= ",string[IGRAPH+1]," vectors (intermediate_graph_degree+1)"];

// unit-normalize (all norms now >0 → clean unit vectors, well-conditioned
// on-device norm computation). cuVS helper, q fallback if absent.
M:@[{.cuvs.cagra.normalize x};M;{[m] "e"$m%'sqrt sum each m*m}];   / "e"$: the q fallback must stay real (8h) for insert

// held-out query set (evenly spaced, deterministic)
step:1|N div NQ;                             / 1| = max with 1 (1& would be MIN: step 1 = the first NQ rows, not a spread)
qIdx:asc distinct NQ sublist (til N) where 0=(til N) mod step;
Q:M qIdx;
-1 "queries: ",string count Q;

// The GPU work runs inside a protected block so the process ALWAYS exits —
// on success AND on error. A one-shot that drops to the q) prompt keeps `idx`
// (and its cuVS context + GPU allocation) resident; the next run then inits a
// SECOND context on the same device and the build stalls ("every other run
// freezes"). Exiting frees the context via normal process teardown.
// NOTE: idx is global-assigned (::) because the `each`-insert nested lambda
// resolves free vars against globals, not runBench's locals.
runBench:{[]
  // ══════════════════════════════════════════════════════════════════════
  // 1. BUILD
  // ══════════════════════════════════════════════════════════════════════
  -1"── build ──────────────────────────────────────────────────";
  nvsmi"pre-build";
  gpuFree:@[{"J"$first system x};"nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits --id=",string GPUID;0N];
  -1 "GPU ",string[GPUID]," free: ",string[gpuFree]," MiB";
  if[gpuFree<8000; -1 "*** WARNING: <8GB free on GPU ",string[GPUID],". Something already holds the card (a lingering bench process? pre-build showed ~93GB used) — free it, or pass -gpuid <other device>, else the build will OOM/stall. ***"];
  // NOTE: this build's locked .cuvs.cagra.init signals 'dims if the `dims key
  // is supplied (docs list it, shipped fn rejects it). Omit it — dimensionality
  // is fixed by the first .cuvs.cagra.insert instead. DIMS kept for logging only.
  base:`gpuid`metric`build_algo!(GPUID;`IP;BUILDALGO);
  // IVF_PQ tuning: attach graph_build_params ONLY when a knob (-nlists/-pqdim) is set
  // AND we're on IVF_PQ. Keep only the >0 (user-set) knobs; 0 means "cuVS default".
  knobs:`n_lists`pq_dim!(NLISTS;PQDIM);
  knobs:(key[knobs] where 0<value knobs)#knobs;
  useGBP:(BUILDALGO=`IVF_PQ) and 0<count knobs;
  ip:$[useGBP; base,(enlist `graph_build_params)!enlist knobs; base];
  // NOTE: this build's .cuvs.cagra.init has rejected documented keys before (the `dims
  // key, see below), so nested graph_build_params acceptance is UNVERIFIED on the shipped
  // fn. When we pass it, guard the init: on rejection, retry WITHOUT it and warn loudly
  // (the run continues on cuVS IVF_PQ defaults rather than dying). Plain builds (no knobs)
  // call init directly so a genuine failure still propagates to the outer handler.
  if[useGBP; -1 "IVF_PQ graph_build_params: ",.Q.s1 knobs];
  idx::$[useGBP;
      @[.cuvs.cagra.init; ip;
          {[e] -1 "  *** init rejected graph_build_params (",e,") — retrying with cuVS IVF_PQ defaults ***";
               .cuvs.cagra.init[`gpuid`metric`build_algo!(GPUID;`IP;BUILDALGO)]}];
      .cuvs.cagra.init ip];
  st:.z.p;
  { .cuvs.cagra.insert[idx; M x] } each BATCH cut til N;
  tBuild:ms st;
  -1 "inserted count: ",string .cuvs.cagra.count idx;
  -1 "BUILD: ",string[tBuild]," ms  (",string[tBuild%1000]," s)";
  nvsmi"post-build";

  // on-disk footprint — NON-FATAL: this build's .cuvs.cagra.write can fail to
  // serialize (mdspan serializer); don't lose the recall/QPS numbers over it.
  fC:fK:0N;
  system"mkdir -p ","/" sv -1_ "/" vs 1_string OUT;  / ensure the stem's dir exists (write is silent-fail otherwise)
  if[@[{.cuvs.cagra.write[idx;x];1b};OUT;{[e] -1 "  persist failed (footprint skipped): ",e; 0b}];
      fC:statSz (1_string OUT),".cagra"; fK:statSz (1_string OUT),".kdb";
      -1 "on-disk: ",string[(fC+fK)%1048576]," MiB  (.cagra=",string[fC%1048576]," + .kdb=",string[fK%1048576]," MiB)"];

  // ══════════════════════════════════════════════════════════════════════
  // 2. RECALL@K  vs brute-force cosine (memory-safe: per-query, no giant copy)
  // ══════════════════════════════════════════════════════════════════════
  -1"── recall ─────────────────────────────────────────────────";
  // .cuvs.cagra.search REQUIRES a params dict as the 4th arg — passing `:: signals
  // 'type. itopk_size must be >= k (cuVS raises 'value otherwise); 0 iterations = auto.
  SP:`itopk_size`max_iterations`min_iterations!(itk;0;0);
  // Exact top-K by cosine (M is unit-normalized, so IP == cosine). Queries are
  // themselves rows of M, so self is the #1 hit — KEEP it in truth, because
  // CAGRA's cand also returns self. Excluding it here (but not there) would
  // misalign the two sets by one slot and cap recall at ~(K-1)/K.
  truth:{[qv;k] k sublist iasc neg sum each M*\:qv}'[Q; K];
  res:.cuvs.cagra.search[idx; Q; K; SP];
  // .cuvs.cagra.search returns ONE (distances; neighbours) pair PER query — res
  // is NQ×2×K: res[i]0 = distances, res[i]1 = neighbour row indices (0-based).
  // Grab the neighbour block for EVERY query with res[;1] → NQ×K. (res 1 is just
  // the second query's pair, count 2 — that was the 'length in each-both.)
  cand:"j"$res[;1];                            / NQ×K longs, to inter cleanly with truth
  -1 "neighbours shape: ",("x" sv string (count cand),count first cand)," (NQ×K expected: ",("x" sv string (count Q),K),")";
  r:avg {(count x inter y)%count x}'[truth;cand];
  -1 "recall@",string[K],": ",string r;

  // ══════════════════════════════════════════════════════════════════════
  // 3. SEARCH latency / QPS
  // ══════════════════════════════════════════════════════════════════════
  -1"── search perf ────────────────────────────────────────────";
  st:.z.p; .cuvs.cagra.search[idx; Q; K; SP]; tBatch:ms st;
  -1 "batched ",string[count Q]," queries: ",string[tBatch]," ms  →  ",string[(count Q)%tBatch%1000]," QPS";
  q1:first Q; st:.z.p; do[50; .cuvs.cagra.search[idx; q1; K; SP]]; tSingle:(ms st)%50;
  -1 "single-query mean latency: ",string[tSingle]," ms";

  // ══════════════════════════════════════════════════════════════════════
  -1"════ SUMMARY ══════════════════════════════════════════════";
  show `rows`buildAlgo`nlists`pqdim`graphDegree`itopk`buildSec`onDiskMiB`recallAtK`batchQPS`singleMs!(
      N; BUILDALGO; NLISTS; PQDIM; GRAPH; itk; tBuild%1000; (fC+fK)%1048576; r; (count Q)%tBatch%1000; tSingle);

  // Machine-readable summary for the harness ledger (recall keyed @K to match
  // recall-eval.q's {"@k":.} shape; plus the CAGRA-specific build/search stats).
  if[0<count JSONOUT;
      j:"{",("," sv (
          "\"@",string[K],"\":",string r;
          "\"batch_qps\":",string (count Q)%tBatch%1000;
          "\"single_ms\":",string tSingle;
          "\"build_sec\":",string tBuild%1000;
          "\"rows\":",string N;
          "\"nlists\":",string NLISTS;
          "\"pqdim\":",string PQDIM;
          "\"graph_degree\":",string GRAPH;
          "\"itopk\":",string itk)),"}";
      (hsym `$JSONOUT) 0: enlist j;
      -1 "wrote summary json: ",JSONOUT];
  };

@[runBench; ::; {[e] -2 "BENCH FAILED: ",e; exit 1}];
exit 0;
