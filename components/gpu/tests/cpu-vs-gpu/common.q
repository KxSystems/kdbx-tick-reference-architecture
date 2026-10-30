/ common.q
/ Shared helpers for KDB-X GPU CPU-vs-GPU demonstrations.

.gpu:use`kx.gpu

/ Default repeat count for timing loops.
REPS:10;

/ Symbol universe. Cardinality is deliberately modest to make grouped VWAP
/ realistic, and is shared by the trade and quote generators so that the
/ as-of join demo actually finds matches.
SYMS:`AAPL`MSFT`GOOG`AMZN`NVDA`META`IBM`ORCL;

/ One trading day in nanoseconds. Trades and quotes are generated across the
/ same span for the same reason.
SPAN:"j"$1D;

/ Generate a synthetic trade table similar to the KX GPU quickstart.
mkTrades:{[n]
  ([]
    time:.z.d+n?0D;
    sym:n?SYMS;
    price:50f+n?200f;
    size:1+n?1000
  )
 };

/ Functional qSQL phrases used by CPU ?[...] and .gpu.select.
bySym:enlist[`sym]!enlist `sym;
vwapPhrase:enlist[`vwap]!enlist (%;(sum;(*;`size;`price));(sum;`size));

/ A deliberately compute-heavier aggregate.
/ All intermediates stay inside the select expression.
mathPhrase:enlist[`metric]!enlist
  (sum;
    (sqrt;
      (+;
        (*;`price;`price);
        (*;(%;`size;10f);(%;`size;10f)))));

/ CPU query implementations.
cpuVWAP:{?[x;();bySym;vwapPhrase]};
cpuMath:{?[x;();0b;mathPhrase]};

/ GPU query implementations. These functions expect GPU-resident tables.
gpuVWAP:{[x]
  r:.gpu.select[x;();bySym;vwapPhrase];
  .gpu.sync[];
  r
 };

gpuMath:{[x]
  r:.gpu.select[x;();0b;mathPhrase];
  .gpu.sync[];
  r
 };

/ End-to-end GPU implementations. These include CPU->GPU transfer,
/ query execution, synchronization and GPU->CPU transfer.
gpuVWAPE2E:{[x]
  gx:.gpu.to x;
  .gpu.sync[];
  r:.gpu.select[gx;();bySym;vwapPhrase];
  .gpu.from r
 };

gpuMathE2E:{[x]
  gx:.gpu.to x;
  .gpu.sync[];
  r:.gpu.select[gx;();0b;mathPhrase];
  .gpu.from r
 };

/ ---------------------------------------------------------------------------
/ Joins: left join (06_lj_join.q) and as-of join (07_aj_join.q).
/ ---------------------------------------------------------------------------

/ Trades carrying an instrument id drawn from k distinct ids. The id is the
/ left-join key: a long, which is one of the key types .gpu.lj supports.
mkTradesById:{[n;k]
  update instrumentId:n?k from mkTrades n
 };

/ Keyed instrument reference table - the small, static right-hand side of the
/ left join. .gpu.lj requires a keyed RHS whose value columns are simple,
/ non-nested vectors, so every value column here is plain numeric.
mkInstruments:{[k]
  `instrumentId xkey ([]
    instrumentId:til k;
    refPrice:50f+k?200f;
    lotSize:100*1+k?10;
    sectorId:"i"$k?11
  )
 };

/ Quote stream for the as-of join.
/ time is strictly increasing by construction, so the as-of boundary is never
/ ambiguous and the CPU and GPU results are exactly comparable. (With random
/ timestamps at tens of millions of rows, duplicate times are common, and both
/ implementations are then free to pick either tied row.)
/ The `g attribute on sym is required by .gpu.aj for a two-column join, and is
/ preserved by .gpu.to / .gpu.xto.
mkQuotes:{[m]
  step:1|SPAN div m;
  ([]
    time:`s#.z.d+"n"$step*til m;
    sym:`g#m?SYMS;
    bid:100f+m?10f;
    ask:100f+m?10f
  )
 };

/ Join keys. Only these columns need to be GPU-resident, which is what makes
/ selective residency (.gpu.xto) worthwhile on wide tick tables.
LJ_KEYS:enlist`instrumentId;
AJ_KEYS:`time`sym;
AJ_ON:`sym`time;    / .gpu.aj / aj match on sym for equality, time as-of

/ CPU join implementations.
cpuLJ:{[t;r] t lj r};
cpuAJ:{[t;q] aj[AJ_ON;t;q]};

/ GPU join implementations. Inputs are expected to be GPU-resident or
/ mixed-residency. Both joins can return a mixed-residency table, so
/ synchronize before the caller stops the clock.
gpuLJ:{[T;R]
  r:.gpu.lj[T;R];
  .gpu.sync[];
  r
 };

gpuAJ:{[T;Q]
  r:.gpu.aj[AJ_ON;T;Q];
  .gpu.sync[];
  r
 };

/ End-to-end left join: move both tables, join, materialize on the host.
gpuLJE2E:{[t;r]
  T:.gpu.to t;
  R:.gpu.to r;
  .gpu.sync[];
  .gpu.from .gpu.lj[T;R]
 };

/ End-to-end as-of join. This moves only the join keys, which is the pattern
/ KX recommends for wide tick tables, so it is the cold-start cost of the
/ selective-residency architecture rather than of a full table transfer.
gpuAJE2E:{[t;q]
  T:.gpu.xto[AJ_KEYS;t];
  Q:.gpu.xto[AJ_KEYS;q];
  .gpu.sync[];
  .gpu.from .gpu.aj[AJ_ON;T;Q]
 };

/ Probe whether a GPU entry point is usable in this module build, so a sweep
/ fails fast with a clear message instead of erroring after minutes of data
/ generation. Returns an empty string on success, or the error text.
gpuProbe:{[f]
  @[{[f] f[]; ""};f;{[e] e}]
 };

/ Measure one invocation in milliseconds using wall-clock time.
/ Result is forced/synchronized inside the function being measured.
timeMs:{[f;x]
  t0:.z.p;
  r:f x;
  1e-6*"j"$.z.p-t0
 };

/ Average a function over reps runs.
avgMs:{[f;x;reps]
  avg {[f;x;i] timeMs[f;x]}[f;x] each til reps
 };

/ More explicit timer helpers for the transfer decomposition demo.
toGpuMs:{[x]
  t0:.z.p;
  gx:.gpu.to x;
  .gpu.sync[];
  `obj`ms!(gx;1e-6*"j"$.z.p-t0)
 };

fromGpuMs:{[x]
  t0:.z.p;
  r:.gpu.from x;
  `obj`ms!(r;1e-6*"j"$.z.p-t0)
 };

showHeader:{[s]
  -1 "";
  -1 "============================================================";
  -1 s;
  -1 "============================================================";
 };
