// core/utils/catalog.q - the mandatory deployment catalog
//
// The catalog is trusted executable configuration, like the schema files. It is the one place
// that states, for every table in SCHEMA_DIR, which query tiers may serve it, whether it is
// written as date partitions, whether the RDB streams it, and (empty tier list) whether it is
// a staging table that rides the tickerplant only. It is loaded in every process before the
// process changes directory, and validated fail-loud.
//
// Required definitions in the catalog file (CATALOG_FILE, default $RA_HOME/config/catalog.q):
//   .catalog.placement    table -> tiers that may serve it; `symbol$() marks a staging table
//   .catalog.partitioned  tables written as date partitions (must include `hdb)
//   .catalog.streaming    tables the RDB subscribes to and holds in memory (must include `rdb)
// Optional:
//   .catalog.tiers        defaults to `rdb`hdb; a tier-adding component appends (e.g. `idb)
//                         from an early extension (RA_EXT_ALL) so validation sees it
//   .catalog.roles        role -> table, for components that need named tables (()!() here)
//   .catalog.validators   name -> {[] 1b or signal}, component rules run by .catalog.validate
//
// `core/utils/catalog-gen.q -schemaDir <dir>` prints a catalog that places every table on
// every tier (and marks *Raw tables as staging) for the simplest deployment.

.catalog.tiers:`rdb`hdb;
.catalog.roles:(`symbol$())!`symbol$();
.catalog.validators:()!();

.catalog.file:$[count f:getenv`CATALOG_FILE; f; .ra.home,"/config/catalog.q"];
if[()~key hsym `$.catalog.file;
    .ra.fatal["Deployment catalog not found: ",.catalog.file,
        " - set CATALOG_FILE, or generate one with: q core/utils/catalog-gen.q -schemaDir $SCHEMA_DIR"]];
.log.info["Loading deployment catalog [",.catalog.file,"]"];
system "l ",.catalog.file;

.catalog.i.fail:{[m] .ra.fatal["Invalid deployment catalog [",.catalog.file,"]: ",m]};
.catalog.i.syms:{[x] $[11h=abs type x; (),x; 0=count x; `symbol$(); '"expected symbols"]};

// Internal consistency. Runs once at bootstrap (after early extensions) in every process.
.catalog.validate:{[]
    missing:`placement`partitioned`streaming except key `.catalog;
    if[count missing; .catalog.i.fail["missing definitions: "," " sv string missing]];
    if[not 99h=type .catalog.placement; .catalog.i.fail[".catalog.placement must be a dictionary table!tiers"]];
    if[not 11h=type key .catalog.placement; .catalog.i.fail[".catalog.placement keys must be table symbols"]];
    tiers:@[.catalog.i.syms; .catalog.tiers; {.catalog.i.fail[".catalog.tiers: ",x]}];
    pl:@[{.catalog.i.syms each value x}; .catalog.placement; {.catalog.i.fail[".catalog.placement values: ",x]}];
    bad:(key .catalog.placement) where not all each pl in\: tiers;
    if[count bad; .catalog.i.fail["unknown tier for table(s) ",(" " sv string bad),
        " - registered tiers: "," " sv string tiers]];
    part:@[.catalog.i.syms; .catalog.partitioned; {.catalog.i.fail[".catalog.partitioned: ",x]}];
    strm:@[.catalog.i.syms; .catalog.streaming; {.catalog.i.fail[".catalog.streaming: ",x]}];
    if[count bad:part except key .catalog.placement; .catalog.i.fail["partitioned table(s) not in placement: "," " sv string bad]];
    if[count bad:strm except key .catalog.placement; .catalog.i.fail["streaming table(s) not in placement: "," " sv string bad]];
    if[count bad:part where not `hdb in/: .catalog.placement part; .catalog.i.fail["partitioned table(s) must be placed on hdb: "," " sv string bad]];
    if[count bad:strm where not `rdb in/: .catalog.placement strm; .catalog.i.fail["streaming table(s) must be placed on rdb: "," " sv string bad]];
    staging:.catalog.staging[];
    if[count bad:staging inter part,strm; .catalog.i.fail["staging table(s) (empty placement) cannot be partitioned or streaming: "," " sv string bad]];
    // Component validators: each returns 1b, anything else is a failure
    {[k;f] r:@[f; (::); {[k;e] .catalog.i.fail["validator [",string[k],"] signalled: ",e]}[k]];
        if[not 1b~r; .catalog.i.fail["validator [",string[k],"] failed"]]}'[key .catalog.validators; value .catalog.validators];
    .log.info[("Deployment catalog valid: %d table(s), tiers %s, %d streaming, %d partitioned, %d staging";
        count .catalog.placement; " " sv string tiers; count strm; count part; count staging)];
    1b
 };

// Schema agreement. Called by every process that loads SCHEMA_DIR, with the tables it loaded:
// the catalog must name exactly those tables.
//
// @param tabs    {symbol[]}  Tables defined by the schema files
.catalog.checkSchemas:{[tabs]
    tabs:(),tabs;
    if[count bad:tabs except key .catalog.placement; .catalog.i.fail["schema table(s) missing from the catalog: "," " sv string bad]];
    if[count bad:(key .catalog.placement) except tabs; .catalog.i.fail["catalog table(s) with no schema in SCHEMA_DIR: "," " sv string bad]];
    1b
 };

// Tables that ride the TP only: consumed by the RTE, never subscribed by the RDB, never saved.
.catalog.staging:{[] key[.catalog.placement] where 0=count each value .catalog.placement};

// Tables the RDB writes down at end of day.
.catalog.persisted:{[] .catalog.streaming inter .catalog.partitioned};

// The single placement predicate: may `target` serve table `t`? `all means any registered tier.
.catalog.allowed:{[t;target]
    if[not t in key .catalog.placement; :0b];
    p:.catalog.placement t;
    $[target=`all; 0<count p; target in p]
 };

// Register a query tier (components call this from an early extension).
.catalog.addTier:{[tier] .catalog.tiers:distinct .catalog.tiers,tier};
