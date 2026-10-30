/ 01_vwap_single.q
/ Basic CPU vs GPU VWAP demonstration at a single row count.

\l common.q

N:10000000;
REPS:20;

showHeader "VWAP: CPU vs GPU (resident vs end-to-end)";
-1 "Rows: ",string N;
-1 "Repeats: ",string REPS;

t:mkTrades N;

/ Move once and synchronize before measuring GPU compute-only latency.
T:.gpu.to t;
.gpu.sync[];

cpuMs:avgMs[cpuVWAP;t;REPS];
gpuResidentMs:avgMs[gpuVWAP;T;REPS];
gpuE2EMs:avgMs[gpuVWAPE2E;t;REPS];

result:([]
  n:enlist N;
  cpu_ms:enlist cpuMs;
  gpu_resident_ms:enlist gpuResidentMs;
  gpu_e2e_ms:enlist gpuE2EMs;
  resident_speedup:enlist cpuMs%gpuResidentMs;
  e2e_speedup:enlist cpuMs%gpuE2EMs
 );

show result;

/ Correctness check against CPU result.
rCPU:cpuVWAP t;
rGPU:.gpu.from .gpu.select[T;();bySym;vwapPhrase];
-1 "CPU/GPU result match (after key ordering): ",string (1!`sym xasc 0!rCPU)~(1!`sym xasc 0!rGPU);
