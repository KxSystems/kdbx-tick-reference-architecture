// config/catalog.q — deployment catalog for the shipped samples (required by every process).
//
// One line per table in SCHEMA_DIR. See core/utils/catalog.q for the rules, and
// `q core/utils/catalog-gen.q -schemaDir <dir>` to generate a starting point.
//
// placement    table -> tiers that may serve it. `symbol$() marks a staging table that rides
//              the tickerplant only (the RTE consumes it; no RDB subscription, no EOD save).
// partitioned  tables written as date partitions by EOD or batch (must include `hdb).
// streaming    tables the RDB subscribes to and holds in memory (must include `rdb).
// tiers        tiers this deployment knows about. The core defines `rdb`hdb; a component
//              appends its own (intraday-writedown adds `idb) before validation runs.
.catalog.tiers:`rdb`hdb;
.catalog.placement:(!) . flip (
    (`energyRaw;        `symbol$());       / staging: FH -> TP -> RTE (.rte.enrich.energy) -> energy
    (`energy;           `rdb`hdb);
    (`weather;          `rdb`hdb);
    (`weatherHeatIndex; `rdb`hdb));        / derived by the registered heat-index enrichment
.catalog.partitioned:`energy`weather`weatherHeatIndex;
.catalog.streaming:  `energy`weather`weatherHeatIndex;
