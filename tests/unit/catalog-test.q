// tests/unit/catalog-test.q — core/utils/catalog.q: .catalog.validate and its rejection rules,
// .catalog.staging / .persisted / .allowed / .addTier / .checkSchemas, and table ownership
// (.catalog.claim, .catalog.owners, .catalog.owner, .catalog.owned; two owners refused)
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
snap:{[] `placement`partitioned`streaming`tiers`roles`validators`claims!(.catalog.placement; .catalog.partitioned; .catalog.streaming; .catalog.tiers; .catalog.roles; .catalog.validators; .catalog.claims)};
restore:{[s] .catalog.placement:s`placement; .catalog.partitioned:s`partitioned; .catalog.streaming:s`streaming; .catalog.tiers:s`tiers; .catalog.roles:s`roles; .catalog.validators:s`validators; .catalog.claims:s`claims;};
GOOD:snap[];
SAVERS0:.catalog.savers;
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

// ── Table ownership ──────────────────────────────────────────────────────
// The fixture plus two tables the RDB does not stream: `doc (the `content role's table) and
// `ref. Persisted: trade quote. Everything below validates from that base and restores it.
OWNBASE:{[] .catalog.placement[`doc`ref]:(enlist `hdb; enlist `hdb); .catalog.partitioned:`trade`quote`doc`ref; .catalog.roles[`content]:`doc;};
// Apply the base and a mutation, validate, restore; returns .catalog.owners as table!owner
ownersWith:{[f] OWNBASE[]; f[]; r:@[{.catalog.validate[]; exec table!owner from .catalog.owners}; (::); {restore[GOOD]; 'x}]; restore[GOOD]; r};
bySrc:{[f] OWNBASE[]; f[]; .catalog.validate[]; r:(0!.catalog.owners)`by; restore[GOOD]; r};

.ut.feature "ownership: the core defaults";
.ut.match["the built-in claims: rdb the persisted tables (level 0), batch the rest (level -1)"; {flip value flip .catalog.claims}; ((`rdb;`persisted;`core;0); (`batch;`rest;`core;-1))];
.ut.match["the fixture: every partitioned table is persisted, so rdb owns both"; {.catalog.validate[]; exec table!owner from .catalog.owners}; `trade`quote!`rdb`rdb];
.ut.match[".catalog.owners is keyed by table, with the claimant and the level"; {(keys .catalog.owners; cols value .catalog.owners)}; (enlist `table; `owner`by`level)];
.ut.match["a partitioned table the RDB does not stream belongs to batch"; {ownersWith {}}; `trade`quote`doc`ref!`rdb`rdb`batch`batch];
.ut.match["the defaults are attributed to the core"; {distinct bySrc {}}; enlist `core];
.ut.match["only partitioned tables have an owner: a staging table has none"; {.catalog.validate[]; .catalog.owner `tradeRaw}; `];

.ut.feature "ownership: .catalog.claim";
.ut.match["a claim on `persisted takes the persisted tables from rdb"; {ownersWith {.catalog.claim[`wdb;`persisted;`iw]}}; `trade`quote`doc`ref!`wdb`wdb`batch`batch];
.ut.match["...and the owner records who claimed, at level 1"; {OWNBASE[]; .catalog.claim[`wdb;`persisted;`iw]; .catalog.validate[]; r:.catalog.owners `trade; restore[GOOD]; r}; `owner`by`level!(`wdb;`iw;1)];
.ut.match["a claim by .catalog.roles key takes that role's table"; {ownersWith {.catalog.claim[`ingest;`content;`di]}}; `trade`quote`doc`ref!`rdb`rdb`ingest`batch];
.ut.match["a role selector is resolved at validation: the claim may precede the role"; {ownersWith {.catalog.roles:(`symbol$())!`symbol$(); .catalog.placement[`content]:enlist `hdb; .catalog.partitioned,:`content; .catalog.claim[`ingest;`content;`di]; .catalog.roles[`content]:`doc}}; `trade`quote`doc`ref`content!`rdb`rdb`ingest`batch`batch];
.ut.match["a claim by table name"; {ownersWith {.catalog.claim[`loader;`ref;`catalog]}}; `trade`quote`doc`ref!`rdb`rdb`batch`loader];
.ut.match["a table claim outranks the default on a persisted table (the claimant is a saver: see the saver rule below)"; {r:@[ownersWith; {.catalog.addSaver`loader; .catalog.claim[`loader;`quote;`catalog]}; {x}]; .catalog.savers:SAVERS0; r}; `trade`quote`doc`ref!`rdb`loader`batch`batch];
.ut.match["a level-1 `rest takes what no other claim names: not the persisted tables, not a claimed table"; {ownersWith {.catalog.claim[`loader;`rest;`x]; .catalog.claim[`ingest;`content;`di]}}; `trade`quote`doc`ref!`rdb`rdb`ingest`loader];
.ut.match["the same role may cover a table twice (persisted and by name)"; {ownersWith {.catalog.claim[`wdb;`persisted;`iw]; .catalog.claim[`wdb;`trade;`catalog]}}; `trade`quote`doc`ref!`wdb`wdb`batch`batch];
.ut.match["a repeated claim is recorded once"; {.catalog.claim[`wdb;`persisted;`iw]; .catalog.claim[`wdb;`persisted;`iw]; r:count .catalog.claims; restore[GOOD]; r}; 3];
.ut.match["a claim on a placed table that is not partitioned covers nothing"; {ownersWith {.catalog.claim[`loader;`tradeRaw;`x]}}; `trade`quote`doc`ref!`rdb`rdb`batch`batch];
.ut.err["role and selector are symbol atoms"; {.catalog.claim[`wdb;"persisted";`iw]}; "catalog.claim: role, selector and by are symbol atoms"];
.ut.err["a null role is refused"; {.catalog.claim[`;`persisted;`iw]}; "catalog.claim: role and selector must not be null"];
.ut.true["a refused claim records nothing"; {.catalog.claims~GOOD`claims}];

.ut.feature "ownership: .catalog.owner / .catalog.owned";
OWNBASE[]; .catalog.claim[`wdb;`persisted;`iw]; .catalog.claim[`ingest;`content;`di]; .catalog.validate[];
.ut.match[".catalog.owner of each table"; {.catalog.owner each `trade`quote`doc`ref}; `wdb`wdb`ingest`batch];
.ut.match[".catalog.owner of an unknown table is the null symbol"; {.catalog.owner `nosuch}; `];
.ut.match[".catalog.owned lists a role's tables in catalog order"; {.catalog.owned each `wdb`ingest`batch}; (`trade`quote; enlist `doc; enlist `ref)];
.ut.match["a role that lost its tables owns nothing (the core RDB with a saver attached)"; {.catalog.owned `rdb}; `symbol$()];
.ut.match["an unknown role owns nothing"; {.catalog.owned `nobody}; `symbol$()];
.ut.true["every partitioned table has exactly one owner"; {(asc exec table from .catalog.owners)~asc .catalog.partitioned}];
restore[GOOD]; .catalog.validate[];

.ut.feature "ownership: start-up refusal";
.ut.err["two roles claiming one table is fatal and names both and where each came from"; {ownersWith {.catalog.claim[`wdb;`persisted;`iw]; .catalog.claim[`loader;`trade;`mine]}}; "Invalid deployment catalog*table trade has two owners: wdb (from iw) and loader (from mine)"];
.ut.err["two roles on `persisted"; {ownersWith {.catalog.claim[`wdb;`persisted;`iw]; .catalog.claim[`other;`persisted;`x]}}; "*table trade has two owners: wdb (from iw) and other (from x)"];
.ut.err["two roles on one role table"; {ownersWith {.catalog.claim[`ingest;`content;`di]; .catalog.claim[`loader;`doc;`x]}}; "*table doc has two owners: ingest (from di) and loader (from x)"];
.ut.err["two level-1 `rest claims"; {ownersWith {.catalog.claim[`a;`rest;`x]; .catalog.claim[`b;`rest;`y]}}; "*table doc has two owners: a (from x) and b (from y)"];
.ut.err["an unknown selector fails validation, naming the claim"; {ownersWith {.catalog.claim[`wdb;`nosuch;`iw]}}; "*unknown ownership selector wdb.nosuch (from iw)*"];
.ut.err["every unknown selector is named"; {ownersWith {.catalog.claim[`wdb;`nosuch;`iw]; .catalog.claim[`x;`other;`y]}}; "*unknown ownership selector wdb.nosuch (from iw), x.other (from y)*"];
.ut.true["the claims are intact after the rejected validations"; {GOOD~snap[]}];

.ut.feature "ownership: a persisted table must be owned by a role that saves the stream";
// r2 review S2-3. The RDB saves only what its role owns and used to empty every other persisted
// table at end of day ("their owner has them"). An owner that never receives the stream has
// nothing: such a catalog lost that table's rows every day, silently. It is refused at start-up.
.ut.match["rdb is a saver by default; a role that claims `persisted is one; any other role is not"; {.catalog.claim[`wdb;`persisted;`iw]; r:(.catalog.savers; .catalog.saver each `rdb`wdb`batch`ingest`loader); restore[GOOD]; r}; (enlist `rdb; 11000b)];
.ut.err["a persisted table claimed by name for a role that does not save the stream is fatal, naming the table, the role and the claimant"; {ownersWith {.catalog.claim[`loader;`quote;`catalog]}}; "Invalid deployment catalog*persisted table(s) owned by a role that does not save the stream: quote=loader (from catalog) - their rows would be lost at every end of day*"];
.ut.err["the batch role too (the commented example of a generated catalog, on a table still in .catalog.streaming)"; {ownersWith {.catalog.claim[`batch;`trade;`catalog]}}; "*does not save the stream: trade=batch (from catalog)*"];
.ut.err["a persisted table claimed through its .catalog.roles key"; {ownersWith {.catalog.streaming,:`doc; .catalog.placement[`doc]:`rdb`hdb; .catalog.claim[`ingest;`content;`di]}}; "*does not save the stream: doc=ingest (from di)*"];
.ut.err["every such table is named"; {ownersWith {.catalog.claim[`loader;`quote;`catalog]; .catalog.claim[`loader;`trade;`catalog]}}; "*does not save the stream: trade=loader (from catalog), quote=loader (from catalog)*"];
.ut.match["the same table taken out of .catalog.streaming is not persisted: the claim is accepted"; {ownersWith {.catalog.streaming:.catalog.streaming except `quote; .catalog.claim[`loader;`quote;`catalog]}}; `trade`quote`doc`ref!`rdb`loader`batch`batch];
.ut.match["a role that claims `persisted is a saver: the claim is accepted (intraday-writedown's wdb)"; {ownersWith {.catalog.claim[`wdb;`persisted;`iw]}}; `trade`quote`doc`ref!`wdb`wdb`batch`batch];
.ut.match["a role named with .catalog.addSaver is a saver: it may take one persisted table by name"; {r:@[ownersWith; {.catalog.addSaver`loader; .catalog.claim[`loader;`quote;`catalog]}; {x}]; s:.catalog.savers; .catalog.savers:SAVERS0; (r; s)}; (`trade`quote`doc`ref!`rdb`loader`batch`batch; `rdb`loader)];
.ut.err[".catalog.addSaver takes a non-null symbol atom"; {.catalog.addSaver "loader"}; "catalog.addSaver: role is a non-null symbol atom"];
.ut.err["... null refused"; {.catalog.addSaver `}; "catalog.addSaver: role is a non-null symbol atom"];
.ut.match["the valid fixture and the core defaults still validate"; {(.catalog.savers; .catalog.validate[]; ownersWith {})}; (enlist `rdb; 1b; `trade`quote`doc`ref!`rdb`rdb`batch`batch)];
.ut.match["ownership is resolved before the component validators run (a validator may read it)"; {SEEN::`; r:withBroken {.catalog.validators[`own]:{[] SEEN::.catalog.owner `trade; 1b}}; SEEN}; `rdb];
.ut.match["validation logs the resolved ownership at info"; {LOGGED::(); .log.info:{[x] LOGGED::LOGGED,enlist x}; .catalog.validate[]; .log.info:{[x]}; LOGGED where {$[10h=type x; x like "Table ownership:*"; 0b]} each LOGGED}; enlist "Table ownership: trade=rdb (core), quote=rdb (core)"];
