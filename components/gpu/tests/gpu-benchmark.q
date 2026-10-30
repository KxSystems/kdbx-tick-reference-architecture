
// components/gpu/tests/gpu-benchmark.q — CPU vs GPU (kx.gpu) micro-benchmarks on synthetic tick data
// Needs only q and the kx.gpu module (2.x API: .gpu.to/.gpu.xto/.gpu.from, .gpu.select, .gpu.aj,
// .gpu.xasc, .gpu.cov); -nogpu forces the CPU-only path. Without the module (e.g. macOS) it runs
// CPU-only and still prints its summary.
//
// ── args ────────────────────────────────────────────────────────────────
args:.Q.opt .z.x;
getI:{[k;d] $[k in key args; "J"$first args k; d]};
nTrade:getI[`trades;   1000000];   // left  side of the as-of join
nQuote:getI[`quotes;  10000000];   // right side of the as-of join (the big one)
nVwap :getI[`vwapRows; 5000000];   // rows for the VWAP group-by
nSort :getI[`sortRows;10000000];   // rows for the sort
covObs:getI[`covObs;      2000];   // covariance series length = covObs*covK
covK  :getI[`covK;        1000];   //   (kept as two knobs for the e2e harness)
reps  :getI[`reps;           3];   // timed repeats; min is reported
forceNoGpu:`nogpu in key args;

// ── timing helpers ──────────────────────────────────────────────────────
ms:{[t0] (`long$(.z.p - t0)) % 1000000f};                 // elapsed ms
timeBest:{[r;f] res:(); do[r; t0:.z.p; f[]; res,:ms[t0]]; min res};   // best-of-r ms
r3:{`float$(0.01 * floor 0.5 + 100 * x)};                 // round to 2dp
spd:{[c;g] $[(null g)|0=g; 0n; r3 c%g]};                  // speedup ×

results:();    // (name; cpuMs; gpuMs; speedup; note)
// `::` so the append hits the GLOBAL — `results,:` inside a lambda would
// silently mutate a function-local copy and leave the summary empty.
add:{[n;c;g;note] results::results,enlist (n;c;g;spd[c;g];note);};

// ── GPU module load + detection ─────────────────────────────────────────
// kx.gpu 2.x: .gpu.cntDev[] = visible devices (CUDA_VISIBLE_DEVICES applies),
// .gpu.memDev[] = used/heap/peak/mphy/free bytes of the current device.
gpuOK:0b;
if[not forceNoGpu;
  gpuOK:@[{ .gpu:use`kx.gpu;                               // module install (same as cpu-vs-gpu/common.q) — D9
            0 < .gpu.cntDev[] };                            // (`use` binds a dict to .gpu — it is NOT listed by key `.)
          ::;
          {[e] -1"  [gpu] module unavailable: ",e," — running CPU-only"; 0b}]];
$[gpuOK;
  -1"GPU: ",string[.gpu.cntDev[]]," device(s) visible, ",.gpu.ver,", free/total MB = ",
     -3!`long$(.gpu.memDev[]`free`mphy)%1024*1024;
  -1"GPU: disabled (",$[forceNoGpu;"-nogpu";"not available"],") — CPU-only"];
-1"reps=",string[reps],"  (min ms reported)\n";

// ── synthetic data ──────────────────────────────────────────────────────
// Times are timespans: .gpu.aj / .gpu.xasc keys must be long, timestamp or
// timespan (a `time` column is 'nyi on the device), and CPU aj is indifferent.
nSyms:100;
sym:`$"S",/:string til nSyms;
rnd:{[n] `timespan$`time$n?86400000};                      // random intraday times
mkTrade:{[n] ([] time:rnd n; sym:n?sym; price:100f+n?50f; size:1i+n?1000i)};
// quote must be sorted `sym`time (sym grouped, time ascending within) for aj;
// `g#sym serves both sides: the CPU aj uses it to find each sym's group and
// .gpu.aj REQUIRES it on the join column (.gpu.to/.gpu.xto preserve it).
mkQuote:{[n] update `g#sym from `sym`time xasc
              ([] time:rnd n; sym:n?sym; bid:100f+n?50f; ask:100f+n?50f)};

-1"generating data: ",string[nTrade]," trades, ",string[nQuote]," quotes ...";
trade:mkTrade nTrade;
quote:mkQuote nQuote;
tv   :mkTrade nVwap;                                       // VWAP input
tsort:mkTrade nSort;                                       // unsorted-ish sort input
-1"data ready.\n";

// ════════════════════════════════════════════════════════════════════════
// 1. AS-OF JOIN  (trade ⋈ quote)
// ════════════════════════════════════════════════════════════════════════
-1"== 1. as-of join: ",string[nTrade]," trades ⋈ ",string[nQuote]," quotes ==";
ajCPU:{aj[`sym`time;trade;quote]};
cpuR:ajCPU[];                                              // warm + correctness sample
cpuMs:timeBest[reps;ajCPU];
-1"   CPU  aj          : ",string[cpuMs]," ms";

if[gpuOK;
  @[{
    // Selective residency, as the module README prescribes for wide tick tables:
    // only the join keys (time, sym) move to the device; payload stays on the host.
    prep:{ T::.gpu.xto[`time`sym;trade]; Q::.gpu.xto[`time`sym;quote]; .gpu.sync[]; };
    ajGPU:{r:.gpu.aj[`sym`time;T;Q]; .gpu.sync[]; r};     // kernel only (mixed-residency result)
    ajE2E:{.gpu.from .gpu.aj[`sym`time;.gpu.xto[`time`sym;trade];.gpu.xto[`time`sym;quote]]};
    prep[]; gpuR:.gpu.from ajGPU[];                        // warm + correctness sample
    warm:timeBest[reps;ajGPU];                             // kernel only
    full:timeBest[reps;ajE2E];                             // incl host→device keys + device→host result
    -1"   GPU  aj (warm)   : ",string[warm]," ms   (device keys pre-built)";
    -1"   GPU  aj (+prep)  : ",string[full]," ms   (incl host→device transfer)";
    -1"   results match    : ",string cpuR~gpuR;
    add[`aj_warm; cpuMs; warm; "kernel only; device keys resident"];
    add[`aj_prep; cpuMs; full; $[cpuR~gpuR;"";"MISMATCH "],"incl host→device transfer"];
   };::;{[e] -1"   GPU  aj          : FAILED — ",e; add[`aj;cpuMs;0n;"gpu err: ",e];}]];
