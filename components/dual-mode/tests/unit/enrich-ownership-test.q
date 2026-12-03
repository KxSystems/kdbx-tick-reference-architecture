// components/dual-mode/tests/unit/enrich-ownership-test.q — src/enrich-load.q as a writer under
// per-table ownership, run as the REAL one-shot process (a grandchild q per load) against a
// scratch HDB root with the dual-mode schemas and catalog extension. The loader runs as writer
// role `batch. Covers: the role tables as the batch role's own (no document ingest: any date,
// delegate=0); with another role claiming them (as doc-ingest's catalog-ext.q does) the loader
// refused on the current day and on a closing day, before either write, exit 3, both tables
// untouched; the delegate rule on a closed / historical date (vectors committed with
// delegate=1, content/vectorID backfilled in place); the content check made before the vectors
// write; -mode append / overwrite through the build; a stub content partition skipped; and that
// the loader no longer uses `.Q.chk` or clears a live partition.
// Run through: q tests/unit/run-unit.q -suite enrich-ownership -q
tmp:.ut.tmpdir[];
system"mkdir -p ",tmp,"/hdb ",tmp,"/tplogs ",tmp,"/ext ",tmp,"/schemas";
(hsym `$tmp,"/schemas/base.q") 0: enlist "trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());";
(hsym `$tmp,"/catalog.q") 0: (".catalog.placement:(enlist `trade)!enlist `rdb`hdb;"; ".catalog.partitioned:enlist `trade;"; ".catalog.streaming:enlist `trade;");
DMEXT:.ut.home,"/components/dual-mode/src/catalog-ext.q";
// what a document-ingest component's early extension does: its writer role claims both tables
(hsym `$tmp,"/ext/claim-both.q") 0: (".catalog.claim[`ingest; `content; `ut];"; ".catalog.claim[`ingest; `vectors; `ut];");
(hsym `$tmp,"/ext/claim-content.q") 0: enlist ".catalog.claim[`ingest; `content; `ut];";
BOTH:DMEXT," ",tmp,"/ext/claim-both.q";
CONTENT:DMEXT," ",tmp,"/ext/claim-content.q";
// the embedder's output: vectors CSV and its sibling association map
(hsym `$tmp,"/vec.csv") 0: ("vectorID,denseVector,denseModel,tokens,tokenModel"; "v1,0.1 0.2 0.3,m,1:2 3:1,m"; "v2,0.4 0.5 0.6,m,4:1,m");
(hsym `$tmp,"/vec.map.csv") 0: ("sourceID,recordID,vectorID"; "s1,r1,v1"; "s1,r2,v2");
hdb:hsym `$tmp,"/hdb";
// Run enrich-load.q with the scratch environment; returns `exit`out!(code; console lines)
run:{[dt;extra;extAll]
    o:tmp,"/run.out"; sh:tmp,"/run.sh";
    (hsym `$sh) 0: ("#!/bin/sh";
        "export CATALOG_FILE='",tmp,"/catalog.q' TPLOG_DIR='",tmp,"/tplogs' TPLOG_NAME=tpLog IDB_DIR= LOG_FILE=0 RA_EXT_ALL='",extAll,"'";
        "q ",.ut.home,"/components/dual-mode/src/enrich-load.q -file ",tmp,"/vec.csv -date ",string[dt]," ",extra," -hdbDir ",tmp,"/hdb -schemaDir ",tmp,"/schemas:",.ut.home,"/components/dual-mode/schemas -procName ENRICH_UT -q > ",o," 2>&1 < /dev/null";
        "echo EXIT=$? >> ",o);
    system"/bin/sh ",sh;
    l:read0 hsym `$o;
    `exit`out!("J"$5_last l; -1_l)
 };
said:{[r;sub] any {[sub;l] 0<count ss[l;sub]}[sub] each r`out};
// This process writes the content fixtures itself, through the real primitives, as the role
// that owns content in the case at hand
.log.info:{[x]}; .log.warn:{[x]}; .log.error:{[x]}; .log.debug:{[x]};
OWNER:`content`vectors`trade!`batch`batch`rdb;
.catalog.partitioned:key OWNER; .catalog.owner:{[t] $[t in key OWNER; OWNER t; `]}; .catalog.owned:{[r] where OWNER=r}; .catalog.persisted:{[] enlist `trade};
system"l ",.ut.home,"/components/dual-mode/schemas/dual-mode-schemas.q";
system"l ",.ut.home,"/components/batch-ingest/utils/hdbwrite.q";
crow:{[rid] update time:0D09:00, sym:`docs, sourceID:enlist "s1", recordID:enlist rid, eventTime:.z.p, content:enlist "text", vectorID:enlist (), sourceType:`doc, sourceURI:enlist "u", page:1, chunkType:`para, metadata:enlist "{}" from 1#0#content};
putContent:{[role;dt] OWNER[`content`vectors]:role; .part.setRole role; .hdbw.write[hdb;dt;`content;(cols content) xcols raze crow each ("r1";"r2");cols content;`overwrite]};
pdir:{[dt;t] ` sv hdb,(`$string dt),t};
rd:{[dt;t] sym::get ` sv hdb,`sym; get ` sv pdir[dt;t],`};
snap:{[p] fs:asc (),key p; fs!{[p;f] read1 ` sv p,f}[p] each fs};
marker:{[dt;t] .part.owner[hdb;dt;t]};
builds:{[] count (),@[key; ` sv hdb,.part.wip; {()}]};
closeRec:{[dt] system"mkdir -p '",tmp,"/hdb/closed$'"; (hsym `$tmp,"/hdb/closed$/",string dt) 0: ("date=",string dt; "complete=1"; "reason="; "by=rdb"; "proc=RDB"; "epoch=-1"; "msgs=0"; "rows="; "skipped="; "at=",string .z.p);};
TODAY:.z.D; H:2025.07.01;

.ut.feature "no document ingest: content and vectors are the batch role's own";
putContent[`batch;TODAY];
r:run[TODAY;"";DMEXT];
.ut.match["the current day loads: exit 0"; {r`exit}; 0];
.ut.match["vectors: one row per vectorID, sorted, p# on sym"; {t:rd[TODAY;`vectors]; (count t; t`vectorID; attr t`sym)}; (2; ("v1";"v2"); `p)];
.ut.match["vectors: dense vectors and token bags parsed"; {t:rd[TODAY;`vectors]; (t`denseVector; first t`tokens)}; ((0.1 0.2 0.3e; 0.4 0.5 0.6e); 1 3!2 1)];
.ut.match["the vectors .owner marker: the batch role wrote its own table"; {`role`writer`delegate#marker[TODAY;`vectors]}; `role`writer`delegate!("batch";"batch";enlist "0")];
.ut.match["content.vectorID backfilled by (sourceID, recordID)"; {exec vectorID from rd[TODAY;`content]}; (enlist "v1"; enlist "v2")];
.ut.true["the loader says it wrote as the owner"; {said[r;"as owner"]}];
.ut.match["no build is left behind"; {builds[]}; 0];

.ut.feature "-mode append and -mode overwrite go through the build";
.ut.match["append (the default) commits a copy plus the new rows"; {run[TODAY;"";DMEXT]; count rd[TODAY;`vectors]}; 4];
r:run[TODAY;"-mode overwrite";DMEXT];
.ut.match["overwrite replaces the partition"; {(r`exit; count rd[TODAY;`vectors])}; (0; 2)];
.ut.false["nothing is cleared up front"; {said[r;"clearing existing vectors partition"]}];
.ut.match["a date with no content partition: vectors written, the backfill skipped, exit 0"; {r:run[H-1;"";DMEXT]; (r`exit; count rd[H-1;`vectors]; said[r;"skipping vectorID backfill"])}; (0; 2; 1b)];
.ut.true["...and the commit left an empty content stub there instead of .Q.chk writing one in place"; {.part.isStub[hdb;H-1;`content]}];
.ut.match["a stub content partition is not backfilled"; {r:run[H-1;"-mode overwrite";DMEXT]; (r`exit; said[r;"is an empty stub; skipping vectorID backfill"]; .part.isStub[hdb;H-1;`content])}; (0; 1b; 1b)];

.ut.feature "the role tables claimed by another writer (document ingest attached): open dates refused";
V0:snap pdir[TODAY;`vectors]; C0:snap pdir[TODAY;`content];
r:run[TODAY;"-mode overwrite";BOTH];
.ut.match["the current day: exit code 3 (ownership)"; {r`exit}; 3];
.ut.true["the refusal names the role, the table, the date and the owner"; {said[r;"ownership: batch may not write vectors for ",string[TODAY],": owned by ingest (the date is open)"]}];
.ut.true["and says closed dates only"; {said[r;"CLOSED dates only"]}];
.ut.false["the vectors file was never read"; {said[r;"read 2 vector rows"]}];
.ut.true["both partitions are byte-identical: nothing was cleared, nothing written"; {(V0~snap pdir[TODAY;`vectors]) and C0~snap pdir[TODAY;`content]}];
.ut.match["no build was made"; {builds[]}; 0];
C1:TODAY-1; (hsym `$tmp,"/tplogs/tpLog",string C1) 0: enlist "log";
.ut.match["a closing day (its TP log, no closure record): exit 3, nothing written"; {r:run[C1;"";BOTH]; (r`exit; key ` sv hdb,`$string C1)}; (3; ())];

.ut.feature "the delegate rule: a closed or historical date of the claimed tables";
putContent[`ingest;H];
r:run[H;"";BOTH];
.ut.match["a historical date: exit 0"; {r`exit}; 0];
.ut.match["vectors committed for the owner by the batch role: delegate=1"; {`role`writer`delegate#marker[H;`vectors]}; `role`writer`delegate!("ingest";"batch";enlist "1")];
.ut.true["the loader says it wrote as a delegate"; {said[r;"as delegate"]}];
.ut.match["content/vectorID backfilled in place"; {exec vectorID from rd[H;`content]}; (enlist "v1"; enlist "v2")];
.ut.match["the content directory is still the owner's (its marker untouched by the in-place column write)"; {`role`writer`delegate#marker[H;`content]}; `role`writer`delegate!("ingest";"ingest";enlist "0")];
.ut.match["the closing day once it has its closure record: exit 0, delegate=1"; {closeRec C1; r:run[C1;"";BOTH]; (r`exit; (marker[C1;`vectors])`delegate)}; (0; enlist "1")];

