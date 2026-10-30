/ 05_resident_reuse.q
/ Demonstrate transfer-cost amortization when the same table remains on GPU.

\l common.q

N:10000000;
QUERY_COUNTS:1 5 10 25 50 100;

showHeader "Repeated queries: transfer every time vs keep data resident";
-1 "Rows: ",string N;

t:mkTrades N;
T:.gpu.to t;
.gpu.sync[];

/ Run q identical VWAPs on CPU.
cpuBatch:{[t;q]
  t0:.z.p;
  do[q;cpuVWAP t];
  1e-6*"j"$.z.p-t0
 };

/ Move the entire table for every query.
gpuTransferEveryTime:{[t;q]
  t0:.z.p;
  do[q;
    gx:.gpu.to t;
    .gpu.sync[];
    r:.gpu.select[gx;();bySym;vwapPhrase];
    r:.gpu.from r;
    ];
  1e-6*"j"$.z.p-t0
 };

/ Reuse a single resident copy for every query.
/ Results remain on GPU until the final iteration is copied back.
gpuResidentBatch:{[T;q]
  t0:.z.p;
  do[q;r:.gpu.select[T;();bySym;vwapPhrase]];
  r:.gpu.from r;
  1e-6*"j"$.z.p-t0
 };

benchQ:{[q]
  -1 "Queries=",string q;
  cpu:cpuBatch[t;q];
  transferEach:gpuTransferEveryTime[t;q];
  resident:gpuResidentBatch[T;q];
  ([]
    queries:enlist q;
    cpu_total_ms:enlist cpu;
    gpu_transfer_each_ms:enlist transferEach;
    gpu_resident_total_ms:enlist resident;
    resident_speedup_vs_cpu:enlist cpu%resident;
    resident_speedup_vs_transfer_each:enlist transferEach%resident
  )
 };

results:raze benchQ each QUERY_COUNTS;
show results;
`:reuse_results.csv 0: csv 0: results;
-1 "Wrote reuse_results.csv";