-1"";

// ════════════════════════════════════════════════════════════════════════
// 2. VWAP  (grouped aggregation via .gpu.select — same phrase as cpu-vs-gpu/common.q)
// ════════════════════════════════════════════════════════════════════════
-1"== 2. VWAP: ",string[nVwap]," rows, by sym ==";
vwapCPU:{0!select vwap:sum[price*size]%sum size by sym from tv};
cpuR:vwapCPU[];
cpuMs:timeBest[reps;vwapCPU];
-1"   CPU  vwap        : ",string[cpuMs]," ms";

// functional phrases at top level: nested lambdas cannot see an enclosing lambda's locals
bySym:enlist[`sym]!enlist`sym;
vwapPhrase:enlist[`vwap]!enlist (%;(sum;(*;`size;`price));(sum;`size));
if[gpuOK;
  @[{
    vwapGPU:{.gpu.from .gpu.select[.gpu.to tv;();bySym;vwapPhrase]};   // incl transfer (realistic)
    gpuR:vwapGPU[];
    g:timeBest[reps;vwapGPU];
    // align by sym, compare within tolerance (float + ordering differ)
    a:`sym xasc cpuR; b:`sym xasc 0!gpuR;
    close:(a`sym)~(b`sym); if[close; close:all 1e-3>abs (a`vwap)-`float$b`vwap];
    -1"   GPU  vwap        : ",string[g]," ms   (incl to/from GPU)";
    -1"   results match    : ",string close;
    add[`vwap; cpuMs; g; $[close;"";"MISMATCH "],"incl to/from GPU transfer"];
   };::;{[e] -1"   GPU  vwap        : FAILED — ",e; add[`vwap;cpuMs;0n;"gpu err: ",e];}]];
-1"";

// ════════════════════════════════════════════════════════════════════════
// 3. SORT  (full-table sort by time)
// ════════════════════════════════════════════════════════════════════════
-1"== 3. sort: ",string[nSort]," rows by time ==";
sortCPU:{`time xasc tsort};
cpuR:sortCPU[];
cpuMs:timeBest[reps;sortCPU];
-1"   CPU  xasc        : ",string[cpuMs]," ms";

if[gpuOK;
  @[{
    sortGPU:{.gpu.from .gpu.xasc[enlist`time;.gpu.to tsort]};
    gpuR:sortGPU[];
    g:timeBest[reps;sortGPU];
    close:(cpuR`time)~gpuR`time;
    -1"   GPU  xasc        : ",string[g]," ms   (incl to/from GPU)";
    -1"   results match    : ",string close;
    add[`sort; cpuMs; g; $[close;"";"order differs "],"incl to/from GPU transfer"];
   };::;{[e] -1"   GPU  xasc        : FAILED — ",e; add[`sort;cpuMs;0n;"gpu err: ",e];}]];
-1"";

// ════════════════════════════════════════════════════════════════════════
// 4. COVARIANCE  (two series of n observations — a device-side reduction)
// ════════════════════════════════════════════════════════════════════════
// kx.gpu 2.x has no matrix primitive (no X'X / xtx): .gpu.cov[x;y] is the
// pairwise scalar, same as q cov (.gpu.from gives it back as a 1-item list).
// So the test is one cov over long series, resident and end to end — the
// transfer-dominated case where the GPU only pays off with a resident input.
nObs:covObs*covK;
-1"== 4. covariance: two series of ",string[nObs]," observations ==";
xs:nObs?1f; ys:xs+nObs?0.5;
covCPU:{cov[xs;ys]};
cpuR:covCPU[];
cpuMs:timeBest[reps;covCPU];
-1"   CPU  cov         : ",string[cpuMs]," ms";

if[gpuOK;
  @[{
    GX::.gpu.to xs; GY::.gpu.to ys; .gpu.sync[];           // resident inputs (globals: see bySym note)
    covGPU:{first .gpu.from .gpu.cov[GX;GY]};              // kernel + scalar fetch
    covE2E:{first .gpu.from .gpu.cov[.gpu.to xs;.gpu.to ys]};   // incl host→device of both series
    gpuR:covGPU[];
    warm:timeBest[reps;covGPU];
    full:timeBest[reps;covE2E];
    md:abs cpuR-gpuR;
    -1"   GPU  cov (warm)  : ",string[warm]," ms   (series resident)";
    -1"   GPU  cov (+xfer) : ",string[full]," ms   (incl host→device transfer)";
    -1"   max abs diff      : ",string md;
    add[`cov_warm; cpuMs; warm; "series resident; |Δ|=",string md];
    add[`cov_xfer; cpuMs; full; "incl host→device transfer"];
   };::;{[e] -1"   GPU  cov         : FAILED — ",e; add[`cov;cpuMs;0n;"gpu err: ",e];}]];
-1"";

// ── summary ──────────────────────────────────────────────────────────────
-1"════════════════════ summary (min ms over ",string[reps]," reps) ════════════════════";
rt:flip `op`cpu_ms`gpu_ms`speedup_x`note!flip results;
show rt;
-1"";
-1"Reading it: speedup_x = cpu_ms % gpu_ms. aj_warm vs aj_prep shows the cost";
-1"of host→device transfer — if (+prep) loses but (warm) wins, the workload";
-1"needs a resident working set (many ops per upload) to pay off.";

exit 0
