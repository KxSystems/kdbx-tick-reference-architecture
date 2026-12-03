// End-to-end test — core + query-api + batch-ingest + dual-mode + doc-ingest (works with query-scaling too)
//
// Covers:
//   Phase 1  — listener: INGEST answers .rag.ping, resolved the catalog roles, knows its HDB
//              refresh targets (core HDB, plus every worker HDB when scaled), tokenizer state
//   Phase 2  — the .rag.* contract (carried from the reference ingest-test.q): createCollection,
//              dim mismatch, insert, search with text and provenance, document listing, the
//              explicit rejections, an opaque UUID id
//   Phase 3  — storage and indexes: content/vectors partitions for today carry the inserted rows
//              (sourceType=`doc, content.vectorID backfilled), the HDB appended them to hnsw0
//              incrementally, a one-hot query retrieves its own chunk first through .api.searchVec,
//              and (tokenizer permitting) BM25 retrieves it through .api.searchTokens
//   Phase 3b — table ownership: the listener (writer role ingest) owns content and vectors in
//              every process (.catalog.owners on the GW and the HDB); the partitions carry its
//              .owner marker and no build is left under stage$; the batch loader is refused on
//              content for the current day (exit 3, nothing changed) and loads a past date as
//              the listener's delegate (delegate=1)
//   Phase 4  — wire parity: the PyKX client script (how the NVIDIA blueprint talks to a KDB-X
//              target) when a Python with pykx is available
//   Phase 5  — lifecycle: restart.sh INGEST comes back with the persisted collection catalogue
//   Phase 5b — a persisted catalogue the listener cannot load makes it read-only: registrations
//              stay in memory and the file is never overwritten; restoring the file recovers
//   Phase 6  — (scaled runs) the refresh fanned out: a worker HDB serves today's rows
//
// Usage: q components/doc-ingest/tests/e2e-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile ...]
// Env: INGEST_PORT, HDB_PORT, EMBED_DIMS, INGEST_PYTHON, DM_E2E_SCALED=1 for the query-scaling variant.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort];
HDB_PORT:"I"$getenv`HDB_PORT;
INGEST_PORT:"I"$getenv`INGEST_PORT;
SCALED:"1"=first getenv`DM_E2E_SCALED;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
DI:.ra.home,"/components/doc-ingest";
PY:getenv`INGEST_PYTHON;
dims:"J"$getenv`EMBED_DIMS;

.t.pass:0; .t.fail:0; .t.skip:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok; [.log.info["[PASS] ",name]; .t.pass+:1; -1 "PASS ",name];
          [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]];
 };
.t.skipIf:{[cond;name] if[cond; .t.skip+:1; -1 "SKIP ",name]; cond};
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
.t.sh:{[cmd] @[{(0;system x," 2>&1")}; cmd; {(1;enlist x)}]};
ok:{[r] 0=first r};
.t.q:{[target;query] gwh (`.kxgw.query; target; query)};
.t.call:{[fn;arg] @[gwh; (fn; arg); {`error`msg!(x;"")}]};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
.t.hdbCount:{[t] .t.q[`hdb; "count select from ",string[t]," where date=.z.D, sourceType=`doc"]};
.t.vecCount:{[] .t.q[`hdb; "count select from vectors where date=.z.D, sym=`embed"]};
err:{[call] @[{ih x}; call; {x}]};
oneHot:{[dims;i] "e"$i=til dims};

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
hdbh:@[hopen; `$"::",string HDB_PORT; {.log.error["Cannot connect to HDB"]; exit 1}];
.t.check["RDB has data within 15s"; {x}; .t.waitFor[{0<.t.q[`rdb;"count energy"]}; 15]];
.t.check["a vector-capable HDB came online within 60s"; {x};
    .t.waitFor[{$[SCALED; 0<count select from .t.call[`.api.listIndexes; ()!()] where index=`hnsw0; hdbh ".hdb.capability`vectorCapable"]}; 60]];

// ── Phase 1: listener ────────────────────────────────────────────────────
.t.section "Phase 1: listener";
ih:@[hopen; `$"::",string INGEST_PORT; {.log.error["Cannot connect to INGEST"]; exit 1}];
.t.check["INGEST answers .rag.ping"; {`pong~x}; ih (`.rag.ping;`)];
.t.check["INGEST resolved the content/vectors roles"; {x~`content`vectors}; ih "(.ingest.content;.ingest.vectors)"];
tgts:ih ".ingest.hdbTargets[]";
.t.check["INGEST refresh targets: core HDB plus every worker HDB"; {x=1+$[SCALED; "J"$getenv`DM_E2E_WORKERS; 0]}; count tgts 1];
.t.check["INGEST reports its core HDB target"; {string[HDB_PORT] in x}; tgts 1];
tok:ih ".ingest.tok.enabled";
.t.check["tokenizer state is a boolean"; {-1h=type x}; tok];
-1 "tokenize-on-write: ",$[tok; "ENABLED (pykx + transformers)"; "disabled (dense-only; see the INGEST log)"];

// ── Phase 2: .rag.* contract ─────────────────────────────────────────────
.t.section "Phase 2: .rag.* contract";
base:90000+`long$.z.t mod 1000;
id1:base; id2:base+1;
coll:"ingest_test";
q1:oneHot[dims;0];
m1:`source`content_metadata!(
    "{\"source_id\":\"tdoc\",\"source_name\":\"test.pdf\",\"source_type\":\"text\"}";
    "{\"page_number\":1,\"type\":\"text\"}");
m2:`source`content_metadata!(
    "{\"source_id\":\"tdoc\",\"source_name\":\"test.pdf\",\"source_type\":\"table\"}";
    "{\"page_number\":2,\"type\":\"table\"}");
.t.check["createCollection returns the index type"; {`hnsw~x}; ih (`.rag.createCollection; coll; dims; (); "hnsw"; "CS")];
.t.check["createCollection rejects a wrong dimension"; {(99h=type x) and `error in key x};
    @[{ih(`.rag.createCollection; coll; dims+1; (); "hnsw"; "CS")}; ::; {`error`msg!("e";x)}]];
.t.check["listCollections shows the collection"; {(`$coll) in x}; ih (`.rag.listCollections;`)];
n:ih (`.rag.insert; coll; (id1;id2); (q1; oneHot[dims;1]); ("acme credit exposure note"; "risk limits table"); (m1;m2));
.t.check["insert returns the row count 2"; {2~x}; n];
rs:ih (`.rag.search; coll; q1; 20; ());
.t.check[".rag.search returns the 4-key hit dict"; {(99h=type x) and `ids`distances`docs`metas~key x}; rs];
.t.check[".rag.search finds the id1 chunk"; {(99h=type x) and (string id1) in x`ids}; rs];
.t.check[".rag.search preserved the document text"; {(99h=type x) and any (x`docs) like "acme credit*"}; rs];
.t.check[".rag.search meta source_id = content.sourceID"; {(99h=type x) and any (x`metas)[;`source] like "*\"source_id\":\"tdoc\"*"}; rs];
.t.check[".rag.search meta source_name = content.sourceURI"; {(99h=type x) and any (x`metas)[;`source] like "*test.pdf*"}; rs];
.t.check[".rag.search meta source_type = content.chunkType"; {(99h=type x) and any (x`metas)[;`source] like "*\"source_type\":\"t*"}; rs];
dw:ih (`.rag.getDocumentsWithMeta; coll);
.t.check["getDocumentsWithMeta returns rows"; {(98h=type x) and 0<count x}; dw];
.t.check["listed source = sourceURI"; {(98h=type x) and any (x`source) like "test.pdf"}; dw];
.t.check["listed metadata carries page_number"; {(98h=type x) and any (x`metadata) like "*page_number*"}; dw];
.t.check["getDocuments lists the distinct source"; {(98h=type x) and 1=count x}; ih (`.rag.getDocuments; coll)];
.t.check["reject a second collection"; {x like "*one collection*"}; err (`.rag.createCollection;"other";dims;();"hnsw";"CS")];
.t.check["reject an unsupported metadata filter"; {x like "*filters are not supported*"}; err (`.rag.search;coll;q1;1;enlist `x)];
.t.check["reject an unknown collection"; {x like "Unknown collection"}; err (`.rag.search;"unknown";q1;1;())];
.t.check["reject the unsupported delete"; {x like "Document deletion*"}; err (`.rag.deleteDocumentsByMeta;coll;())];
.t.check["reject unequal payload lengths"; {x like "*lengths differ*"}; err (`.rag.insert;coll;(1;2);enlist q1;("a";"b");(m1;m2))];
.t.check["reject duplicate ids in a batch"; {x like "*Duplicate record IDs*"}; err (`.rag.insert;coll;(7;7);(q1;q1);("a";"b");(m1;m2))];
.t.check["reject a wrong-dimension vector"; {x like "*dim_mismatch*"}; err (`.rag.insert;coll;enlist 8;enlist "e"$1 2 3;enlist "a";enlist m1)];
.t.check["rehydrate is a no-op returning 0"; {0~x}; ih (`.rag.rehydrate;`)];
uid:"123e4567-e89b-12d3-a456-426614174000";
ih (`.rag.insert;coll;enlist uid;enlist q1;enlist "opaque identifier example";enlist m1);
rs2:ih (`.rag.search;coll;q1;30;());
.t.check["an opaque UUID id survives the round trip"; {uid in x`ids}; rs2];

// ── Phase 3: storage and indexes ─────────────────────────────────────────
.t.section "Phase 3: partitions and index refresh";
.t.check["content partition for today holds the 3 doc rows"; {x=3}; .t.hdbCount[`content]];
.t.check["vectors partition for today holds the 3 chunks"; {x=3}; .t.vecCount[]];
.t.check["content.vectorID backfilled on every doc row"; {x=3}; .t.q[`hdb; "count select from content where date=.z.D, sourceType=`doc, 0<count each vectorID"]];
.t.check["dense vectors carry EMBED_DIMS entries"; {all x=dims}; .t.q[`hdb; "exec distinct count each denseVector from select denseVector from vectors where date=.z.D, sym=`embed"]];
.t.check["the writer HDB appended the chunks to hnsw0 (incremental)"; {x};
    .t.waitFor[{3<=$[SCALED; "J"$first exec dims from .t.call[`.api.listIndexes;()!()] where index=`hnsw0; hdbh "count .hdb.aiu.indexedIDs"]}; 30] or SCALED];
svr:.t.call[`.api.searchVec; `vector`n!(q1; 3)];
.t.check[".api.searchVec succeeds on the ingested vectors"; {(99h=type x) and 1b~x`success}; svr];
.t.check["the one-hot query retrieves its own chunk first (id1 or the UUID twin)"; {(first x) in (string id1; uid)}; (svr`result)`vectorID];
idx:.t.call[`.api.listIndexes; ()!()];
.t.check[".api.listIndexes shows hnsw0"; {(98h=type x) and `hnsw0 in x`index}; idx];
if[not .t.skipIf[not tok; "BM25: token bags written and the chunk retrieves itself through .api.searchTokens (tokenizer disabled)"];
    bags:.t.q[`hdb; "exec count each tokens from select tokens from vectors where date=.z.D, sym=`embed"];
    .t.check["token bags present on every ingested chunk"; {all x>0}; bags];
    bag:.t.q[`hdb; "exec first tokens from select tokens from vectors where date=.z.D, vectorID like \"",string[id2],"\""];
    st:.t.call[`.api.searchTokens; `tokens`n!(bag; 3)];
    .t.check["searchTokens returns vectorID/date/score rows"; {(98h=type x) and all `vectorID`date`score in cols x}; st];
    .t.check["BM25 ranks the id2 chunk first"; {x~string id2}; first st`vectorID];
    .t.check[".api.listIndexes shows bm25"; {(98h=type x) and `bm25 in x`index}; idx]];

// ── Phase 3b: table ownership ────────────────────────────────────────────
.t.section "Phase 3b: table ownership";
HDB_DIR:getenv`HDB_DIR;
BI:.ra.home,"/components/batch-ingest";
.t.marker:{[d;t] f:hsym `$HDB_DIR,"/",string[d],"/",string[t],"/.owner"; $[()~key f; ()!(); [l:read0 f; l:l where l like "*=*"; (`$(l?\:"=")#'l)!(1+l?\:"=")_'l]]};
.t.rc:{[cmd] r:system cmd," >/dev/null 2>&1; echo $?"; "J"$last r};
.t.check["the GW resolved the claim: ingest owns content and vectors"; {x~`ingest`ingest}; gwh ".catalog.owner each `content`vectors"];
.t.check["the HDB resolved the same owners (the claim is an early extension in every process)"; {x~`ingest`ingest}; hdbh ".catalog.owner each `content`vectors"];
.t.check["the persisted tables keep their saver"; {x~`rdb}; gwh ".catalog.owner `energy"];
.t.check["today's content and vectors carry the listener's .owner marker"; {all {(x[`role]~"ingest") and (x[`writer]~"ingest") and x[`delegate]~enlist "0"} each x}; .t.marker[.z.D] each `content`vectors];
.t.check["no build left under stage$"; {0=count x}; (),@[key; hsym `$HDB_DIR,"/stage$"; {()}]];
ccsv:HDB_DIR,"/../own-content.csv";
(hsym `$ccsv) 0: ("sourceID,recordID,content,sourceType"; "b1,br1,batch text,note");   / not a `doc row, not the listener's collection
nToday:.t.hdbCount[`content];
.t.check["the batch loader is refused on content for the current day: exit 3"; {x=3}; .t.rc["env ",BI,"/scripts/batch-load.sh -f ",ccsv," -t content -d ",string[.z.D]," -s ownership",envArg]];
.t.check["...and today's content is unchanged"; {x=nToday}; .t.hdbCount[`content]];
PAST:2024.02.29;
.t.check["a past date loads as the listener's delegate: exit 0"; {x=0}; .t.rc["env ",BI,"/scripts/batch-load.sh -f ",ccsv," -t content -d ",string[PAST]," -s ownership",envArg]];
.t.check["...marked delegate=1 for the owner ingest"; {(x[`role]~"ingest") and (x[`writer]~"batch") and x[`delegate]~enlist "1"}; .t.marker[PAST;`content]];
.t.check["...and served by the hdb tier"; {x=1}; .t.q[`hdb; "count select from content where date=",string PAST]];

// ── Phase 4: wire parity (PyKX client) ───────────────────────────────────
.t.section "Phase 4: PyKX wire parity";
havePy:(0<count PY) and not ()~key hsym `$PY;
havePykx:$[havePy; ok .t.sh PY," -c 'import pykx'"; 0b];
if[not .t.skipIf[not havePykx; "ingest-parity.py (no Python with pykx: set INGEST_PYTHON)"];
    // capture the script's output whatever its exit code (q's system signals 'os on a non-zero exit)
    // the script's output goes to a file: PyKX's embedded q re-plumbs fd 1, so a popen pipe loses it
    pf:first system "mktemp /tmp/di-parity.XXXXXX";
    out:system "PYTHONUNBUFFERED=1 ",PY," -X faulthandler ",DI,"/tests/ingest-parity.py --port ",string[INGEST_PORT]," --dims ",string[dims]," --collection ",coll," > ",pf," 2>&1; echo EXIT=$?";
    out:out,read0 hsym `$pf; system "rm -f ",pf;
    if[not "EXIT=0" in out; -1 each "  parity> ",/: out];
    .t.check["ingest-parity.py passes"; {("EXIT=0" in x) and any x like "ALL PARITY CHECKS PASSED*"}; out]];

// ── Phase 5: lifecycle ───────────────────────────────────────────────────
.t.section "Phase 5: restart keeps the collection catalogue";
pid0:ih ".z.i";
hclose ih;
system .ra.core,"/scripts/restart.sh INGEST",envArg;
.t.check["INGEST back after restart.sh within 60s"; {x}; .t.waitFor[{`pong~(ih::hopen `$"::",string INGEST_PORT) (`.rag.ping;`)}; 60]];
// without this the phase passes vacuously when restart.sh finds nothing to kill (the new
// process fails to bind and the old one keeps answering)
.t.check["the listener is a new process (restart.sh killed the old one)"; {not x~pid0}; ih ".z.i"];
.t.check["collection catalogue persisted across the restart"; {(`$coll) in x}; ih (`.rag.listCollections;`)];
.t.check["search still answers after the restart"; {uid in x`ids}; ih (`.rag.search;coll;q1;30;())];

// ── Phase 5b: a catalogue that fails to load is kept, never overwritten ──
// The persisted file is replaced by text q cannot read; the restarted listener must come up
// read-only, keep serving registrations from memory, and leave the file alone when it saves.
.t.section "Phase 5b: an unreadable catalogue is kept, not overwritten";
catFile:getenv[`HDB_DIR],"/ingestState/collections";
catBak:catFile,".e2e-bak";
junk:enlist "junk written by the doc-ingest e2e suite";
.t.check["the persisted catalogue file exists"; {not ()~key x}; hsym `$catFile];
system "cp ",catFile," ",catBak;
(hsym `$catFile) 0: junk;
hclose ih;
system .ra.core,"/scripts/restart.sh INGEST",envArg;
.t.check["INGEST back after the restart with the corrupt catalogue"; {x}; .t.waitFor[{`pong~(ih::hopen `$"::",string INGEST_PORT) (`.rag.ping;`)}; 60]];
.t.check["the catalogue is read-only for this run"; {1b~x}; ih ".ingest.catalogueReadOnly"];
.t.check["nothing was loaded (no collection listed)"; {0=count x}; ih (`.rag.listCollections;`)];
.t.check["createCollection still registers in memory"; {`hnsw~x}; ih (`.rag.createCollection; coll; dims; (); "hnsw"; "CS")];
.t.check["the corrupt file was NOT overwritten by that save"; {x~junk}; read0 hsym `$catFile];
.t.check["search still answers (the collection is served from memory)"; {uid in x`ids}; ih (`.rag.search;coll;q1;30;())];
system "mv ",catBak," ",catFile;
hclose ih;
system .ra.core,"/scripts/restart.sh INGEST",envArg;
.t.check["INGEST back after the catalogue was restored"; {x}; .t.waitFor[{`pong~(ih::hopen `$"::",string INGEST_PORT) (`.rag.ping;`)}; 60]];
.t.check["the restored catalogue loads and is writable again"; {x~(1b;0b)}; ((`$coll) in ih (`.rag.listCollections;`); ih ".ingest.catalogueReadOnly")];

// ── Phase 6: scaled fan-out ──────────────────────────────────────────────
if[SCALED;
    .t.section "Phase 6: refresh fan-out to the worker HDBs";
    .t.check["a worker HDB (via the router) serves today's ingested vectors"; {x}; .t.waitFor[{3<=.t.vecCount[]}; 30]];
    .t.check["searches through the router find the ingested chunk"; {(1b~x`success) and (string id1) in (x`result)`vectorID}; .t.call[`.api.searchVec; `vector`n!(q1; 3)]]];

.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string[.t.fail]," skip=",string .t.skip;
exit $[.t.fail>0; 1; 0];
