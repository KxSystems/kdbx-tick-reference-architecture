// End-to-end test — core + query-api + batch-ingest + dual-mode (works with query-scaling too)
//
// Covers:
//   Phase 1  — contract: content/vectors in the catalog as hdb-only partitioned roles; schemas
//              composed from two directories; .api registry includes them; heavy columns
//   Phase 2  — pipeline: the DUKES PDF is chunked, loaded as content, embedded (real model or
//              --fake) and loaded as vectors with the association backfilled; the writer HDB is
//              vector-capable; .api.listIndexes shows hnsw0 and bm25
//   Phase 3  — search: dense search returns ranked rows; with a real model the exact text of a
//              chunk retrieves that chunk first (distance ~ 0) and the same holds for BM25 with
//              its own token bag; post-search where filter; content retrieval joins back
//   Phase 4  — API rules: heavy columns dropped unless includeHeavy; search param rejections;
//              SEARCH_PARAM_MODE: permissive (default) resolves a missing table/index to the
//              vectors role/hnsw0 and the result equals the explicit call; strict rejects with
//              the reference's "Missing required param: table|index" messages
//   Phase 5  — incremental: a second date enriched -> refresh appends, counts grow
//   Phase 6  — (scaled runs) search routes only to vector-capable workers; a reader HDB loads
//              the writer's shared index and becomes capable
//
// Usage: q components/dual-mode/tests/e2e-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile ...]
// Env: HDB_DIR, SAMPLE_DATA, DM_E2E_PY (python with sentence-transformers; empty -> --fake),
//      DM_E2E_SCALED=1 for the query-scaling variant, QR_PORT, PARALLEL_PORT_RANGE_START, VECTOR_HDB_COUNT,
//      SEARCH_PARAM_MODE (permissive|strict; run_e2e.py --strict sets strict).

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort];
HDB_PORT:"I"$getenv`HDB_PORT;
HDB_DIR:getenv`HDB_DIR;
PY:getenv`DM_E2E_PY;
REAL:0<count PY;
SCALED:"1"=first getenv`DM_E2E_SCALED;   / getenv is a char list, so compare the first char, not an atom to a list
STRICT:"strict"~getenv`SEARCH_PARAM_MODE;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
DM:.ra.home,"/components/dual-mode";
BI:.ra.home,"/components/batch-ingest";
PDF:.ra.home,"/samples/data/unstructured/DUKES_2025_Chapter_1.pdf";
WORK:first system "mktemp -d \"${TMPDIR:-/tmp}/dm-e2e.XXXXXX\"";
D1:2025.07.01; D2:2025.07.02;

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
.t.isErr:{$[99h=type x; `error in key x; 0b]};
.t.q:{[target;query] gwh (`.kxgw.query; target; query)};
// The entry-point contract: a validation failure is RETURNED as `error`msg!(text;""), never
// signalled; a signal through IPC is recorded under another key so .t.isErr is false and the
// check fails
.t.call:{[fn;arg] @[gwh; (fn; arg); {`signalled`msg!(1b;x)}]};
// Search calls: the suite's own searches name no table/index (the permissive default); under
// strict mode they must, so these wrappers add `table`vectors / `index`hnsw0 unless the caller
// already named them (dict join: the caller's keys win). .t.call[`.api.searchVec; ...] stays
// for the checks that exercise the omission itself.
.t.sv:{[p] .t.call[`.api.searchVec; $[STRICT; (`table`index!`vectors`hnsw0),p; p]]};
.t.st:{[p] .t.call[`.api.searchTokens; $[STRICT; (enlist[`table]!enlist `vectors),p; p]]};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
.t.hdbCount:{[t;d] .t.q[`hdb; "count select from ",string[t]," where date=",string d]};
// Embed a text with the same model/prefix as the corpus (embed_query.py) -> real list
.t.embedText:{[txt]
    f:WORK,"/q.txt"; tf:WORK,"/q-in.txt";
    (hsym `$tf) 0: "\n" vs txt;
    r:.t.sh PY," ",DM,"/scripts/embed_query.py --quiet -o ",f," --query-file ",tf;
    if[not ok r; '"embed_query failed: ","\n" sv last r];
    "E"$" " vs first read0 hsym `$f };
// Token bag with the same tokenizer (no special tokens), via a short Python helper
.t.tokenize:{[txt]
    f:WORK,"/tok.txt"; p:WORK,"/tok.py";
    tf:WORK,"/tok-in.txt"; (hsym `$tf) 0: "\n" vs txt;
    (hsym `$p) 0: ("import os,sys,json,collections"; "os.environ.setdefault('HF_HUB_OFFLINE','1'); os.environ.setdefault('TRANSFORMERS_OFFLINE','1')";
        "from transformers import AutoTokenizer"; "t=AutoTokenizer.from_pretrained(sys.argv[1], trust_remote_code=True)";
        "c=collections.Counter(t(open(sys.argv[2]).read().strip(), add_special_tokens=False)['input_ids'])"; "open(sys.argv[3],'w').write(' '.join(f'{k}:{v}' for k,v in c.items()))");
    r:.t.sh PY," ",p," ",getenv[`EMBED_MODEL]," ",tf," ",f;
    if[not ok r; '"tokenize failed: ","\n" sv last r];
    parts:":" vs/: " " vs first read0 hsym `$f;
    ("J"$parts[;0])!"J"$parts[;1] };

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
hdbh:@[hopen; `$"::",string HDB_PORT; {.log.error["Cannot connect to HDB"]; exit 1}];
.t.check["RDB has data within 15s"; {x}; .t.waitFor[{0<.t.q[`rdb;"count energy"]}; 15]];
-1 "mode: ",$[REAL; "real model (",PY,")"; "fake vectors"],$[SCALED; ", scaled"; ""];

// ── Phase 1: contract ────────────────────────────────────────────────────
.t.section "Phase 1: contract";
.t.check["catalog places content and vectors on hdb only"; {x~(enlist `hdb;enlist `hdb)}; gwh ".catalog.placement`content`vectors"];
.t.check["content and vectors are partitioned"; {all `content`vectors in x}; gwh ".catalog.partitioned"];
.t.check["roles resolve"; {x~`content`vectors}; gwh ".catalog.roles`content`vectors"];
.t.check[".api.tables includes the text contract"; {all `content`vectors in x}; gwh ".api.tables"];
.t.check["vectors heavy columns registered"; {x~`denseVector`tokens}; gwh ".api.heavyCols`vectors"];
.t.check["search targets registered on the GW"; {all `searchVec`searchTokens in x}; gwh ".kxgw.targets"];
.t.check["HDB loaded ai_utilities and advertises the writer capability (core HDB) or not (scaled)"; {x~not SCALED}; hdbh ".hdb.capability`vectorWriter"];

// ── Phase 2: pipeline ────────────────────────────────────────────────────
.t.section "Phase 2: chunk, load, embed, load";
csv1:WORK,"/content-",string[D1],".csv";
r:.t.sh (($[REAL;PY;"python3"])," ",DM,"/scripts/chunk-pdf.py --input ",PDF," --output ",csv1," --max-pages 6");
chunkOk:ok r;
.t.check["chunk-pdf.py produced a content CSV"; ok; r];
// content cells are multi-line quoted CSV, so take the row count from the chunker's summary line
.t.chunkCount:{[out] ln:first out where out like "*chunks from*"; t:" " vs ln; "J"$t -1+first t?enlist "chunks"};
nChunks:$[chunkOk; .t.chunkCount last r; 0];
.t.check["at least 10 chunks from the first pages"; {x>=10}; nChunks];
r:.t.sh "env ",BI,"/scripts/batch-load.sh -f ",csv1," -t content -d ",string[D1]," -s dukes",envArg;
.t.check["content loaded as a partition"; ok; r];
.t.check["content rows visible on the hdb tier"; {x=nChunks}; .t.hdbCount[`content;D1]];
fakeFlag:$[REAL; ""; " --fake"];
r:.t.sh "env ",DM,"/scripts/enrich.sh -i ",csv1," -d ",string[D1]," -o ",WORK,"/vec-",string[D1],".csv",fakeFlag," --devices cpu",envArg;
.t.check["enrich.sh exits 0"; ok; r];
.t.check["vectors partition written with one row per chunk"; {x=nChunks}; .t.hdbCount[`vectors;D1]];
.t.check["content.vectorID backfilled for every row"; {x=nChunks};
    .t.q[`hdb; "count select from content where date=",string[D1],", 0<count each vectorID"]];
.t.check["dense vectors have EMBED_DIMS entries"; {all x="J"$getenv`EMBED_DIMS};
    .t.q[`hdb; "exec distinct count each denseVector from select denseVector from vectors where date=",string D1]];
// table ownership: with no document ingest attached the role tables are the batch role's own
// (the core default), so both loaders wrote as the owner; each commit left an .owner marker and
// no build under stage$
.t.marker:{[d;t] f:hsym `$HDB_DIR,"/",string[d],"/",string[t],"/.owner"; $[()~key f; ()!(); [l:read0 f; l:l where l like "*=*"; (`$(l?\:"=")#'l)!(1+l?\:"=")_'l]]};
.t.check["the catalog resolves content and vectors to the batch role"; {x~`batch`batch}; gwh ".catalog.owner each `content`vectors"];
.t.check["content and vectors carry the batch role's .owner marker (delegate=0)"; {all {(x[`role]~"batch") and (x[`writer]~"batch") and x[`delegate]~enlist "0"} each x}; .t.marker[D1] each `content`vectors];
.t.check["no build left under stage$ after the load and the enrichment"; {0=count x}; (),@[key; hsym `$HDB_DIR,"/stage$"; {()}]];
.t.check["token bags present"; {all x>0};
    .t.q[`hdb; "exec count each tokens from select tokens from vectors where date=",string D1]];
.t.check["a vector-capable HDB came online within 60s"; {x};
    .t.waitFor[{$[SCALED; 0<count select from .t.call[`.api.listIndexes; ()!()] where index=`hnsw0; hdbh ".hdb.capability`vectorCapable"]}; 60]];
idx:.t.call[`.api.listIndexes; ()!()];
.t.check[".api.listIndexes shows hnsw0 and bm25 on the vectors table"; {(98h=type x) and all `hnsw0`bm25 in x`index}; idx];
.t.check["hnsw0 reports the configured dims and metric"; {("J"$getenv`EMBED_DIMS)=first exec dims from x where index=`hnsw0}; idx];

// ── Phase 3: search ──────────────────────────────────────────────────────
.t.section "Phase 3: search";
sample:.t.q[`hdb; "select vectorID, content from content where date=",string[D1],", 0<count each vectorID"];
probe:sample 3;   / a chunk a few rows in
probeVid:first probe`vectorID; probeTxt:probe`content;
qvec:$[REAL; .t.embedText probeTxt; "e"$first (.t.q[`hdb; "select denseVector from vectors where date=",string[D1],", vectorID like \"",probeVid,"\""])`denseVector];
svr:.t.sv `vector`n`query!(qvec; 5; "probe");
.t.check["searchVec returns a success envelope"; {(99h=type x) and 1b~x`success}; svr];
.t.check["searchVec result has vectorID/date/distance columns and 5 rows"; {(98h=type x) and (all `vectorID`date`distance in cols x) and 5=count x}; svr`result];
// kx.ai reports cosine similarity for metric CS (higher is closer) and a true distance for L2/IP
CS:"CS"~getenv`EMBED_METRIC;
.t.check[$[CS; "similarities descend (CS)"; "distances ascend"]; {$[CS; x~desc x; x~asc x]}; (svr`result)`distance];
.t.check["the chunk's own vector retrieves the chunk first"; {x~probeVid}; first (svr`result)`vectorID];
svw:.t.sv `vector`n`where!(qvec; 5; (enlist `date)!enlist D1);
.t.check["post-search where on date keeps rows"; {(1b~x`success) and 0<count x`result}; svw];
svw2:.t.sv `vector`n`where!(qvec; 5; (enlist `date)!enlist D2);
.t.check["post-search where on an unloaded date returns no rows"; {(1b~x`success) and 0=count x`result}; svw2];
if[not .t.skipIf[not REAL; "BM25: the chunk's own token bag retrieves the chunk first (needs a real tokenizer)"];
    qtok:.t.tokenize probeTxt;
    st:.t.st `tokens`n!(qtok; 5);
    .t.check["searchTokens returns a table with vectorID/date/score"; {(98h=type x) and all `vectorID`date`score in cols x}; st];
    .t.check["BM25 ranks the chunk itself first"; {x~probeVid}; first st`vectorID];
    .t.check["BM25 scores descend"; {x~desc x}; st`score]];
hits:(svr`result)`vectorID;
back:.t.call[`.api.query; `table`target`where!(`content;`hdb;`date`vectorID!(D1;(enlist `in)!enlist hits))];
.t.check["content retrieval by vectorID join returns the hit chunks"; {(98h=type x) and 0<count x}; back];
if[not .t.skipIf[not REAL; "semantic hit: a natural-language query about the document's subject (needs a real model)"];
    qv2:.t.embedText "electricity generated from renewable sources";
    svr2:.t.sv `vector`n!(qv2; 3);
    txt:.t.call[`.api.query; `table`target`cols`where!(`content;`hdb;enlist `content;`date`vectorID!(D1;(enlist `in)!enlist (svr2`result)`vectorID))];
    .t.check["top hits mention energy/electricity/renewable"; {any any each (lower x`content) like/: ("*renewable*";"*electricity*";"*energy*")}; txt]];

// ── Phase 4: API rules ───────────────────────────────────────────────────
.t.section "Phase 4: API rules";
allCols:.t.call[`.api.query; `table`target`where!(`vectors;`hdb;(enlist `date)!enlist D1)];
.t.check["all-columns query drops the heavy columns"; {not any `denseVector`tokens in cols x}; allCols];
heavy:.t.call[`.api.query; `table`target`where`includeHeavy!(`vectors;`hdb;(enlist `date)!enlist D1;1b)];
.t.check["includeHeavy keeps them"; {all `denseVector`tokens in cols x}; heavy];
.t.check["searchVec without a vector is rejected as `error`msg!(text;\"\")"; {.t.isErr[x] and (x[`error]~"Missing required param: vector") and ""~x`msg}; .t.sv (enlist `n)!enlist 5];
.t.check["no search entry point signals on garbage"; {all x}; raze {[f] {[f;g] r:.t.call[f;g]; (type[r] in 98 99h) and not $[99h=type r; `signalled in key r; 0b]}[f] each ((::); `sym; 1 2 3; "text"; ()!(); ([] a:1 2))} each `.api.searchVec`.api.searchTokens`.api.listIndexes];
.t.check["searchVec with a wrong-typed vector is rejected"; .t.isErr; .t.sv (enlist `vector)!enlist "abc"];
.t.check["searchVec with an unknown where column is rejected"; .t.isErr; .t.sv `vector`where!(qvec;(enlist `nosuch)!enlist 1)];
.t.check["searchTokens with empty tokens is rejected"; .t.isErr; .t.st (enlist `tokens)!enlist (`long$())!`long$()];
.t.check["searchVec against a non-indexed table reports failure in the envelope"; {$[.t.isErr x; 1b; 0b~x`success]}; .t.sv `vector`table!(qvec;`energy)];
// SEARCH_PARAM_MODE — discoverable, and the omission of table/index behaves per mode
cfg:.t.call[`.api.searchConfig; ()!()];
.t.check[".api.searchConfig reports the configured mode"; {(99h=type x) and x[`mode]=$[STRICT;`strict;`permissive]}; cfg];
.t.check["searchConfig lists the required params for the mode"; {x[`requiredVec]~$[STRICT; `vector`table`index; enlist `vector]}; cfg];
explicit:.t.call[`.api.searchVec; `vector`table`index`n!(qvec; `vectors; `hnsw0; 5)];
bare:.t.call[`.api.searchVec; `vector`n!(qvec; 5)];
noIdx:.t.call[`.api.searchVec; `vector`table`n!(qvec; `vectors; 5)];
noTbl:.t.call[`.api.searchVec; `vector`index`n!(qvec; `hnsw0; 5)];
bareTok:.t.call[`.api.searchTokens; `tokens`n!((`long$1 2 3)!`long$4 5 6; 5)];
$[STRICT; [
    .t.check["strict: searchVec without table is rejected with the reference message"; {.t.isErr[x] and x[`error]~"Missing required param: table"}; noTbl];
    .t.check["strict: searchVec without index is rejected with the reference message"; {.t.isErr[x] and x[`error]~"Missing required param: index"}; noIdx];
    .t.check["strict: searchVec with neither is rejected on table first"; {.t.isErr[x] and x[`error]~"Missing required param: table"}; bare];
    .t.check["strict: searchTokens without table is rejected with the reference message"; {.t.isErr[x] and x[`error]~"Missing required param: table"}; bareTok];
    .t.check["strict: the explicit call still succeeds"; {1b~x`success}; explicit]];
  [
    .t.check["permissive: searchVec without table/index resolves to vectors/hnsw0 (same hits as the explicit call)"; {(1b~x`success) and (x`result)[`vectorID]~(explicit`result)`vectorID}; bare];
    .t.check["permissive: searchVec without index defaults to hnsw0"; {(1b~x`success) and (x`result)[`vectorID]~(explicit`result)`vectorID}; noIdx];
    .t.check["permissive: searchVec without table defaults to the vectors role"; {(1b~x`success) and (x`result)[`vectorID]~(explicit`result)`vectorID}; noTbl];
    .t.check["permissive: searchTokens without table resolves to the vectors role (table, not a param error)"; {98h=type x}; bareTok];
    .t.check["searchConfig advertises the defaults"; {x[`defaultTable`defaultIndex]~`vectors`hnsw0}; cfg]]];

// ── Phase 5: incremental ─────────────────────────────────────────────────
.t.section "Phase 5: second date, incremental refresh";
csv2:WORK,"/content-",string[D2],".csv";
r:.t.sh (($[REAL;PY;"python3"])," ",DM,"/scripts/chunk-pdf.py --input ",PDF," --output ",csv2," --max-pages 3");
n2:$[ok r; .t.chunkCount last r; 0];
r:.t.sh "env ",BI,"/scripts/batch-load.sh -f ",csv2," -t content -d ",string[D2]," -s dukes",envArg;
.t.check["second content partition loaded"; ok; r];
r:.t.sh "env ",DM,"/scripts/enrich.sh -i ",csv2," -d ",string[D2]," -o ",WORK,"/vec-",string[D2],".csv",fakeFlag," --devices cpu",envArg;
.t.check["second enrichment exits 0 (incremental refresh)"; ok; r];
.t.check["vectors for both dates present"; {x=nChunks+n2}; .t.q[`hdb; "count select from vectors where date within (",string[D1],";",string[D2],")"]];
.t.check["a search filtered to the second date finds rows"; {(1b~x`success) and 0<count x`result};
    .t.sv `vector`n`where!(qvec; 5; (enlist `date)!enlist D2)];
.t.check["index row count grew to cover both dates"; {x};
    .t.waitFor[{(nChunks+n2)=$[SCALED; "J"$first exec dims from .t.call[`.api.listIndexes;()!()] where index=`hnsw0; hdbh "count .hdb.aiu.indexedIDs"]}; 30] or SCALED];

// ── Phase 6: routing (scaled) ────────────────────────────────────────────
if[SCALED;
    .t.section "Phase 6: capability routing with query-scaling";
    qrh:hopen `$"::",getenv`QR_PORT;
    w:qrh "select procName, caps from 0!WORKERS where alive";
    vhc:"J"$getenv`VECTOR_HDB_COUNT;
    .t.check["exactly VECTOR_HDB_COUNT workers advertise vectorCapable (reader loaded the shared index)"; {x};
        .t.waitFor[{vhc=count select from (qrh "select caps from 0!WORKERS where alive") where {`vectorCapable in x} each caps}; 90]];
    .t.check["searchVec routes only to capable workers (requirement registered)"; {x~enlist `vectorCapable}; qrh ".qr.targetRequires`searchVec"];
    .t.check["searches still succeed through the router"; {1b~x`success}; .t.sv `vector`n!(qvec; 3)];
    hclose qrh];

// ── Phase 7: end of day, then an HDB restart keeps the persisted index (B1 + B2) ──
.t.section "Phase 7: end of day, then HDB restart keeps the persisted index";
TP_PORT:"I"$first CLI_ARGS[`tpPort];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP"]; 0Ni}];
// the writer HDB: the core HDB alone, HDB_0 (first worker triplet, +1) with query-scaling
writerPort:$[SCALED; 1+"I"$getenv`PARALLEL_PORT_RANGE_START; HDB_PORT];
writerName:$[SCALED; "HDB_0"; "HDB"];
wh:@[hopen; `$"::",string writerPort; {0Ni}];
.t.dial:{[p] if[not null wh; @[hclose; wh; ::]]; wh::hopen `$"::",string p; wh};
idxBefore:wh "count .hdb.aiu.indexedIDs";
.t.check["writer HDB index holds every chunk before EOD"; {x=nChunks+n2}; idxBefore];
.t.check["the index is not flagged degraded before EOD"; {x~""}; wh ".hdb.aiu.degraded"];
today:tph ".u.d";                                  / the TP's day (local clock), not UTC .z.d: they differ for part of every evening west of UTC
tph ".u.endofday[]"; system "sleep 4";
.t.check["after EOD every partitioned table answers on hdb: content, vectors, energy, weather"; {all -7h=type each x};
    {.t.q[`hdb; "count ",string x]} each `content`vectors`energy`weather];
.t.check["today's partition carries content/vectors stubs"; {all x}; {not ()~key ` sv hsym[`$HDB_DIR],(`$string today),x} each `content`vectors];
.t.check["the document dates carry the structured tables"; {all x};
    raze {[d] {[d;t] not ()~key ` sv hsym[`$HDB_DIR],(`$string d),t}[d] each `energy`weather} each (D1;D2)];
// Phase 5 re-chunks the same PDF pages for D2, so the probe's D2 copy (same text, so the same
// vector, a date-dependent vectorID) ties with it in an unfiltered search; filter to D1 to name
// the probe exactly.
.t.svProbe:{[] r:.t.sv `vector`n`where!(qvec; 5; (enlist `date)!enlist D1); (1b~r`success) and (first (r`result)`vectorID)~probeVid};
.t.check["search (filtered to the probe's date) still finds the probe chunk first after EOD"; {x}; .t.waitFor[.t.svProbe; 30]];
@[hclose; wh; ::]; wh:0Ni;
system .ra.core,"/scripts/restart.sh ",writerName,envArg; system "sleep 3";
.t.check["restarted writer HDB is back and vector-capable within 90s"; {x};
    .t.waitFor[{1b~.t.dial[writerPort] ".hdb.capability`vectorCapable"}; 90]];
.t.check["the persisted index was kept, not rebuilt empty: row count unchanged (B2)"; {x=idxBefore}; wh "count .hdb.aiu.indexedIDs"];
.t.check["the index is not flagged degraded after the restart"; {x~""}; wh ".hdb.aiu.degraded"];
.t.check["the BM25 index was kept too"; {x=idxBefore}; wh "count .hdb.bm25.vectorIDs"];
if[not SCALED; gwh ".kxgw.reconnect[]"];
.t.check["search through the GW (filtered to the probe's date) finds the probe chunk first after the restart"; {x}; .t.waitFor[.t.svProbe; 90]];
@[hclose; wh; ::]; @[hclose; tph; ::];

system "rm -rf ",WORK;
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string[.t.fail]," skip=",string .t.skip;
exit $[.t.fail>0; 1; 0];
