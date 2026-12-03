// components/intraday-writedown/tests/unit/catalog-ext-test.q — the early extension
// (src/catalog-ext.q): registers the `idb tier, places every persisted table on it, adds the
// intradayWritedown validator and claims the persisted tables for the writer role `wdb (so the
// core RDB, role `rdb, owns nothing and never saves). core/utils/catalog.q is loaded against
// the fixture catalog (trade and quote persisted, tradeRaw staging).
// Run through: q tests/unit/run-unit.q -suite intraday-writedown/tests/unit/catalog -q
.ra.home:.ut.home; .ra.fatal:{[m] p:"Invalid deployment catalog ["; '$[p~(count p)#m; p,"<catalog>",(first ss[m;"]: "])_m; m]};
.log.info:{[x]}; .log.warn:{[x]}; .log.error:{[x]}; .log.fatal:{[x]};
setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/catalog.q"];
system"l ",.ut.home,"/core/utils/catalog.q";
ext:.ut.home,"/components/intraday-writedown/src/catalog-ext.q";

.ut.feature "catalog-ext.q";
system"l ",ext;
.ut.match["the idb tier is registered after the core tiers"; {.catalog.tiers}; `rdb`hdb`idb];
.ut.match["every persisted table is placed on idb as well"; {.catalog.placement`trade`quote}; (`rdb`hdb`idb; `rdb`hdb`idb)];
.ut.match["a staging table is not"; {.catalog.placement`tradeRaw}; `symbol$()];
.ut.true["the intradayWritedown validator is registered and passes"; {.catalog.validators[`intradayWritedown][]}];
.ut.true["the whole catalog validates"; {.catalog.validate[]}];
.ut.true["the idb tier may now serve a persisted table"; {.catalog.allowed[`trade;`idb]}];
.ut.false["but not a staging table"; {.catalog.allowed[`tradeRaw;`idb]}];
.ut.match["persisted tables are unchanged"; {.catalog.persisted[]}; `trade`quote];
.ut.match["loading twice is idempotent (distinct placement, distinct tiers)"; {system"l ",ext; (.catalog.tiers; .catalog.placement`trade)}; (`rdb`hdb`idb; `rdb`hdb`idb)];
.ut.false["the validator fails when a persisted table loses its idb placement"; {.catalog.placement[`quote]:`rdb`hdb; r:.catalog.validators[`intradayWritedown][]; .catalog.placement[`quote]:`rdb`hdb`idb; r}];
.ut.err["which the catalog validation reports by validator name"; {.catalog.placement[`quote]:`rdb`hdb; r:@[.catalog.validate; (::); {.catalog.placement[`quote]:`rdb`hdb`idb; 'x}]; .catalog.placement[`quote]:`rdb`hdb`idb; r}; "*validator ?intradayWritedown? failed"];
.ut.true["a table that becomes persisted after the extension is caught by the validator"; {.catalog.placement[`tradeRaw]:`rdb`hdb; .catalog.partitioned,:`tradeRaw; .catalog.streaming,:`tradeRaw; r:not .catalog.validators[`intradayWritedown][]; .catalog.placement[`tradeRaw]:`symbol$(); .catalog.partitioned:`trade`quote; .catalog.streaming:`trade`quote; r}];

.ut.feature "table ownership: the WDB owns the persisted tables";
setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/catalog.q"];
system"l ",.ut.home,"/core/utils/catalog.q";
.ut.match["without the component the core default stands: rdb owns the persisted tables"; {.catalog.validate[]; (.catalog.owned`rdb; .catalog.owned`wdb)}; (`trade`quote; `symbol$())];
system"l ",ext;
.ut.true["the extension registers one explicit claim: wdb on `persisted, by intraday-writedown"; {(`wdb;`persisted;`$"intraday-writedown";1) in flip value flip .catalog.claims}];
.ut.match["after validation wdb owns every persisted table"; {.catalog.validate[]; (.catalog.owner each `trade`quote; asc .catalog.owned`wdb)}; (`wdb`wdb; `quote`trade)];
.ut.match["and the core RDB's role owns nothing: no RDB saves when the component is attached"; {.catalog.owned`rdb}; `symbol$()];
.ut.match["the owner record names the component"; {.catalog.owners[`trade;`by]}; `$"intraday-writedown"];
.ut.match["loading the extension twice registers the claim once"; {system"l ",ext; sum (flip value flip .catalog.claims)~\:(`wdb;`persisted;`$"intraday-writedown";1)}; 1i];
.ut.err["a second explicit claim on a persisted table by another role is fatal, naming both"; {.catalog.claim[`other; `trade; `$"some-component"]; .catalog.validate[]}; "*table trade has two owners*"];

.ut.feature "with a catalog that already lists idb";
setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/catalog.q"];
system"l ",.ut.home,"/core/utils/catalog.q";
.catalog.placement[`trade]:`rdb`idb`hdb;
system"l ",ext;
.ut.match["an existing idb placement is kept once, in its position"; {.catalog.placement`trade}; `rdb`idb`hdb];
.ut.match["the other persisted table gains it"; {.catalog.placement`quote}; `rdb`hdb`idb];
.ut.true["validates"; {.catalog.validate[]}];
