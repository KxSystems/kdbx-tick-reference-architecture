// components/intraday-writedown/src/catalog-ext.q — early extension (RA_EXT_ALL), every process
//
// Registers the `idb query tier and places every persisted table (streaming AND partitioned)
// on it: the IDB serves exactly the tables the WDB flushes, so the deployment catalog needs no
// hand edit to attach this component. Runs before .catalog.validate[].
//
// Table ownership: with this component attached the persisted tables are written by the WDB
// (writer role `wdb), so it owns them and the core RDB (role `rdb) owns nothing and never
// saves. Loaded in every process so every writer agrees on the owner: .part.check refuses an
// RDB save, and the batch loader (role `batch) may write these tables only for a closed date,
// as a delegate. A second explicit claim on a persisted table is fatal at .catalog.validate.
.catalog.addTier[`idb];
{.catalog.placement[x]:distinct .catalog.placement[x],`idb} each .catalog.persisted[];
.catalog.validators[`intradayWritedown]:{[] all `idb in/: .catalog.placement .catalog.persisted[]};
.catalog.claim[`wdb; `persisted; `$"intraday-writedown"];
