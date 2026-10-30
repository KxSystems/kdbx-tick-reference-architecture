/ 03_math_heavy.q
/ Deliberately compute-heavy workload to show how arithmetic intensity
/ changes the CPU/GPU crossover point.

\l common.q

REPS:10;
SIZES:100000 500000 1000000 2500000 5000000 10000000 25000000 50000000;

showHeader "Math-heavy aggregate crossover sweep";

benchN:{[n]
  -1 "Benchmarking N=",string n;
  t:mkTrades n;
  T:.gpu.to t;
  .gpu.sync[];

  cpuMs:avgMs[cpuMath;t;REPS];
  residentMs:avgMs[gpuMath;T;REPS];
  e2eMs:avgMs[gpuMathE2E;t;REPS];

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
`:math_results.csv 0: csv 0: results;
-1 "Wrote math_results.csv";
