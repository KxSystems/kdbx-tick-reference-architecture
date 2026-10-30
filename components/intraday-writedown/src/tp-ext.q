// components/intraday-writedown/src/tp-ext.q — tickerplant extension
//
// The writedown RDB relays its post-flush watermark to the chained (query-role) RDBs THROUGH
// the TP, so the shed signal rides the same ordered connection as `upd`: a query RDB has
// provably received every to-be-shed row before it is told to shed. Structurally mirrors .u.end.

// @desc Handles of subscribers that want shed signals (the chained RDBs); cleaned on disconnect
.u.shedSubs:`int$();

// @desc Register the calling subscriber (.z.w) as a shed target — idempotent across reconnects
.u.regShed:{[] .u.shedSubs:distinct .u.shedSubs,.z.w; `ok};

// @desc Relay a flush watermark to every registered query RDB (they drop rows where time < w)
//
// @param w       {timespan}  Flush cutoff
.u.broadcastWatermark:{[w] .u.broadcast[`.rdb.shedTo; enlist w; .u.shedSubs]};

.hooks.pc[`uShedSubs]:{[h] .u.shedSubs:.u.shedSubs except h};

.metrics.collectors[`tpShed]:{[] .metrics.g[`tp_shed_subscribers; "Chained RDBs registered for watermark relay.";count .u.shedSubs]};
