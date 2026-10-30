// components/intraday-writedown/src/catalog-ext.q — early extension (RA_EXT_ALL), every process
//
// Registers the `idb query tier and places every persisted table (streaming AND partitioned)
// on it: the IDB serves exactly the tables the writedown RDB flushes, so the deployment catalog
// needs no hand edit to attach this component. Runs before .catalog.validate[].
.catalog.addTier[`idb];
{.catalog.placement[x]:distinct .catalog.placement[x],`idb} each .catalog.persisted[];
.catalog.validators[`intradayWritedown]:{[] all `idb in/: .catalog.placement .catalog.persisted[]};
