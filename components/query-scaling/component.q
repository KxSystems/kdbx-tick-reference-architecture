// components/query-scaling/component.q — manifest (pure data, one definition per line)
//
// Query scaling: a query router (QR), N query-worker triplets (QP_i with its own read-replica
// RDB_i and HDB_i), a deferred-sync gateway (the core GW with its dispatch replaced by the
// router path) and a pool of REST adapters sharing one HTTP port. Adds concurrency and read
// isolation to the query path without changing the streaming path.
.comp.name:`query-scaling;
.comp.requires:`symbol$();
.comp.processes:`QR`RDB_N`HDB_N`QP_N`REST_GW_N;
.comp.overrides:`GW;
.comp.extends:`TP`RDB`GW;
.comp.env:`QR_PORT`REST_PORT`REST_GW_COUNT`PARALLEL_PORT_RANGE_START`REQ_TIMEOUT`MAX_QUEUE_DEPTH;
.comp.tiers:`symbol$();
.comp.version:"0.3.0";
.comp.core:"1.5.0";
.comp.modules:enlist `kx.rest;
.comp.writers:`symbol$();
.comp.owns:`symbol$();
