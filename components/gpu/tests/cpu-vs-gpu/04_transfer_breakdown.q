/ 04_transfer_breakdown.q
/ Measure host-to-device transfer, GPU compute and device-to-host transfer
/ separately so the source of end-to-end latency is obvious.

\l common.q

N:10000000;
REPS:20;

showHeader "GPU latency decomposition";
-1 "Rows: ",string N;

t:mkTrades N;

/ CPU baseline.
cpuMs:avgMs[cpuVWAP;t;REPS];

/ H2D transfer. Synchronization is required because .gpu.to is asynchronous.
h2dSamples:{[t;i]
  d:toGpuMs t;
  d`ms
 }[t] each til REPS;
h2dMs:avg h2dSamples;

/ Keep one GPU copy for compute timing.
T:.gpu.to t;
.gpu.sync[];
gpuComputeMs:avgMs[gpuVWAP;T;REPS];

/ Materialize one representative result, then time D2H repeatedly by
/ creating a fresh GPU result each iteration.
d2hSamples:{[T;i]
  R:.gpu.select[T;();bySym;vwapPhrase];
  d:fromGpuMs R;
  d`ms
 }[T] each til REPS;
d2hMs:avg d2hSamples;

/ True E2E measurement remains the authoritative total.
e2eMs:avgMs[gpuVWAPE2E;t;REPS];

result:([]
  n:enlist N;
  cpu_ms:enlist cpuMs;
  h2d_ms:enlist h2dMs;
  gpu_compute_ms:enlist gpuComputeMs;
  d2h_result_ms:enlist d2hMs;
  gpu_e2e_ms:enlist e2eMs;
  e2e_speedup:enlist cpuMs%e2eMs
 );

show result;
-1 "Note: H2D + compute + D2H may not exactly equal E2E due to allocation, overlap and measurement effects.";
