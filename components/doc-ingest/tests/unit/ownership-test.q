// components/doc-ingest/tests/unit/ownership-test.q — the component's table-ownership claim
// (src/catalog-ext.q, an early extension every process loads) against the REAL
// core/utils/catalog.q and dual-mode's catalog extension: the claim in either load order,
// what the ownership is without it, a conflicting claim refused at validation; the guard
// (.part.check) as each writer role sees the two role tables with the claim loaded (the
// listener owns them on any date; the batch role is a delegate on closed dates only); and the
// listener's own start-up refusal (src/ingest.q run as the real process without the claim).
// The write path itself (.rag.insert) is insert-search-test.q's.
// Run through: q tests/unit/run-unit.q -suite doc-ingest -q
.ra.home:.ut.home; .ra.fatal:{[m] p:"Invalid deployment catalog ["; '$[p~(count p)#m; p,"<catalog>",(first ss[m;"]: "])_m; m]};
.log.info:{[x]}; .log.warn:{[x]}; .log.error:{[x]}; .log.fatal:{[x]}; .log.debug:{[x]};
setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/catalog.q"];
freshCatalog:{[] system"l ",.ut.home,"/core/utils/catalog.q"};
DM:.ut.home,"/components/dual-mode/src/catalog-ext.q";
DI:.ut.home,"/components/doc-ingest/src/catalog-ext.q";
owners:{[] .catalog.validate[]; exec table!owner from .catalog.owners};

.ut.feature "catalog-ext.q: the claim";
freshCatalog[]; system"l ",DM; system"l ",DI;
.ut.match["content and vectors belong to the ingest role; the deployment's persisted tables stay with rdb"; {owners[]}; `trade`quote`content`vectors!`rdb`rdb`ingest`ingest];
.ut.match["the claims are recorded at level 1 for this component"; {flip value flip 2_.catalog.claims}; ((`ingest;`content;`$"doc-ingest";1); (`ingest;`vectors;`$"doc-ingest";1))];
.ut.match["the owner records who claimed"; {(0!.catalog.owners)[`by] 2 3}; 2#`$"doc-ingest"];
.ut.match[".catalog.owned: the listener's tables, and nothing left for batch"; {(.catalog.owned `ingest; .catalog.owned `batch)}; (`content`vectors; `symbol$())];
.ut.match["loading the extension twice records the claims once"; {system"l ",DI; count .catalog.claims}; 4];
.ut.match["load order does not matter: the claim before dual-mode's roles exist"; {freshCatalog[]; system"l ",DI; system"l ",DM; owners[]}; `trade`quote`content`vectors!`rdb`rdb`ingest`ingest];
.ut.match["renamed role tables are claimed through the role names"; {freshCatalog[]; .catalog.roles:`content`vectors!`docs`embeddings; system"l ",DM; system"l ",DI; owners[]}; `trade`quote`docs`embeddings!`rdb`rdb`ingest`ingest];
.ut.match["without the extension the role tables fall to the core default: batch"; {freshCatalog[]; system"l ",DM; owners[]}; `trade`quote`content`vectors!`rdb`rdb`batch`batch];
.ut.err["without dual-mode the selectors name nothing the catalog knows: validation fails loudly"; {freshCatalog[]; system"l ",DI; .catalog.validate[]}; "*unknown ownership selector ingest.content (from doc-ingest), ingest.vectors (from doc-ingest)*"];
.ut.err["a second role claiming the content table is refused at validation, naming both"; {freshCatalog[]; system"l ",DM; system"l ",DI; .catalog.claim[`batch;`content;`catalog]; .catalog.validate[]}; "*table content has two owners: ingest (from doc-ingest) and batch (from catalog)"];

.ut.feature "the guard with the claim loaded";
freshCatalog[]; system"l ",DM; system"l ",DI; .catalog.validate[];
system"l ",.ut.home,"/core/utils/part.q";
tmp:.ut.tmpdir[]; hdb:hsym `$tmp,"/hdb"; system"mkdir -p ",tmp,"/hdb ",tmp,"/tplogs";
setenv[`TPLOG_DIR; tmp,"/tplogs"]; setenv[`TPLOG_NAME; "tpLog"]; setenv[`IDB_DIR; ""];
TODAY:.z.D; H:2025.07.01;
chk:{[role;dt;t] .part.setRole role; .part.check[hdb;dt;t]};
.ut.match["the listener (ingest) owns both tables: today and a past date"; {raze chk[`ingest;;] ./: (TODAY;H) cross `content`vectors}; 4#`owner];
.ut.err["the batch loader is refused on the current day"; {chk[`batch;TODAY;`content]}; "ownership: batch may not write content for *: owned by ingest (the date is open)"];
.ut.err["the embedding loader (also role batch) is refused on the current day"; {chk[`batch;TODAY;`vectors]}; "ownership: batch may not write vectors for *: owned by ingest (the date is open)"];
.ut.match["both are delegates on a historical date"; {chk[`batch;H] each `content`vectors}; `delegate`delegate];
C1:TODAY-1; (hsym `$tmp,"/tplogs/tpLog",string C1) 0: enlist "log";
.ut.err["refused on a closing day (its TP log exists, no closure record)"; {chk[`batch;C1;`vectors]}; "*owned by ingest (the date is open)"];
.ut.match["delegates once the day has its closure record"; {system"mkdir -p '",tmp,"/hdb/closed$'"; (hsym `$tmp,"/hdb/closed$/",string C1) 0: ("date=",string C1; "complete=1"; "by=wdb"); chk[`batch;C1] each `content`vectors}; `delegate`delegate];
.ut.err["the end-of-day saver never writes them"; {chk[`rdb;H;`content]}; "ownership: rdb may not write content for 2025.07.01: owned by ingest"];
.ut.err["the listener never writes a persisted table"; {chk[`ingest;H;`trade]}; "ownership: ingest may not write trade for 2025.07.01: owned by rdb"];

.ut.feature "ingest.q refuses to start without its claim";
// the real process, with dual-mode's extension only: the role tables resolve to batch, so the
// listener must stop before it opens anything (it would otherwise fail at the first insert)
(hsym `$tmp,"/catalog.q") 0: (".catalog.placement:(enlist `trade)!enlist `rdb`hdb;"; ".catalog.partitioned:enlist `trade;"; ".catalog.streaming:enlist `trade;");
system"mkdir -p ",tmp,"/schemas"; (hsym `$tmp,"/schemas/base.q") 0: enlist "trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());";
start:{[extAll]
    o:tmp,"/run.out"; sh:tmp,"/run.sh";
    (hsym `$sh) 0: ("#!/bin/sh";
        "export CATALOG_FILE='",tmp,"/catalog.q' LOG_FILE=0 EMBED_DIMS=3 EMBED_METRIC=CS EMBED_MODEL=m INGEST_TOKENIZE=0 RA_EXT_ALL='",extAll,"'";
        "q ",.ut.home,"/components/doc-ingest/src/ingest.q -hdbDir ",tmp,"/hdb -schemaDir ",tmp,"/schemas:",.ut.home,"/components/dual-mode/schemas -gwPort 44499 -hdbPort 44498 -procName INGEST_UT -q > ",o," 2>&1 < /dev/null";
        "echo EXIT=$? >> ",o);
    system"/bin/sh ",sh;
    l:read0 hsym `$o;
    `exit`out!("J"$5_last l; -1_l)};
said:{[r;sub] any {[sub;l] 0<count ss[l;sub]}[sub] each r`out};
r:start DM;
.ut.match["exit 1"; {r`exit}; 1];
.ut.true["the fatal line names the table, the role that owns it and the fix"; {said[r;"doc-ingest: table content is owned by the writer role"] and said[r;"batch"] and said[r;"components/doc-ingest/src/catalog-ext.q"]}];
.ut.match["nothing was created under the HDB root (not even the sym file or the collection catalogue)"; {(key ` sv hdb,`sym; key ` sv hdb,`ingestState)}; (();())];
(hsym `$tmp,"/claim-two.q") 0: enlist ".catalog.claim[`batch; `vectors; `catalog];";
r:start DM," ",DI," ",tmp,"/claim-two.q";
.ut.match["with its claim and a conflicting one: stopped by the catalog validation, exit 1"; {r`exit}; 1];
.ut.true["naming both claimants"; {said[r;"table vectors has two owners: ingest (from doc-ingest) and batch (from catalog)"]}];
