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
//   .catalog.claim[role;selector;by]   a writer role's claim on tables (see "Ownership" below)
//   .catalog.addSaver[role]            names a role that saves the stream (see "Savers" below)
//
// Ownership. Every partitioned table has exactly one owning writer role, resolved by
// .catalog.validate into .catalog.owners and read through .catalog.owner / .catalog.owned. A role
// that does not own a table never writes it (core/utils/part.q, .part.check, enforces that at
// each write; the one exception is the batch delegate rule for closed dates). The core's
// defaults: the persisted tables (streaming and partitioned) belong to `rdb, every other
// partitioned table to `batch. A component that brings a writer claims its tables from an early
// extension (RA_EXT_ALL), or a deployment claims them in its catalog file:
//     .catalog.claim[`wdb; `persisted; `$"intraday-writedown"];
// Selectors: `persisted (.catalog.persisted[]), `rest (every partitioned table no other claim
// covers), a key of .catalog.roles (that role's table), or a table name. Two different roles
// claiming one table is fatal in every process.
//
// Savers. A persisted table (streaming and partitioned) reaches the HDB one way only: the role
// that owns it receives the tickerplant's stream and writes the day down. Such a role is a
// saver. The RDB does not save a table its role does not own, and an owner that is not a saver
// never sees the rows, so the day's rows of that table would be dropped at every end of day
// without an error anywhere. .catalog.validate therefore refuses a persisted table whose owner
// is not a saver (fatal in every process, at start-up). The savers are: `rdb (the core
// end-of-day save); any role that claims the `persisted selector, which is what taking over
// the end-of-day save means (intraday-writedown's `wdb); and a role a component or deployment
// names with .catalog.addSaver[role] because its own process subscribes to the stream and
// saves. A table a role writes by another path (a batch loader, an ingest listener) must not be
// in .catalog.streaming.
//
// `core/utils/catalog-gen.q -schemaDir <dir>` prints a catalog that places every table on
// every tier (and marks *Raw tables as staging) for the simplest deployment.

