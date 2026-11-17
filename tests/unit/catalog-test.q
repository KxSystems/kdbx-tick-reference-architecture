// tests/unit/catalog-test.q — core/utils/catalog.q: .catalog.validate and its rejection rules,
// .catalog.staging / .persisted / .allowed / .addTier / .checkSchemas
// Loads catalog.q standalone against tests/unit/fixtures/catalog.q. .ra.fatal is stubbed to
// signal (the real one logs and exits) so every fail-loud path is observable as an error.
// Run through: q tests/unit/run-unit.q -suite catalog -q
.ra.home:.ut.home;
.ra.fatal:{[m] p:"Invalid deployment catalog ["; '$[p~(count p)#m; p,"<catalog>",(first ss[m;"]: "])_m; m]};  / q truncates signals at 254 chars: drop the checkout-dependent path so the tail survives
.log.info:{[x]}; .log.warn:{[x]}; .log.error:{[x]}; .log.fatal:{[x]};
fixture:.ut.home,"/tests/unit/fixtures/catalog.q";
setenv[`CATALOG_FILE; fixture];
system"l ",.ut.home,"/core/utils/catalog.q";

// Snapshot / restore so every negative case starts from the valid fixture
snap:{[] `placement`partitioned`streaming`tiers`roles`validators!(.catalog.placement; .catalog.partitioned; .catalog.streaming; .catalog.tiers; .catalog.roles; .catalog.validators)};
restore:{[s] .catalog.placement:s`placement; .catalog.partitioned:s`partitioned; .catalog.streaming:s`streaming; .catalog.tiers:s`tiers; .catalog.roles:s`roles; .catalog.validators:s`validators;};
GOOD:snap[];
// Apply a mutation, validate, restore; returns validate's result or re-signals its error
withBroken:{[f] f[]; r:@[.catalog.validate; (::); {restore[GOOD]; 'x}]; restore[GOOD]; r};

.ut.feature "loading";
.ut.match["the catalog path comes from CATALOG_FILE"; {.catalog.file}; fixture];
.ut.match["default tiers are rdb hdb"; {.catalog.tiers}; `rdb`hdb];
.ut.match["roles default to an empty symbol dictionary"; {.catalog.roles}; (`symbol$())!`symbol$()];
.ut.match["no validators by default"; {.catalog.validators}; ()!()];
.ut.match["the fixture's definitions are loaded"; {(key .catalog.placement; .catalog.partitioned; .catalog.streaming)}; (`trade`quote`tradeRaw; `trade`quote; `trade`quote)];
.ut.err["a missing catalog file is fatal"; {setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/nope.q"]; system"l ",.ut.home,"/core/utils/catalog.q"}; "Deployment catalog not found: *nope.q*"];
setenv[`CATALOG_FILE; fixture]; .catalog.file:fixture; restore[GOOD];
.ut.match["default CATALOG_FILE is $RA_HOME/config/catalog.q"; {setenv[`CATALOG_FILE;""]; r:@[{system"l ",.ut.home,"/core/utils/catalog.q"; .catalog.file}; ::; {.catalog.file}]; setenv[`CATALOG_FILE;fixture]; .catalog.file:fixture; restore[GOOD]; r}; .ut.home,"/config/catalog.q"];

.ut.feature ".catalog.validate (valid fixture)";
.ut.true["the fixture validates"; {.catalog.validate[]}];
.ut.match["validation leaves the definitions untouched"; {snap[]}; GOOD];
.ut.match["staging = tables with an empty placement"; {.catalog.staging[]}; enlist `tradeRaw];
.ut.match["persisted = streaming inter partitioned"; {.catalog.persisted[]}; `trade`quote];
.ut.true["an atom placement value is accepted (promoted to a list)"; {withBroken {.catalog.placement[`tradeRaw]:`rdb}}];
.ut.true["an atom .catalog.partitioned is accepted"; {withBroken {.catalog.partitioned:`trade; .catalog.streaming:`trade}}];

.ut.feature ".catalog.allowed";
.ut.true["trade on rdb"; {.catalog.allowed[`trade;`rdb]}];
.ut.true["trade on hdb"; {.catalog.allowed[`trade;`hdb]}];
.ut.false["trade on a tier it is not placed on"; {.catalog.allowed[`trade;`idb]}];
.ut.true["`all means any placement"; {.catalog.allowed[`trade;`all]}];
.ut.false["a staging table on `all"; {.catalog.allowed[`tradeRaw;`all]}];
.ut.false["a staging table on rdb"; {.catalog.allowed[`tradeRaw;`rdb]}];
.ut.false["an unknown table"; {.catalog.allowed[`nosuch;`rdb]}];

.ut.feature ".catalog.addTier";
.ut.match["adds a tier at the end"; {.catalog.addTier[`idb]; .catalog.tiers}; `rdb`hdb`idb];
.ut.match["idempotent"; {.catalog.addTier[`idb]; .catalog.addTier[`idb]; .catalog.tiers}; `rdb`hdb`idb];
.ut.true["placement on the new tier validates"; {.catalog.placement[`trade]:`rdb`hdb`idb; .catalog.validate[]}];
.ut.true["and is then allowed"; {.catalog.allowed[`trade;`idb]}];
restore[GOOD];

.ut.feature ".catalog.checkSchemas";
.ut.true["exactly the catalog tables"; {.catalog.checkSchemas[`trade`quote`tradeRaw]}];
.ut.true["order does not matter"; {.catalog.checkSchemas[`tradeRaw`quote`trade]}];
.ut.err["a schema table missing from the catalog"; {.catalog.checkSchemas[`trade`quote`tradeRaw`other]}; "Invalid deployment catalog*schema table(s) missing from the catalog: other"];
.ut.err["a catalog table with no schema"; {.catalog.checkSchemas[`trade`quote]}; "*catalog table(s) with no schema in SCHEMA_DIR: tradeRaw"];
.ut.err["a single symbol is promoted (and here fails on the two missing)"; {.catalog.checkSchemas[`trade]}; "*catalog table(s) with no schema in SCHEMA_DIR: quote tradeRaw"];

.ut.feature ".catalog.validate rejects";
.ut.err["missing definitions"; {withBroken {delete partitioned from `.catalog;}}; "*missing definitions: partitioned"];
.ut.err["every missing definition is named"; {withBroken {delete partitioned from `.catalog; delete streaming from `.catalog;}}; "*missing definitions: partitioned streaming"];
.ut.err["placement must be a dictionary"; {withBroken {.catalog.placement:`trade`quote}}; "*.catalog.placement must be a dictionary table!tiers"];
.ut.err["placement keys must be symbols"; {withBroken {.catalog.placement:(1 2)!(`rdb`hdb;`rdb`hdb)}}; "*.catalog.placement keys must be table symbols"];
.ut.err["placement values must be symbols"; {withBroken {.catalog.placement[`trade]:1 2}}; "*.catalog.placement values: expected symbols"];
.ut.err["an unknown tier names the table and the registered tiers"; {withBroken {.catalog.placement[`trade]:`rdb`gpu}}; "*unknown tier for table(s) trade - registered tiers: rdb hdb"];
.ut.err["tiers must be symbols"; {withBroken {.catalog.tiers:"rdb"}}; "*.catalog.tiers: expected symbols"];
.ut.err["partitioned must be symbols"; {withBroken {.catalog.partitioned:1 2}}; "*.catalog.partitioned: expected symbols"];
.ut.err["streaming must be symbols"; {withBroken {.catalog.streaming:"trade"}}; "*.catalog.streaming: expected symbols"];
.ut.err["a partitioned table not in placement"; {withBroken {.catalog.partitioned:`trade`quote`ghost}}; "*partitioned table(s) not in placement: ghost"];
.ut.err["a streaming table not in placement"; {withBroken {.catalog.streaming:`trade`ghost}}; "*streaming table(s) not in placement: ghost"];
.ut.err["a partitioned table must be placed on hdb"; {withBroken {.catalog.placement[`quote]:enlist `rdb}}; "*partitioned table(s) must be placed on hdb: quote"];
.ut.err["a streaming table must be placed on rdb"; {withBroken {.catalog.placement[`quote]:enlist `hdb}}; "*streaming table(s) must be placed on rdb: quote"];
.ut.err["a staging table listed as streaming fails the rdb placement rule"; {withBroken {.catalog.streaming:`trade`quote`tradeRaw}}; "*must be placed on rdb: tradeRaw"];
.ut.err["a staging table listed as partitioned fails the hdb placement rule"; {withBroken {.catalog.partitioned:`trade`quote`tradeRaw}}; "*must be placed on hdb: tradeRaw"];
.ut.true["the definitions are intact after a rejected validation"; {GOOD~snap[]}];

.ut.feature ".catalog.validators (component rules)";
.ut.true["a validator returning 1b passes"; {withBroken {.catalog.validators[`ok]:{[] 1b}}}];
.ut.err["a validator returning 0b fails"; {withBroken {.catalog.validators[`no]:{[] 0b}}}; "*validator ?no? failed"];
.ut.err["a validator returning a non-boolean fails"; {withBroken {.catalog.validators[`num]:{[] 1}}}; "*validator ?num? failed"];
.ut.err["a signalling validator is reported with its message"; {withBroken {.catalog.validators[`boom]:{[] '"kaboom"}}}; "*validator ?boom? signalled: kaboom"];
.ut.match["validators run in registration order"; {CALLS::(); withBroken {.catalog.validators[`a]:{[] CALLS,:`a; 1b}; .catalog.validators[`b]:{[] CALLS,:`b; 1b}}; CALLS}; `a`b];
.ut.match["the first failing validator stops validation"; {CALLS::(); @[withBroken; {.catalog.validators[`a]:{[] CALLS,:`a; 0b}; .catalog.validators[`b]:{[] CALLS,:`b; 1b}}; ::]; CALLS}; enlist `a];
