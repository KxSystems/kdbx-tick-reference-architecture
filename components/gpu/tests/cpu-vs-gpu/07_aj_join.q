/ 07_aj_join.q
/ As-of join: align every trade with the prevailing quote.
/ CPU `aj` vs `.gpu.aj`, swept over trade counts with QUOTE_RATIO quotes each.
/ On CPU, aj binary-searches per trade inside that trade's symbol group. On GPU
/ those searches run concurrently, so unlike the left join in 06_lj_join.q the
/ work is not purely a memory-bound gather.
/ Only the join keys (time, sym) move to the device. Payload columns stay on
/ the host - the selective-residency pattern KX recommends for wide tick tables.

\l common.q

REPS:5;
QUOTE_RATIO:10;          / quote rows per trade row
SIZES:100000 500000 1000000 2500000 5000000;

showHeader "As-of join (aj) crossover sweep";
-1 "Quotes per trade: ",string QUOTE_RATIO;
-1 "Repeats per size: ",string REPS;

/ Fail fast if this build cannot do a two-column GPU as-of join at all.
err:gpuProbe {[]
  t1:([]time:2#2026.01.01D00:00:01;sym:`a`b;qty:10 20);
  t2:([]time:2#2026.01.01D00:00:00;sym:`g#`a`b;px:100 200);
  .gpu.from .gpu.aj[AJ_ON;.gpu.xto[AJ_KEYS;t1];.gpu.xto[AJ_KEYS;t2]]
 };
if[count err;
  -1 "";
  -1 "SKIPPING: .gpu.aj is not usable in this build: ",err;
  -1 "A two-column as-of join needs the `g attribute on the RHS sym column.";
  ];

benchN:{[n]
  m:QUOTE_RATIO*n;
  -1 "Benchmarking trades=",(string n)," quotes=",string m;
  trade:mkTrades n;
  quote:mkQuotes m;

  / Join keys on device. Q alone models the common case where the large,
  / slow-moving quote table is pinned and trades arrive on the host.
  T:.gpu.xto[AJ_KEYS;trade];
  Q:.gpu.xto[AJ_KEYS;quote];
  .gpu.sync[];

  cpuMs:avgMs[cpuAJ[;quote];trade;REPS];
  quoteMs:avgMs[gpuAJ[;Q];trade;REPS];
  residentMs:avgMs[gpuAJ[;Q];T;REPS];
  e2eMs:avgMs[gpuAJE2E[;quote];trade;REPS];

  ([]
    n:enlist n;
    quotes:enlist m;
    cpu_ms:enlist cpuMs;
    gpu_quote_resident_ms:enlist quoteMs;
    gpu_resident_ms:enlist residentMs;
    gpu_e2e_ms:enlist e2eMs;
    quote_resident_speedup:enlist cpuMs%quoteMs;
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

  `:aj_results.csv 0: csv 0: results;
  -1 "Wrote aj_results.csv";

  / Correctness check against CPU aj at a size that is quick to verify. The
  / trades prepended here precede every quote, so the unmatched path returns
  / null bid/ask - null handling is where aj variants differ from each other.
  qc:mkQuotes QUOTE_RATIO*100000;
  tc:(update time:(first qc`time)-1D from mkTrades 3),mkTrades 100000;
  rCPU:cpuAJ[tc;qc];
  rGPU:.gpu.from .gpu.aj[AJ_ON;.gpu.xto[AJ_KEYS;tc];.gpu.xto[AJ_KEYS;qc]];
  -1 "CPU/GPU aj result match: ",string rCPU~rGPU;
  -1 "Unmatched trades covered (null bid/ask): ",string sum null rCPU`bid;
  ];
