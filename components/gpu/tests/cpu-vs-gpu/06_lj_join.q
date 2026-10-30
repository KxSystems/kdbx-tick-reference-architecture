/ 06_lj_join.q
/ Left join: enrich a large trade table from a small keyed reference table.
/ CPU `lj` vs `.gpu.lj`, swept over left-table row counts.
/ The work is a hash probe plus a gather, so it is memory-bound rather than
/ arithmetic-bound - the least favorable arithmetic intensity for a GPU.
/ Requires GPU module 2.5.0 or later for .gpu.lj.

\l common.q

REPS:5;
INSTRUMENTS:100000;      / distinct join keys in the reference table
SIZES:100000 500000 1000000 2500000 5000000 10000000;

showHeader "Left join (lj) crossover sweep";
-1 "Reference rows (distinct keys): ",string INSTRUMENTS;
-1 "Repeats per size: ",string REPS;

/ The reference table is small and static, so it is transferred once and stays
/ resident for every variant except the end-to-end measurement.
ref:mkInstruments INSTRUMENTS;
R:.gpu.to ref;
.gpu.sync[];

/ Fail fast if this build cannot do a GPU left join at all.
err:gpuProbe {[] .gpu.from .gpu.lj[.gpu.to ([]instrumentId:0 1 2j;qty:10 20 30);R]};
if[count err;
  -1 "";
  -1 "SKIPPING: .gpu.lj is not usable in this build: ",err;
  -1 ".gpu.lj requires GPU module 2.5.0 or later. Check .gpu.ver[].";
  ];

benchN:{[n]
  -1 "Benchmarking N=",string n;
  t:mkTradesById[n;INSTRUMENTS];

  / Full residency: every column of the trade table on device.
  T:.gpu.to t;
  / Selective residency: only the join key moves, payload stays on the host.
  TK:.gpu.xto[LJ_KEYS;t];
  .gpu.sync[];

  cpuMs:avgMs[cpuLJ[;ref];t;REPS];
  keysMs:avgMs[gpuLJ[;R];TK;REPS];
  residentMs:avgMs[gpuLJ[;R];T;REPS];
  e2eMs:avgMs[gpuLJE2E[;ref];t;REPS];

  ([]
    n:enlist n;
    cpu_ms:enlist cpuMs;
    gpu_keys_ms:enlist keysMs;
    gpu_resident_ms:enlist residentMs;
    gpu_e2e_ms:enlist e2eMs;
    keys_speedup:enlist cpuMs%keysMs;
    resident_speedup:enlist cpuMs%residentMs;
    e2e_speedup:enlist cpuMs%e2eMs
  )
 };

if[0=count err;
  results:raze benchN each SIZES;
  show results;

  w:where results[`e2e_speedup]>1f;
  -1 "";
  -1 $[count w;
    "First measured end-to-end crossover: N=",string first results[`n] w;
    "No end-to-end crossover observed in configured SIZES."];

  `:lj_results.csv 0: csv 0: results;
  -1 "Wrote lj_results.csv";

  / Correctness check against CPU lj at a size that is quick to verify. Ids are
  / drawn from a wider range than the reference table covers, so the unmatched
  / path - which must null-fill the RHS columns - is exercised too.
  tc:mkTradesById[100000;INSTRUMENTS+1000];
  rCPU:cpuLJ[tc;ref];
  -1 "CPU/GPU lj result match: ",string rCPU~.gpu.from .gpu.lj[.gpu.to tc;R];
  -1 "Unmatched rows covered (null refPrice): ",string sum null rCPU`refPrice;
  ];