.ut.feature "both tables are checked before either is written";
// only content is claimed: vectors is still the batch role's own, so its check passes; the
// content partition exists for the current day, so the later column write would be refused
V1:snap pdir[TODAY;`vectors];
r:run[TODAY;"-mode overwrite";CONTENT];
.ut.match["refused on the content table: exit 3"; {r`exit}; 3];
.ut.true["naming content"; {said[r;"ownership: batch may not write content for ",string[TODAY],": owned by ingest (the date is open)"]}];
.ut.true["the vectors partition was not rewritten first"; {V1~snap pdir[TODAY;`vectors]}];
.ut.match["with no content partition for the date there is no content write to refuse: vectors load as the owner"; {r:run[TODAY+1;"";CONTENT]; (r`exit; `role`delegate#marker[TODAY+1;`vectors])}; (0; `role`delegate!("batch";enlist "0"))];
.ut.match["two roles claiming one table stops the loader at start-up: exit 1, both claimants named"; {(hsym `$tmp,"/ext/claim-two.q") 0: (".catalog.claim[`ingest; `vectors; `ut];"; ".catalog.claim[`other; `vectors; `ut2];"); r:run[H-2;"";DMEXT," ",tmp,"/ext/claim-two.q"]; (r`exit; said[r;"table vectors has two owners: ingest (from ut) and other (from ut2)"]; key ` sv hdb,`$string H-2)}; (1; 1b; ())];

.ut.feature "the source";
src:read0 hsym `$.ut.home,"/components/dual-mode/src/enrich-load.q";
code:src where not (trim each src) like "//*";
lit:{[sub;l] n:count sub; $[n>count l; 0b; any sub~/:l (til 1+count[l]-n)+\:til n]};
has:{[sub] any lit[sub] each code};
.ut.false["no .Q.chk call"; {has ".Q.chk"}];
.ut.false["no .hdbw.clearPartition and no in-place .hdbw.append"; {has[".hdbw.clearPartition"] or has ".hdbw.append["}];
.ut.true["it states its writer role and checks both tables"; {has[".part.setRole`batch"] and has[".hdbw.check[HDB_DIR;DATE]; VEC_T"] and has ".hdbw.check[HDB_DIR;DATE]; CONTENT_T"}];
