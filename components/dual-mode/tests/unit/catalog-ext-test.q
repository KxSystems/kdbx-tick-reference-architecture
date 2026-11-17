// components/dual-mode/tests/unit/catalog-ext-test.q — the dual-mode early extension
// (src/catalog-ext.q: role defaults, hdb-only placement, partitioned, the dualMode validator,
// renamed roles), .enrich.parseTokens from the enrich loader (loaded by definition, the script
// itself is a one-shot process) and the hdb-ext.q path/env helpers (.hdb.i.hdbDirNorm, the
// AIUROOT derivation, .hdb.aiu.i.envJ). core/utils/catalog.q is loaded against the fixture.
// Run through: q tests/unit/run-unit.q -suite dual-mode -q   (both dual-mode suites)
.ra.home:.ut.home; .ra.fatal:{[m] p:"Invalid deployment catalog ["; '$[p~(count p)#m; p,"<catalog>",(first ss[m;"]: "])_m; m]};
.log.info:{[x]}; .log.warn:{[x]}; .log.error:{[x]}; .log.fatal:{[x]};
setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/catalog.q"];
freshCatalog:{[] system"l ",.ut.home,"/core/utils/catalog.q"};
freshCatalog[];
ext:.ut.home,"/components/dual-mode/src/catalog-ext.q";

.ut.feature "catalog-ext.q with default role names";
system"l ",ext;
.ut.match["roles default to the table names"; {.catalog.roles`content`vectors}; `content`vectors];
.ut.match["the role tables are placed on hdb only"; {.catalog.placement`content`vectors}; (enlist `hdb; enlist `hdb)];
.ut.match["they are partitioned"; {`content`vectors in .catalog.partitioned}; 11b];
.ut.false["they are not streaming"; {any `content`vectors in .catalog.streaming}];
.ut.match["the deployment's own tables are untouched"; {.catalog.placement`trade`quote`tradeRaw}; (`rdb`hdb;`rdb`hdb;`symbol$())];
.ut.true["the dualMode validator is registered and passes"; {.catalog.validators[`dualMode][]}];
.ut.true["the whole catalog validates"; {.catalog.validate[]}];
.ut.match["staging and persisted are unchanged (role tables are never streamed)"; {(.catalog.staging[]; .catalog.persisted[])}; (enlist `tradeRaw; `trade`quote)];
.ut.match["content is served by hdb and `all, not rdb"; {.catalog.allowed[`content] each `hdb`all`rdb}; 110b];
.ut.match["loading the extension twice is idempotent"; {system"l ",ext; (.catalog.placement`content; count .catalog.partitioned; count .catalog.roles)}; (enlist `hdb; 4; 2)];
.ut.false["the validator fails when a role table loses its hdb placement"; {.catalog.placement[`vectors]:enlist `rdb; r:.catalog.validators[`dualMode][]; .catalog.placement[`vectors]:enlist `hdb; r}];
.ut.err["which the catalog validation reports"; {.catalog.placement[`vectors]:enlist `rdb; r:@[.catalog.validate; (::); {.catalog.placement[`vectors]:enlist `hdb; 'x}]; .catalog.placement[`vectors]:enlist `hdb; r}; "*vectors*"];
.ut.false["the validator fails when a role table is not partitioned"; {p:.catalog.partitioned; .catalog.partitioned:p except `content; r:.catalog.validators[`dualMode][]; .catalog.partitioned:p; r}];

.ut.feature "catalog-ext.q with renamed roles";
freshCatalog[];
.catalog.roles:`content`vectors!`docs`embeddings;
system"l ",ext;
.ut.match["the configured role names are kept"; {.catalog.roles`content`vectors}; `docs`embeddings];
.ut.match["the renamed tables are placed on hdb"; {.catalog.placement`docs`embeddings}; (enlist `hdb; enlist `hdb)];
.ut.false["the default names are not added"; {any `content`vectors in key .catalog.placement}];
.ut.match["the renamed tables are partitioned"; {`docs`embeddings in .catalog.partitioned}; 11b];
.ut.true["validates"; {.catalog.validate[]}];
.ut.match["a pre-placed role table keeps its placement (the extension only fills gaps)"; {freshCatalog[]; .catalog.placement[`content]:`rdb`hdb; system"l ",ext; .catalog.placement`content}; `rdb`hdb];

.ut.feature ".enrich.parseTokens (enrich-load.q)";
.ut.loadDefs["components/dual-mode/src/enrich-load.q"; enlist `.enrich.parseTokens];
.ut.match["id:count pairs -> long!long"; {.enrich.parseTokens "1:2 3:4"}; 1 3!2 4];
.ut.match["empty -> empty long!long"; {.enrich.parseTokens ""}; (`long$())!`long$()];
.ut.match["malformed pairs are dropped"; {.enrich.parseTokens "1:2 bad 3:4:5 6:7"}; 1 6!2 7];
.ut.match["only malformed -> empty"; {.enrich.parseTokens "a b"}; (`long$())!`long$()];
system"l ",.ut.home,"/components/batch-ingest/utils/cellparsers.q";
.ut.true["agrees with .batch.parse.tokens on every shape (the two loaders must land identical cells)"; {all {(.enrich.parseTokens x)~.batch.parse.tokens x} each ("";"1:2";"1:2 3:4";"x:1 2:y";"1:2 bad";"9:1 3:1 5:1")}];

.ut.feature "hdb-ext.q helpers";
.ut.loadDefs["components/dual-mode/src/hdb-ext.q"; `.hdb.i.hdbDirNorm`.hdb.aiu.i.envJ];
.ut.match["a trailing slash is removed"; {.hdb.i.hdbDirNorm "/x/app/hdb/"}; "/x/app/hdb"];
.ut.match["several trailing slashes are removed"; {.hdb.i.hdbDirNorm "/x/app/hdb///"}; "/x/app/hdb"];
.ut.match["no trailing slash: unchanged"; {.hdb.i.hdbDirNorm "/x/app/hdb"}; "/x/app/hdb"];
.ut.match["the root stays the root"; {.hdb.i.hdbDirNorm "/"}; "/"];
.ut.match["empty stays empty"; {.hdb.i.hdbDirNorm ""}; ""];
aiuroot:{[hdbDir;proc] ("/" sv -1_"/" vs .hdb.i.hdbDirNorm hdbDir),"/aiu/",proc};
.ut.match["AIUROOT is a sibling of the HDB dir, with or without the trailing slash"; {aiuroot[;"HDB_0"] each ("/x/app/hdb";"/x/app/hdb/")}; 2#enlist "/x/app/aiu/HDB_0"];
.ut.match["(never inside the partitioned root)"; {.ut.like[aiuroot["/x/app/hdb/";"HDB_0"]; "*/hdb/aiu/*"]}; 0b];
.ut.match["envJ: unset -> default"; {setenv[`UT_NO_SUCH; ""]; .hdb.aiu.i.envJ[`UT_NO_SUCH; 32]}; 32];
.ut.match["envJ: set -> parsed long"; {setenv[`UT_EFC; "128"]; r:.hdb.aiu.i.envJ[`UT_EFC; 64]; setenv[`UT_EFC; ""]; r}; 128];
.ut.match["envJ: non-numeric -> null long (callers must guard)"; {setenv[`UT_EFC; "abc"]; r:.hdb.aiu.i.envJ[`UT_EFC; 64]; setenv[`UT_EFC; ""]; r}; 0N];
.ut.skip["HNSW / BM25 index build, load and search"; "needs kx.ai and a mounted vectors partition: covered by the dual-mode e2e suite"];
