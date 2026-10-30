/ 02_crossover_sweep.q
/ Sweep row counts to locate the CPU/GPU tipping point.

\l common.q

REPS:10;
SIZES:10000 50000 100000 250000 500000 1000000 2500000 5000000 10000000 25000000 50000000;

showHeader "VWAP crossover sweep";
-1 "Repeats per size: ",string REPS;

benchN:{[n]
  -1 "Benchmarking N=",string n;
  t:mkTrades n;
  T:.gpu.to t;
  .gpu.sync[];

  cpuMs:avgMs[cpuVWAP;t;REPS];
  residentMs:avgMs[gpuVWAP;T;REPS];
  e2eMs:avgMs[gpuVWAPE2E;t;REPS];

  ([]
    n:enlist n;
    cpu_ms:enlist cpuMs;
    gpu_resident_ms:enlist residentMs;
    gpu_e2e_ms:enlist e2eMs;
    resident_speedup:enlist cpuMs%residentMs;
    e2e_speedup:enlist cpuMs%e2eMs
  )
 };

results:raze benchN each SIZES;
show results;

/ First measured N at which end-to-end GPU beats CPU.
w:where results[`e2e_speedup]>1f;
if[count w;
  -1 "";
  -1 "First measured end-to-end crossover: N=",string first results[`n] w;
  ];
if[not count w;
  -1 "";
  -1 "No end-to-end crossover observed in configured SIZES.";
  ];

/ Save for later plotting/analysis if desired.
`:crossover_results.csv 0: csv 0: results;
-1 "Wrote crossover_results.csv";
