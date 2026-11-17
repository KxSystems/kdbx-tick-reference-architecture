// Synthetic feed publishers, loaded by the core FH from FH_ANALYTIC_DIR.
//
// The FH timer runs every niladic function in the .fh.upsert namespace on each tick. Each
// publishes column-major rows to the TP with `neg[TP_H] (".u.upd"; `table; columns)`.
// Replace or add files in this directory to feed your own source; see
// samples/data/fh-analytics-csv/publish-csv.q for a CSV-backed example.

// One energy reading per tick, published to the RAW staging table — the RTE derives the
// 15-minute timeWindow (.rte.enrich.energy) and republishes to `energy`.
.fh.upsert.energySynthetic:{[]
    neg[TP_H] (".u.upd"; `energyRaw;
        (enlist .z.N; enlist `BLOWER78_1; enlist 50f + rand 100f));
    };

// One weather observation per tick, published final — the registered heat-index enrichment
// adds weatherHeatIndex beside it.
.fh.upsert.weatherSynthetic:{[]
    neg[TP_H] (".u.upd"; `weather;
        (enlist .z.N; enlist `SanDiego; enlist .z.Z; enlist 20f + rand 10f; enlist 40f + rand 30f; enlist rand 5f; enlist rand 20f));
    };