.catalog.tiers:`rdb`hdb;
.catalog.roles:(`symbol$())!`symbol$();
.catalog.validators:()!();

// Ownership claims. level 1 = an explicit claim (.catalog.claim); 0 and -1 are the core's
// defaults, which any explicit claim outranks. Defined before the catalog file loads, so the
// file itself may claim.
.catalog.claims:([] role:`symbol$(); selector:`symbol$(); by:`symbol$(); level:`long$());
.catalog.owners:([table:`symbol$()] owner:`symbol$(); by:`symbol$(); level:`long$());
.catalog.i.addClaim:{[role;selector;by;level]
    if[not all -11h=type each (role;selector;by); '"catalog.claim: role, selector and by are symbol atoms"];
    if[any null (role;selector); '"catalog.claim: role and selector must not be null"];
    r:(role;selector;by;level);
    if[not any r~/:flip value flip .catalog.claims; `.catalog.claims insert r];
 };
// Claim tables for a writer role. Recorded here, resolved (and refused) by .catalog.validate.
//
// @param role      {symbol}  writer role (`rdb, `wdb, `batch, `ingest, ...)
// @param selector  {symbol}  `persisted | `rest | a key of .catalog.roles | a table name
// @param by        {symbol}  who claims: the component name, or `catalog for the catalog file
.catalog.claim:{[role;selector;by] .catalog.i.addClaim[role;selector;by;1];};
// The roles that save the stream, besides those claiming `persisted (see "Savers" above).
.catalog.savers:enlist `rdb;
// @param role  {symbol}  a writer role whose process subscribes to the stream and saves its tables
.catalog.addSaver:{[role]
    if[$[-11h=type role; null role; 1b]; '"catalog.addSaver: role is a non-null symbol atom"];
    .catalog.savers:distinct .catalog.savers,role;
 };
// Is `role` a saver? (plain list operations: the claims' column `by is a q keyword)
.catalog.saver:{[role] role in .catalog.savers,(.catalog.claims`role) where (.catalog.claims`selector)=`persisted};
.catalog.i.addClaim[`rdb;   `persisted; `core; 0];
.catalog.i.addClaim[`batch; `rest;      `core; -1];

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
    // Ownership: one owning writer role per partitioned table, two claimants refused
    .catalog.owners:.catalog.i.resolveOwners[part; strm inter part];
    // A persisted table is saved by its owner from the stream: the owner must be a saver
    pers:strm inter part;
    if[count bad:pers where not .catalog.saver each .catalog.owner each pers;
        .catalog.i.fail["persisted table(s) owned by a role that does not save the stream: ",
            (", " sv {[t] string[t],"=",string[.catalog.owner t]," (from ",string[.catalog.owners[t;`by]],")"} each bad),
            " - their rows would be lost at every end of day; see Savers in core/utils/catalog.q"]];
    // Component validators: each returns 1b, anything else is a failure
    {[k;f] r:@[f; (::); {[k;e] .catalog.i.fail["validator [",string[k],"] signalled: ",e]}[k]];
        if[not 1b~r; .catalog.i.fail["validator [",string[k],"] failed"]]}'[key .catalog.validators; value .catalog.validators];
    .log.info[("Deployment catalog valid: %d table(s), tiers %s, %d streaming, %d partitioned, %d staging";
        count .catalog.placement; " " sv string tiers; count strm; count part; count staging)];
    .log.info["Table ownership: ",$[count .catalog.owners;
        ", " sv {[r] string[r`table],"=",string[r`owner]," (",string[r`by],")"} each 0!.catalog.owners;   / `by is a keyword: no qsql on that column
        "no partitioned table"]];
    1b
 };

// The tables a selector names among the partitioned tables `part` (`pers`: the persisted ones).
// `rest is resolved by the caller (it depends on every other claim).
.catalog.i.selTables:{[part;pers;sel]
    $[sel=`persisted; pers;
      sel=`rest; `symbol$();
      sel in key .catalog.roles; part inter (),.catalog.roles sel;
      part inter (),sel]
 };
// Resolve the claims into ([table] owner; by; level) for the partitioned tables: the highest
// level that covers a table wins; two different roles at that level are fatal. `rest covers
// what no other claim (of any level) names.
.catalog.i.resolveOwners:{[part;pers]
    // plain list operations throughout: the column `by is a q keyword, so no qsql on these
    c:.catalog.claims;
    role:c`role; sel:c`selector; who:c`by; lvl:c`level;
    known:`persisted`rest,(key .catalog.roles),key .catalog.placement;
    if[count bad:where not sel in known;
        .catalog.i.fail["unknown ownership selector ",(", " sv {[r;s;b] string[r],".",string[s]," (from ",string[b],")"}'[role bad; sel bad; who bad]),
            " - a selector is `persisted, `rest, a key of .catalog.roles or a table name"]];
    tabs:.catalog.i.selTables[part;pers] each sel;
    rest:part except raze tabs;
    tabs:@[tabs; where sel=`rest; :; (sum sel=`rest)#enlist rest];
    res:{[tabs;role;who;lvl;t]
        m:where t in/: tabs;
        if[0=count m; :`table`owner`by`level!(t;`;`;0N)];
        m:m where lvl[m]=max lvl m;
        if[1<count distinct role m;
            a:first m; b:first m where role[m]<>role a;
            .catalog.i.fail["table ",string[t]," has two owners: ",string[role a]," (from ",string[who a],") and ",string[role b]," (from ",string[who b],")"]];
        `table`owner`by`level!(t; role first m; who first m; lvl first m)
    }[tabs;role;who;lvl] each part;
    $[count res; `table xkey res; ([table:`symbol$()] owner:`symbol$(); by:`symbol$(); level:`long$())]
 };

// The owning writer role of table `t` (` when it has none: not partitioned, or the catalog is
// not validated yet).
.catalog.owner:{[t] $[t in key .catalog.owners; .catalog.owners[t;`owner]; `]};
// The tables writer role `role` owns.
.catalog.owned:{[role] exec table from .catalog.owners where owner=role};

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
