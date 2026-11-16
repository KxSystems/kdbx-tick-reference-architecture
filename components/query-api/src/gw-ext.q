// components/query-api/src/gw-ext.q — gateway extension: load the structured query API
//
// The GW does not mount any database, so the API's registry comes from the schema files
// (the same ones the TP loads) and the deployment catalog. Loaded at the GW's extension point,
// after the tier registry and REST bootstrap, before the timer. Works with the core's
// synchronous dispatch and with query-scaling's deferred-sync dispatch unchanged.
// The GW has root tables of its own (CONNECTIONS), so check the catalog against exactly the
// tables the schema files define
.api.i.before:tables`.;
.main.loadDir["Schema"; $[`schemaDir in key CLI_ARGS; first CLI_ARGS[`schemaDir]; getenv`SCHEMA_DIR]];
.catalog.checkSchemas[(tables`.) except .api.i.before];
system"l ",.ra.path"components/query-api/src/api.q";
system"l ",.ra.path"components/query-api/src/api-cmp.q";
.api.init[];
// Every entry point ends in .kxgw.query and never composes on its result, so a direct call of
// one is a message the deferred-sync GW may suspend (core 1.2.0 .kxgw.addEntryPoint)
.kxgw.addEntryPoint each `.api.query`.api.qsql`.api.meta`.api.compareWindows;
.log.info["Query API installed: .api.query .api.qsql .api.meta .api.compareWindows"];
