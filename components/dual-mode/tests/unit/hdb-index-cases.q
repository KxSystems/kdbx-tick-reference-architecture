// components/dual-mode/tests/unit/hdb-index-cases.q — the assertions of hdb-index-test.q
// (loaded only when kx.ai is installed). Not a suite on its own: no -test.q suffix.
//
// The whole of src/hdb-ext.q is loaded three times over an in-memory `vectors` table (the
// catalog role) with the HDB process's load-time surface stubbed: the catalog role, the core's
// capability registry and afterLoad hooks (real definitions from core/src/hdb.q), the timer
// and metrics registries, kx.log, CLI_ARGS and the EMBED_* env. ai_utilities.q is the real
// vendored library, rooted at <scratch>/aiu/HDB_UT exactly as the extension derives it from
// -hdbDir / -procName. Nothing opens a port; every file lands under .ut.tmpdir[].
// Every log line is kept as ONE full string: a kx.log (fmt;args) list is rendered as the format
// text followed by its arguments. Two traps this sidesteps: `.Q.s1` (what .ut.like would apply
// to a list) truncates at the child's 80-column console, so a glob on the tail of a long message
// never matches; and `LOGS,:enlist x` appends a later string as a one-element ITEM once a list
// has been logged (q's in-place `,:`), so plain strings arrive wrapped.
LOGS:();
LOG:{[x] LOGS::LOGS,enlist $[10h=type x; x; " " sv {$[10h=type x; x; -11h=type x; string x; .Q.s1 x]} each x]};
.log.info:LOG; .log.warn:LOG; .log.error:LOG; .log.fatal:LOG;
.ra.fatal:{[m] 'm};
logged:{[pat] any .ut.like[;pat] each LOGS};                 / a log line (string or (fmt;args) list) matching the glob
.ut.loadDefs["core/src/hdb.q"; `.hdb.capabilities`.hdb.capability`.hdb.capabilityFlags`.hdb.indexList`.hdb.hooks.afterLoad];
.metrics.collectors:()!();
.metrics.g:{[nm;hlp;v] enlist (nm;v)};                     / one (name;value) row per gauge
GAUGES:{[] t:.metrics.collectors[`hdbIndex][]; (t[;0])!t[;1]};   / the hdbIndex collector's gauges as name!value
.timer.funcs:()!();
.catalog.roles:(enlist `vectors)!enlist `vectors;
tmp:.ut.tmpdir[];
system"mkdir -p ",tmp,"/hdb";
AIUROOT:tmp,"/aiu/HDB_UT";                                  / dirname(hdbDir)/aiu/<procName>
hdbext:.ut.home,"/components/dual-mode/src/hdb-ext.q";
setenv[`AIU_LIB; .ut.home,"/components/dual-mode/utils/ai_utilities.q"];
setenv[`EMBED_DIMS; enlist "3"]; setenv[`EMBED_METRIC; "CS"];
setenv[`EMBED_HNSW_M; ""]; setenv[`EMBED_HNSW_EFC; ""]; setenv[`EMBED_HNSW_EFSEARCH; ""];
// The corpus: three unit vectors along the axes (cosine distance 0 to the matching query),
// token bags of equal length so BM25 orders by term frequency alone
D:2026.11.17;
// (a partitioned role table carries the virtual `date column, so the in-memory stand-in has it too)
corpus:([] date:3#D; time:3#0D09:00; sym:3#`embed; vectorID:("a";"b";"c"); denseVector:(1 0 0e; 0 1 0e; 0 0 1e);
    denseModel:3#`m; tokens:(1 2!1 1; 2 3!1 1; 4 5!1 1); tokenModel:3#`m);
vectors:corpus;
// .hdb.search / .hdb.searchTokens helpers
S:{[p] .hdb.search p};
V:{[v] S (enlist `vector)!enlist v};
T:{[d] .hdb.searchTokens (enlist `tokens)!enlist d};
ids:{[r] (r`result)`vectorID};

// ═══ 1. A data-only HDB (no -buildIndex): loads, advertises nothing ══════════════════════
CLI_ARGS:`hdbDir`procName!(enlist tmp,"/hdb"; enlist "HDB_UT");
system"l ",hdbext;
.ut.feature "data-only HDB (BUILD_INDEX off)";
.ut.match["the vectors role is resolved from the catalog"; {.dm.vectors}; `vectors];
.ut.match["neither flag set"; {(BUILD_INDEX; VECTOR_WRITER)}; 00b];
.ut.match["the three capabilities are registered and all false"; {.hdb.capabilityFlags[]}; `vectorCapable`vectorWriter`vectorIndexDegraded!000b];
.ut.false["ai_utilities is not loaded"; {`aiu in key `}];
.ut.match["no index block: .hdb.aiu holds only the policy functions, no .hdb.bm25"; {(`indexVectors in key `.hdb.aiu; `bm25 in key `.hdb)}; 00b];
.ut.match["indexList is the empty six-column table"; {.hdb.indexList[]}; ([] table:`$(); index:`$(); kind:`$(); column:`$(); dims:`long$(); metric:`$())];
.ut.match["no afterLoad hook, no reader retry timer"; {(`dualModeIndex in key .hdb.hooks.afterLoad; `aiuReaderRetry in key .timer.funcs)}; 00b];
// V1 (fixed, reports/2026-11-17-coverage-defects-fix.md): the capability is checked BEFORE the
// backend is resolved, so a data-only HDB (ai_utilities never loaded) answers the documented
// envelope instead of signalling '.aiu.search
.ut.match[".hdb.search answers the no-index envelope on a data-only HDB"; {V 1 0 0e}; `success`result`error!(0b; (); "No vector index resident on this HDB")];
.ut.match["...with every optional param given"; {S `vector`n`where`n_overfetch`includeVector`includeDuplicates`searchParams!(1 0 0e; 2; enlist (>;`distance;0.5e); 3; 1b; 1b; (enlist `efSearch)!enlist 8)}; `success`result`error!(0b; (); "No vector index resident on this HDB")];
.ut.match["...after the missing-vector check"; {S (enlist `n)!enlist 1}; `success`result`error!(0b; (); "Missing required param: vector")];
.ut.match["a registered backend is still served on a data-only HDB (the gpu seam does not need .aiu)"; {.hdb.searchBackends[`fake]:{[ps] `success`result`error!(1b; ([] vectorID:enlist "z"; date:enlist D; distance:enlist 0.5e); "")}; r:V 1 0 0e; r2:S `vector`index!(1 0 0e; `fake); .hdb.searchBackends:(`symbol$())!(); (r`error; r2`success; (r2`result)`vectorID)}; ("No vector index resident on this HDB"; 1b; enlist "z")];
.ut.err[".hdb.searchTokens has no BM25 index to call"; {T (enlist 1)!enlist 1}; ".hdb.bm25.search"];
.ut.match["the metrics collector: build 0, writer 0, capable 0, degraded 0, index size null"; {GAUGES[]}; `hdb_vector_capable`hdb_build_index`hdb_vector_writer`hdb_index_vectors`hdb_vector_index_degraded!(0b; 0b; 0b; 0N; 0b)];
.ut.match["status before any index: not ready, healthy, null count, not writer"; {.hdb.aiu.status[]}; `ready`degraded`indexed`writer!(0b; ""; 0N; 0b)];

// ═══ 2. The vector WRITER: build, persist, search ════════════════════════════════════════
.ut.feature "writer load (-buildIndex 1 -vectorWriter 1): AIUROOT and settings";
CLI_ARGS:`buildIndex`vectorWriter`hdbDir`procName!(enlist "1"; enlist "1"; enlist tmp,"/hdb/"; enlist "HDB_UT");   / trailing slash on purpose
LOGS:();
system"l ",hdbext;
REC:.aiu.i.recover; LT:.aiu.loadTable; INS:.aiu.insertData;   / the real AIU paths, restored after every stubbed decision
.ut.match["both flags set"; {(BUILD_INDEX; VECTOR_WRITER)}; 11b];
.ut.match["a trailing slash on -hdbDir is normalised before the split"; {.hdb.i.hdbDirNorm each ("/x/app/hdb/"; "/x/app/hdb"; "/x/app/hdb//"; "/")}; ("/x/app/hdb"; "/x/app/hdb"; "/x/app/hdb"; "/")];
.ut.match["AIUROOT is a sibling of the HDB dir: <parent>/aiu/<procName> (never inside the partitioned root)"; {.aiu.AIUROOT}; hsym `$AIUROOT];
.ut.match["ai_utilities loaded and its process lock taken for this pid"; {(`VERSION in key `.aiu; (get hsym `$AIUROOT,"/.lock")`pid)}; (1b; .z.i)];
.ut.match["EMBED_DIMS / EMBED_METRIC read"; {(.hdb.aiu.dims; .hdb.aiu.metric)}; (3; `CS)];
.ut.match["HNSW tunables default M=32 efC=64 efSearch unset"; {(.hdb.aiu.M; .hdb.aiu.efC; .hdb.aiu.efS)}; (32; 64; 0N)];
.ut.match["envJ: an empty env is the default, a set one is parsed"; {setenv[`UT_X; enlist "7"]; r:(.hdb.aiu.i.envJ[`UT_X; 1]; .hdb.aiu.i.envJ[`UT_NOPE; 1]); setenv[`UT_X; ""]; r}; 7 1];
.ut.match["the AIU schema: vectorID (C), date, vector (E)"; {.hdb.aiu.schema[;`name`type]}; ((`vectorID;`C); (`date;`d); (`vector;`E))];
.ut.match["the hnsw0 index definition carries the configured dims, M, efC and metric"; {d:first .hdb.aiu.idxDef; (d`name; d`column; d`type; d[`params]`dims`M`efConstruction`metric)}; (`hnsw0; `vector; `hnsw; (3; 32; 64; `CS))];
.ut.match["BM25 k and b are reals"; {(.hdb.bm25.k; .hdb.bm25.b)}; (1.25e; 0.75e)];
// (the latent `and`: `(98h=type got) and `vectorID in cols got` evaluated `cols` on a non-table image and signalled)
.ut.match["imageIDs: a table with the column gives its ids; a table without it, ::, (), an atom or a string give () without signalling"; {.hdb.aiu.i.imageIDs each (([] vectorID:("a";"b"); date:2#D); ([] x:1 2); (::); (); 42; "corrupt")}; (("a";"b"); (); (); (); (); ())];

.ut.feature "first build: no persisted index -> rebuild, persist, ready";
.ut.true["loadOrBuild logged the decision and the build"; {logged["Vectors index: no persisted index on disk; rebuilding"] and logged["*Built vectors index: %d rows dims=%d metric=%s*"]}];
.ut.match["ready, healthy, the three ids indexed"; {(.hdb.aiu.ready; .hdb.aiu.degraded; asc .hdb.aiu.indexedIDs)}; (1b; ""; asc ("a";"b";"c"))];
.ut.match["capabilities: capable, writer, not degraded"; {.hdb.capabilityFlags[]}; `vectorCapable`vectorWriter`vectorIndexDegraded!110b];
.ut.match["status"; {.hdb.aiu.status[]}; `ready`degraded`indexed`writer!(1b; ""; 3; 1b)];
.ut.true["the dense index is persisted under AIUROOT/default/vectors (aiumeta + the hnsw graph object)"; {fs:key hsym `$AIUROOT,"/default/vectors"; (`aiumeta in fs) and any (string fs) like "aiuidx_hnsw0*"}];
.ut.true["the BM25 index is persisted as ONE file AIUROOT/default/bm25 (no anymap sidecars, no .tmp)"; {fs:string key hsym `$AIUROOT,"/default"; ("bm25" in fs) and not any fs like "bm25.*"}];
.ut.match["the BM25 build covered the three token bags"; {(.hdb.bm25.vectorIDs; .hdb.bm25.dates)}; (("a";"b";"c"); 3#D)];
.ut.match["indexList: hnsw0 over vector (dims 3, CS) and bm25 over tokens"; {.hdb.indexList[]}; ([] table:`vectors`vectors; index:`hnsw0`bm25; kind:`hnsw`bm25; column:`vector`tokens; dims:3 0N; metric:`CS`bm25)];
.ut.match["afterLoad hook registered; a writer has no reader retry timer"; {(`dualModeIndex in key .hdb.hooks.afterLoad; `aiuReaderRetry in key .timer.funcs)}; 10b];
.ut.match["metrics: build 1, writer 1, capable 1, 3 vectors, not degraded"; {GAUGES[]}; `hdb_vector_capable`hdb_build_index`hdb_vector_writer`hdb_index_vectors`hdb_vector_index_degraded!(1b; 1b; 1b; 3; 0b)];

.ut.feature ".hdb.search (dense) result shape";
r:V 1 0 0e;
.ut.match["the .aiu envelope: success, no error"; {(r`success; r`error)}; (1b; "")];
.ut.match["result columns: vectorID, date, distance (no vector, no posting lists)"; {cols r`result}; `vectorID`date`distance];
.ut.match["the nearest row first; every row returned when n exceeds the corpus"; {(first ids r; count r`result)}; ("a"; 3)];
.ut.type["distances are reals"; {(r`result)`distance}; 8h];
// kx.ai reports the CS metric as cosine SIMILARITY (1 = identical) and ranks descending: for CS,
// a larger `distance` is closer (the same convention the BM25 score follows)
.ut.true["CS: ranked by cosine similarity descending; the matching axis scores ~1, the orthogonal ones 0"; {d:(r`result)`distance; (d~desc d) and (1e-5>abs 1-first d) and all 1e-5>abs 1_d}];
.ut.match["the date column carries the corpus dates"; {distinct (r`result)`date}; enlist D];
.ut.match["n limits the rows"; {count ids S `vector`n!(0 1 0e; 1)}; 1];
.ut.match["n=1 picks the nearest"; {ids S `vector`n!(0 1 0e; 1)}; enlist "b"];
.ut.match["a float query is coerced to real"; {first ids V 0 0 1f}; "c"];
.ut.match["includeVector keeps the vector column"; {cols (S `vector`includeVector!(1 0 0e; 1b))`result}; `vectorID`date`vector`distance];
.ut.match["a post-search where (parse-tree triples) filters, overfetching n*n_overfetch first"; {ids S `vector`n`where!(1 0 0e; 2; enlist (>;`distance;0.5e))}; enlist "a"];
.ut.match["where on vectorID"; {ids S `vector`where!(1 0 0e; enlist (~\:;`vectorID;"c"))}; enlist "c"];
.ut.match["a where that matches nothing: success with an empty result"; {r:S `vector`where!(1 0 0e; enlist (>;`distance;2e)); (r`success; count r`result)}; (1b; 0)];
.ut.match["an explicit table/index/database are passed through"; {first ids S `vector`table`index`database!(0 1 0e; `vectors; `hnsw0; `default)}; "b"];
.ut.match["an unknown index: the .aiu error envelope, not a signal"; {r:S `vector`index!(1 0 0e; `nope); (r`success; r`result; .ut.like[r`error; "*index not found: nope*"])}; (0b; (); 1b)];
.ut.match["an unknown table: the .aiu error envelope"; {r:S `vector`table!(1 0 0e; `other); (r`success; r`error)}; (0b; "Table name is not found")];
.ut.match["a query of the wrong width: the .aiu error envelope"; {r:V 1 0e; (r`success; 0<count r`error)}; (0b; 1b)];
.ut.match["missing vector"; {S (enlist `n)!enlist 3}; `success`result`error!(0b; (); "Missing required param: vector")];
.ut.match["capability withdrawn -> the no-index envelope even with the index resident"; {.hdb.aiu.ready:0b; r:V 1 0 0e; .hdb.aiu.ready:1b; r`error}; "No vector index resident on this HDB"];

.ut.feature ".hdb.search through a registered backend (.hdb.searchBackends, the gpu seam)";
BE:(); fakeRow:([] vectorID:enlist "z"; date:enlist D; vector:enlist 1 1 1e; vectorIDs:enlist ("z";"z2"); dates:enlist (D;D));
fakeRow:fakeRow,'flip (enlist `$"__distance")!enlist enlist 0.25e;   / the .aiu distance column (not a q identifier: built functionally)
.hdb.searchBackends[`fake]:{[ps] BE::ps; `success`result`error!(1b; fakeRow; "")};
rb:S `vector`index`n`searchParams!(1 0 0e; `fake; 5; (enlist `itopk)!enlist 64);
.ut.match["the backend receives the .aiu-shaped request: database, table, vectors (index!enlist real vector), n, searchParams"; {(BE`database; BE`table; BE`vectors; BE`n; BE`searchParams)}; (`default; `vectors; (enlist `fake)!enlist enlist 1 0 0e; 5; (enlist `itopk)!enlist 64)];
.ut.match["__distance is renamed distance; vector and the posting lists are dropped by default"; {cols rb`result}; `vectorID`date`distance];
.ut.match["includeDuplicates keeps the vectorIDs/dates posting lists (the backend's column order)"; {cols (S `vector`index`includeDuplicates!(1 0 0e; `fake; 1b))`result}; `vectorID`date`vectorIDs`dates`distance];
.ut.match["a backend is served even while the dense capability is withdrawn"; {.hdb.aiu.ready:0b; r:S `vector`index!(1 0 0e; `fake); .hdb.aiu.ready:1b; r`success}; 1b];
.ut.match["a backend that signals -> error envelope with the text"; {.hdb.searchBackends[`boom]:{[ps] '"gpu gone"}; r:S `vector`index!(1 0 0e; `boom); (r`success; r`error)}; (0b; "gpu gone")];
.ut.match["a backend that returns no envelope"; {.hdb.searchBackends[`junk]:{[ps] 42}; (S `vector`index!(1 0 0e; `junk))`error}; "search backend returned no envelope"];
.ut.match["a backend whose success envelope carries no table: the error envelope, not a signal from cols"; {.hdb.searchBackends[`junk2]:{[ps] `success`result`error!(1b; 42; "")}; r:S `vector`index!(1 0 0e; `junk2); (r`success; r`result; r`error)}; (0b; (); "search backend returned no result table")];
.ut.match["a backend's own failure envelope is passed through"; {.hdb.searchBackends[`no]:{[ps] `success`result`error!(0b; (); "nope")}; (S `vector`index!(1 0 0e; `no))`error}; "nope"];
.hdb.searchBackends:(`symbol$())!();

.ut.feature ".hdb.searchTokens / .hdb.bm25.search (lexical) result shape and ordering";
rt:T 2 3!1 1;
.ut.type["a table"; {rt}; 98h];
.ut.match["columns vectorID, date, score"; {cols rt}; `vectorID`date`score];
.ut.match["score descending: b (both tokens) before a (one token) before c (none)"; {rt`vectorID}; ("b";"a";"c")];
.ut.true["scores strictly ordered; a document with no query token scores 0"; {s:rt`score; (s~desc s) and (s[0]>s 1) and (s[1]>0) and 0=s 2}];
.ut.match["n limits the rows"; {count T[2 3!1 1]}; 3];
.ut.match["n=1 -> the best match"; {(.hdb.searchTokens `tokens`n!(2 3!1 1; 1))`vectorID}; enlist "b"];
.ut.match["a where (parse-tree triples) drops the zero-score rows; overfetch n*n_overfetch first"; {(.hdb.searchTokens `tokens`n`where!(2 3!1 1; 5; enlist (>;`score;0)))`vectorID}; ("b";"a")];
.ut.match["where + n=1 still returns the best"; {(.hdb.searchTokens `tokens`n`where!(1 2!1 1; 1; enlist (>;`score;0)))`vectorID}; enlist "a"];
.ut.true["plain BM25: the query's own term count does not weight the score"; {s1:(T (enlist 4)!enlist 1)`score; s2:(T (enlist 4)!enlist 3)`score; (0<first s1) and (first s1)=first s2}];
.ut.match["a token outside the vocabulary scores every document 0, in index order"; {rt:T (enlist 99)!enlist 1; (rt`vectorID; rt`score)}; (("a";"b";"c"); 0 0 0e)];
.ut.err["tokens missing"; {.hdb.searchTokens (enlist `n)!enlist 1}; "Missing required param: tokens"];
.ut.err["tokens not a dict"; {T 1 2}; "qTokens must be a dict*"];
.ut.err["empty tokens"; {T (`long$())!`long$()}; "qTokens cannot be empty"];
.ut.err["n < 1"; {.hdb.searchTokens `tokens`n!(1 2!1 1; 0)}; "n must be >= 1"];
.ut.match["no BM25 index resident: the signal text"; {idx:.hdb.bm25.idx; delete idx from `.hdb.bm25; r:@[T; 1 2!1 1; {x}]; .hdb.bm25.idx:idx; r}; "BM25 index not built (no tokens data yet, or BUILD_INDEX disabled)"];

// ═══ 3. Persist and reload: a simulated process restart of the writer ═══════════════════
.ut.feature "BM25 persist / load";
bm25f:hsym `$AIUROOT,"/default/bm25";
.ut.match["the persisted tuple is (idx; vectorIDs; dates) serialised with -8!"; {v:-9!get bm25f; (count v; v 1; v 2)}; (3; ("a";"b";"c"); 3#D)];
.ut.match["load restores the resident index from the file"; {delete idx from `.hdb.bm25; .hdb.bm25.vectorIDs:(); r:.hdb.bm25.load[]; (r; `idx in key `.hdb.bm25; .hdb.bm25.vectorIDs; (T 2 3!1 1)`vectorID)}; (1b; 1b; ("a";"b";"c"); ("b";"a";"c"))];
.ut.match["no file: load returns 0b, logs, leaves the resident index alone"; {system"mv ",(1_string bm25f)," ",(1_string bm25f),".aside"; LOGS::(); r:.hdb.bm25.load[]; system"mv ",(1_string bm25f),".aside ",1_string bm25f; (r; logged "No persisted BM25 index found"; .hdb.bm25.vectorIDs)}; (0b; 1b; ("a";"b";"c"))];
.ut.match["a corrupt file: load returns 0b with a warning, resident index untouched"; {system"cp ",(1_string bm25f)," ",(1_string bm25f),".good"; bm25f 1: 0x0102030405; LOGS::(); r:.hdb.bm25.load[]; system"mv ",(1_string bm25f),".good ",1_string bm25f; (r; logged "BM25 load failed: *"; .hdb.bm25.vectorIDs)}; (0b; 1b; ("a";"b";"c"))];
.ut.match["a file holding the wrong shape: 0b"; {system"cp ",(1_string bm25f)," ",(1_string bm25f),".good"; bm25f set -8!(1;2); r:.hdb.bm25.load[]; system"mv ",(1_string bm25f),".good ",1_string bm25f; r}; 0b];
.ut.match["persist with no resident index is a no-op"; {idx:.hdb.bm25.idx; delete idx from `.hdb.bm25; r:.hdb.bm25.persist[]; .hdb.bm25.idx:idx; r}; ()];
.ut.true["persist writes .tmp then renames: no .tmp left, file reloads"; {.hdb.bm25.persist[]; fs:string key hsym `$AIUROOT,"/default"; (not any fs like "bm25.tmp") and 3=count -9!get bm25f}];

.ut.feature "dense index: restart reloads the persisted copy (keep)";
restart:{[] LOGS::(); .aiu.registry:(enlist `default)!enlist (`symbol$())!(); if[`indexedIDs in key `.hdb.aiu; delete indexedIDs from `.hdb.aiu]; .hdb.aiu.ready:0b; .hdb.aiu.degraded:""};
restart[]; .hdb.aiu.loadOrBuild[];
.ut.true["loadOrBuild found the persisted copy and skipped the HNSW rebuild"; {logged["*Loaded persisted vectors index from disk: %d rows (skipped HNSW rebuild)*"] and not logged["*Built vectors index*"]}];
.ut.match["ready, healthy, the ids come from disk"; {(.hdb.aiu.ready; .hdb.aiu.degraded; asc .hdb.aiu.indexedIDs)}; (1b; ""; asc ("a";"b";"c"))];
.ut.match["the reloaded index serves searches"; {first ids V 0 0 1e}; "c"];
// the latent `and` (hdb-ext.q loadOrBuild): a loaded image that is not a table signalled 'type out of loadOrBuild
.ut.match["a loaded image that is not a table: no signal, read as no ids -> stale, rebuilt over the live rows"; {restart[]; .aiu.loadTable:{[p] r:LT p; .aiu.registry[`default;`vectors;`data]:"corrupt"; r}; ok:@[{.hdb.aiu.loadOrBuild[]; 1b}; ::; {x}]; .aiu.loadTable:LT; (ok; logged "Vectors index: persisted index stale (disk 0 rows vs live 3); rebuilding"; .hdb.aiu.ready; asc .hdb.aiu.indexedIDs; first ids V 0 1 0e)}; (1b; 1b; 1b; asc ("a";"b";"c"); "b")];
.ut.match["a restart after it keeps the rebuilt copy"; {restart[]; .hdb.aiu.loadOrBuild[]; (count .hdb.aiu.indexedIDs; logged "*skipped HNSW rebuild*")}; (3; 1b)];

.ut.feature "dense index: live rows changed since the persist (stale -> rebuild)";
vectors:corpus,([] date:enlist D; time:enlist 0D10:00; sym:enlist `embed; vectorID:enlist "d"; denseVector:enlist 1 1 0e; denseModel:enlist `m; tokens:enlist 2 9!1 1; tokenModel:enlist `m);
restart[]; .hdb.aiu.loadOrBuild[];
.ut.true["the stale decision is logged with both counts and the rebuild runs"; {logged["Vectors index: persisted index stale (disk 3 rows vs live 4); rebuilding"] and logged["*Built vectors index*"]}];
.ut.match["four ids indexed, ready"; {(.hdb.aiu.ready; count .hdb.aiu.indexedIDs)}; (1b; 4)];
.ut.match["the new row is found"; {first ids V 1 1 0e}; "d"];
.ut.match["a restart now keeps the 4-row copy"; {restart[]; .hdb.aiu.loadOrBuild[]; (count .hdb.aiu.indexedIDs; logged "*skipped HNSW rebuild*")}; (4; 1b)];

.ut.feature "dense index: the B2 guard — 0 live rows, not verifiably empty -> refuse, serve degraded";
vectors:0#corpus;
restart[]; .hdb.aiu.loadOrBuild[];
.ut.match["the persisted 4-row index is served, flagged degraded"; {(.hdb.aiu.ready; count .hdb.aiu.indexedIDs; .hdb.capability`vectorCapable; .hdb.capability`vectorIndexDegraded)}; (1b; 4; 1b; 1b)];
.ut.true["the reason names the refusal"; {.ut.like[.hdb.aiu.degraded; "live vectors reads 0 indexable rows but is not verifiably empty*keeping the 4-row persisted index, NOT overwriting it with an empty rebuild"]}];
.ut.true["one DEGRADED error pointing at the partitions / AIUROOT; no rebuild"; {logged["vectors index DEGRADED: *fix the partitions and reload, or delete this HDB's AIUROOT*"] and not logged["*Built vectors index*"]}];
.ut.match["status and metrics show it"; {(.hdb.aiu.status[]`degraded; GAUGES[]`hdb_vector_index_degraded)}; (.hdb.aiu.degraded; 1b)];
.ut.match["searches keep answering from the persisted copy"; {first ids V 1 1 0e}; "d"];
.ut.true["the persisted copy on disk still has its graph (nothing was deleted)"; {any (string key hsym `$AIUROOT,"/default/vectors") like "aiuidx_hnsw0*"}];
.ut.match["a full rebuild request (.hdb.aiu.indexVectors) in this state is refused the same way and the index survives"; {LOGS::(); .hdb.aiu.indexVectors[]; (count .hdb.aiu.indexedIDs; .hdb.aiu.ready; logged "vectors index DEGRADED: live vectors reads 0 rows but is not verifiably empty; rebuild refused, the 4-row index is left as it is*"; first ids V 1 1 0e)}; (4; 1b; 1b; "d")];

.ut.feature "dense index: the live read fails -> refuse (persisted) / unavailable (nothing persisted)";
vectors:([] date:`date$(); time:`timespan$(); sym:`symbol$(); vectorID:(); tokens:());   / no denseVector column: the live select signals
restart[]; .hdb.aiu.loadOrBuild[];
.ut.match["persisted copy served degraded, reason carries the error"; {(.hdb.aiu.ready; count .hdb.aiu.indexedIDs; .ut.like[.hdb.aiu.degraded; "live vectors read failed (*denseVector*); keeping the 4-row persisted index, NOT rebuilding"])}; (1b; 4; 1b)];
.ut.match["indexVectors with a failing read: refused, index intact"; {LOGS::(); .hdb.aiu.indexVectors[]; (count .hdb.aiu.indexedIDs; logged "vectors index DEGRADED: live vectors read failed (*); rebuild refused, the current index is left as it is*")}; (4; 1b)];
.ut.match["nothing persisted and the read fails -> unavailable: not ready, no capability"; {restart[]; .aiu.loadTable:{[p] `success`error!(0b; "simulated: no image")}; .hdb.aiu.loadOrBuild[]; .aiu.loadTable:LT; (.hdb.aiu.ready; .hdb.capability`vectorCapable; .hdb.aiu.indexedIDs; .ut.like[.hdb.aiu.degraded; "live vectors read failed (*) and no persisted index to fall back on"])}; (0b; 0b; (); 1b)];
.ut.match["the vectors table absent altogether: skipped with a warning, nothing indexed"; {delete vectors from `.; restart[]; .hdb.aiu.loadOrBuild[]; r:(logged "vectors table not present; skipping index build"; .hdb.aiu.indexedIDs; .hdb.aiu.ready); vectors::0#corpus; r}; (1b; (); 0b)];

.ut.feature "dense index: verifiably empty -> an empty rebuild is right";
vectors:0#corpus; .Q.pt:enlist `vectors;                     / mounted from every partition, zero rows
restart[]; .hdb.aiu.loadOrBuild[];
.ut.true["verifiedEmpty holds"; {.hdb.aiu.verifiedEmpty[]}];
.ut.true["the stale decision rebuilds (disk 4 vs live 0) to an empty, ready index"; {logged["Vectors index: persisted index stale (disk 4 rows vs live 0); rebuilding"] and logged["No vectors rows yet — index empty but ready"]}];
.ut.match["ready, healthy, nothing indexed, capability on"; {(.hdb.aiu.ready; .hdb.aiu.degraded; .hdb.aiu.indexedIDs; .hdb.capability`vectorCapable)}; (1b; ""; (); 1b)];
.ut.match["a search over the empty index does not signal (envelope either way, no rows)"; {r:V 1 0 0e; (99h=type r; 0=count r`result)}; 11b];
.ut.match["a restart keeps the empty persisted copy: 0 persisted ids match 0 live ones whatever the empty lists' types"; {restart[]; .hdb.aiu.loadOrBuild[]; (logged "*skipped HNSW rebuild*"; logged "*rebuilding*"; .hdb.aiu.ready; count .hdb.aiu.indexedIDs)}; (1b; 0b; 1b; 0)];
.ut.match["sameIDs: equal sets in any order; two empties of different types; a differing count or id"; {.hdb.aiu.i.sameIDs .' ((("a";"b"); ("b";"a")); ((); ""); (`symbol$(); ()); (("a";"b"); enlist "a"); (("a";"b"); ("a";"c")); ((); enlist "a"))}; 111000b];
.Q.pt:`symbol$();

.ut.feature "dense index: rows present but none of the configured width -> capability refused";
vectors:update denseVector:(1 0e; 0 1e; 1 1e) from corpus;
LOGS:(); .hdb.aiu.indexVectors[];
.ut.match["not ready, nothing indexed, no capability"; {(.hdb.aiu.ready; .hdb.aiu.indexedIDs; .hdb.capability`vectorCapable)}; (0b; (); 0b)];
.ut.true["the error names the row count and EMBED_DIMS"; {logged "*vectors has %d row(s) but NONE match EMBED_DIMS=%d*"}];
.ut.match["mixed widths: only the matching rows are indexed"; {vectors::corpus,update denseVector:(1 0e; 0 1e; 1 1e), vectorID:("x";"y";"z") from corpus; .hdb.aiu.indexVectors[]; (asc .hdb.aiu.indexedIDs; .hdb.aiu.ready)}; (asc ("a";"b";"c"); 1b)];

.ut.feature "incremental append (the ingest path): dense";
vectors:corpus; LOGS:(); .hdb.aiu.indexVectors[]; .hdb.bm25.indexVectors[];
vectors:corpus,([] date:enlist D; time:enlist 0D10:00; sym:enlist `embed; vectorID:enlist "d"; denseVector:enlist 1 1 0e; denseModel:enlist `m; tokens:enlist 2 9!1 1; tokenModel:enlist `m);
LOGS:(); .hdb.aiu.addIncremental[];
.ut.match["only the new id is appended to the high-water mark"; {(.hdb.aiu.indexedIDs; logged "*Incremental HNSW insert: %d rows (total indexed %d)*")}; (("a";"b";"c";"d"); 1b)];
.ut.match["the appended row is searchable"; {first ids V 1 1 0e}; "d"];
.ut.match["a second call with nothing new is a no-op (idempotent across resends)"; {LOGS::(); .hdb.aiu.addIncremental[]; (count .hdb.aiu.indexedIDs; count LOGS)}; (4; 0)];
.ut.match["a new row of the wrong width is ignored"; {vectors,:([] date:enlist D; time:enlist 0D11:00; sym:enlist `embed; vectorID:enlist "w"; denseVector:enlist 1 1e; denseModel:enlist `m; tokens:enlist (enlist 7)!enlist 1; tokenModel:enlist `m); .hdb.aiu.addIncremental[]; count .hdb.aiu.indexedIDs}; 4];
.ut.match["with no baseline the incremental path falls back to a full build"; {delete indexedIDs from `.hdb.aiu; LOGS::(); .hdb.aiu.addIncremental[]; (count .hdb.aiu.indexedIDs; logged "*Built vectors index*")}; (4; 1b)];
.ut.match["an incremental insert that fails falls back to a full build"; {vectors,:([] date:enlist D; time:enlist 0D12:00; sym:enlist `embed; vectorID:enlist "e"; denseVector:enlist 0 1 1e; denseModel:enlist `m; tokens:enlist (enlist 9)!enlist 2; tokenModel:enlist `m); .aiu.insertData:{[p] .aiu.insertData:INS; `success`error!(0b; "simulated")}; LOGS::(); .hdb.aiu.addIncremental[]; (logged "incremental insertData failed, full rebuild: simulated"; logged "*Built vectors index*"; count .hdb.aiu.indexedIDs)}; (1b; 1b; 5)];

.ut.feature "incremental append: BM25 (vendor append + the noccurs repair)";
.ut.match["before: the three original bags; token 9 unknown"; {(.hdb.bm25.vectorIDs; (T (enlist 9)!enlist 1)`score)}; (("a";"b";"c"); 0 0 0e)];
LOGS:(); .hdb.bm25.addIncremental[];
.ut.match["the two new bags appended (the wrong-width row still has tokens, so it is indexed too)"; {.hdb.bm25.vectorIDs}; ("a";"b";"c";"d";"w";"e")];
.ut.true["logged as an append with the totals"; {logged "*Appended to vectors BM25 index: %d new rows (total %d)*"}];
.ut.true["a token first seen in the appended batch is searchable (noccurs repaired)"; {r:T (enlist 9)!enlist 1; (first[r`vectorID] in ("d";"e")) and 0<first r`score}];
.ut.match["tf ordering across the append: e (9 twice) before d (9 once)"; {2#(T (enlist 9)!enlist 1)`vectorID}; ("e";"d")];
.ut.true["noccurs is non-null for every token after the repair"; {not any null exec noccurs from .hdb.bm25.idx`token}];
.ut.match["the appended index is persisted"; {(-9!get bm25f) 1}; ("a";"b";"c";"d";"w";"e")];
.ut.match["nothing new: logged, no change"; {LOGS::(); .hdb.bm25.addIncremental[]; (logged "No new indexable vectors.tokens rows"; count .hdb.bm25.vectorIDs)}; (1b; 6)];
.ut.match["no resident index: the incremental call builds from scratch"; {delete idx from `.hdb.bm25; .hdb.bm25.addIncremental[]; (`idx in key `.hdb.bm25; count .hdb.bm25.vectorIDs)}; (1b; 6)];
.ut.match["an empty token bag is not indexed"; {vectors,:([] date:enlist D; time:enlist 0D13:00; sym:enlist `embed; vectorID:enlist "f"; denseVector:enlist 1 0 1e; denseModel:enlist `m; tokens:enlist (`long$())!`long$(); tokenModel:enlist `m); .hdb.bm25.addIncremental[]; "f" in .hdb.bm25.vectorIDs}; 0b];

.ut.feature "BM25 loadOrBuild (the writer's restart) and the B2 guard";
.ut.match["fresh persisted copy matching the live rows -> loaded, no rebuild"; {LOGS::(); .hdb.bm25.loadOrBuild[]; (logged "*Loaded persisted BM25 index from disk: %d rows (skipped rebuild)*"; logged "*Built vectors BM25 index*")}; 10b];
.ut.match["live rows gained a bag -> rebuild + persist"; {vectors::update tokens:enlist (enlist 8)!enlist 1 from vectors where vectorID~\:"f"; LOGS::(); .hdb.bm25.loadOrBuild[]; (logged "Persisted BM25 index missing or stale; rebuilding"; count .hdb.bm25.vectorIDs; (-9!get bm25f) 1)}; (1b; 7; ("a";"b";"c";"d";"w";"e";"f"))];
.ut.match["0 live indexable rows, persisted 7, not verifiably empty -> kept, NOT overwritten"; {vectors::0#corpus; LOGS::(); .hdb.bm25.loadOrBuild[]; (logged "*live vectors reads 0 indexable rows but is not verifiably empty; keeping the %d-row persisted index, NOT overwriting it with an empty rebuild*"; count .hdb.bm25.vectorIDs; count (-9!get bm25f) 1)}; (1b; 7; 7)];
.ut.match["the live tokens read fails -> persisted copy served, NOT rebuilding"; {vectors::([] date:`date$(); time:`timespan$(); sym:`symbol$(); vectorID:(); denseVector:()); LOGS::(); .hdb.bm25.loadOrBuild[]; (logged "BM25: live vectors.tokens read failed (*); serving the persisted index as it is, NOT rebuilding"; count .hdb.bm25.vectorIDs)}; (1b; 7)];
.ut.match["indexVectors over a table without a tokens column is skipped with the re-enrich hint"; {LOGS::(); .hdb.bm25.indexVectors[]; (logged "vectors has no tokens column; skipping BM25 build*enrich.sh --rebuild*"; count .hdb.bm25.vectorIDs)}; (1b; 7)];
.ut.match["indexVectors with 0 indexable bags keeps the resident index"; {vectors::0#corpus; LOGS::(); .hdb.bm25.indexVectors[]; (logged "No indexable vectors.tokens rows yet — keeping the resident index"; count .hdb.bm25.vectorIDs)}; (1b; 7)];
// V3 (fixed, reports/2026-11-17-coverage-defects-fix.md): with the vectors role verifiably empty
// the BM25 index is rebuilt EMPTY like the dense one, resident and persisted, so the 7-row index
// does not outlive its rows. kx.ai refuses an empty build, so the empty index is the `()!()`
// seed the vendor build starts from; searches answer the empty table without calling it.
.ut.match["verifiably empty -> the stale 7-row BM25 index is rebuilt empty, resident and persisted"; {.Q.pt:enlist `vectors; LOGS::(); .hdb.bm25.loadOrBuild[]; .Q.pt:`symbol$(); (logged "Persisted BM25 index missing or stale; rebuilding"; logged "vectors role is verifiably empty — BM25 index rebuilt empty"; logged "*Persisted BM25 index: %d rows*"; .hdb.bm25.idx; .hdb.bm25.vectorIDs; .hdb.bm25.dates; -9!get bm25f)}; (1b; 1b; 1b; ()!(); (); `date$(); (()!(); (); `date$()))];
.ut.match["a lexical search over the empty index: the empty result table, no signal, no library call"; {T 2 3!1 1}; ([] vectorID:(); date:`date$(); score:`real$())];
.ut.match["...with n and a where"; {.hdb.searchTokens `tokens`n`where!(1 2!1 1; 1; enlist (>;`score;0))}; ([] vectorID:(); date:`date$(); score:`real$())];
.ut.match["the empty index is still listed"; {exec index from .hdb.indexList[]}; `hnsw0`bm25];
.ut.match["a restart loads the empty persisted copy and keeps it (0 live, 0 persisted)"; {LOGS::(); .hdb.bm25.loadOrBuild[]; (logged "*Loaded persisted BM25 index from disk: %d rows (skipped rebuild)*"; logged "*Built vectors BM25 index*"; count .hdb.bm25.vectorIDs)}; (1b; 0b; 0)];
.ut.match["0 bags on an empty index that is NOT verifiable is kept, as any resident index"; {LOGS::(); .hdb.bm25.indexVectors[]; (logged "No indexable vectors.tokens rows yet"; .hdb.bm25.idx)}; (1b; ()!())];
.ut.match["an incremental append onto the empty index is the vendor's fresh build; searches rank again"; {vectors::corpus; LOGS::(); .hdb.bm25.addIncremental[]; (.hdb.bm25.vectorIDs; (T 2 3!1 1)`vectorID; (-9!get bm25f) 1; not any null exec noccurs from .hdb.bm25.idx`token)}; (("a";"b";"c"); ("b";"a";"c"); ("a";"b";"c"); 1b)];
.ut.match["verifiably empty with no resident index at all: built empty too (the index reflects the data)"; {delete idx from `.hdb.bm25; .hdb.bm25.vectorIDs:(); vectors::0#corpus; .Q.pt:enlist `vectors; LOGS::(); .hdb.bm25.indexVectors[]; .Q.pt:`symbol$(); (`idx in key `.hdb.bm25; .hdb.bm25.vectorIDs; count (-9!get bm25f) 1; logged "vectors role is verifiably empty — BM25 index rebuilt empty")}; (1b; (); 0; 1b)];
.ut.match["0 bags, nothing resident, not verifiable: nothing built, no file written"; {delete idx from `.hdb.bm25; .hdb.bm25.vectorIDs:(); system"rm -f ",1_string bm25f; LOGS::(); .hdb.bm25.indexVectors[]; (`idx in key `.hdb.bm25; logged "No indexable vectors.tokens rows yet"; null @[hcount; bm25f; 0N])}; (0b; 1b; 1b)];
vectors:corpus; .hdb.bm25.indexVectors[];                      / back to the three bags, persisted

.ut.feature "efSearch applied at query time only";
vectors:corpus; .hdb.aiu.indexVectors[];
.ut.match["unset: a no-op"; {.hdb.aiu.efS:0N; .hdb.aiu.applyEfSearch[]}; ()];
.ut.match["set: applied to hnsw0 through .aiu.setIndexParams and logged"; {.hdb.aiu.efS:5; LOGS::(); .hdb.aiu.applyEfSearch[]; .hdb.aiu.efS:0N; logged "*Applied query-time efSearch=%d to hnsw0*"}; 1b];
.ut.match["a value above the int32 ceiling is refused by the library and logged as a warning"; {.hdb.aiu.efS:2147483648; LOGS::(); .hdb.aiu.applyEfSearch[]; .hdb.aiu.efS:0N; logged "setIndexParams(efSearch) failed: *"}; 1b];
.ut.match["searches still work afterwards"; {first ids V 0 1 0e}; "b"];

.ut.feature "the afterLoad hook on the writer";
hook:.hdb.hooks.afterLoad`dualModeIndex;
.ut.match["`incr appends both indexes (nothing new here -> both report no new rows)"; {LOGS::(); hook`incr; (logged "No new indexable vectors.tokens rows"; logged "*Built vectors index*")}; (1b; 0b)];
.ut.match["`full rebuilds both and persists"; {LOGS::(); hook`full; (logged "*Built vectors index: %d rows*"; logged "*Built vectors BM25 index*"; logged "*Persisted BM25 index*")}; 111b];

// ═══ 4. The READER: loads the writer's copies, never builds ═════════════════════════════
.ut.feature "reader (-vectorWriter 0) load of the shared index";
CLI_ARGS:`buildIndex`vectorWriter`hdbDir`procName!(enlist "1"; enlist "0"; enlist tmp,"/hdb"; enlist "HDB_UT");   / same AIUROOT stands in for the default/ symlink
LOGS:();
system"l ",hdbext;
.ut.match["flags: build on, writer off"; {(BUILD_INDEX; VECTOR_WRITER)}; 10b];
.ut.true["the shared dense index was loaded, not built"; {logged["*Reader: loaded shared vectors index: %d rows*"] and not logged["*Built vectors index*"]}];
.ut.match["ready with the writer's 3 ids; capable but not a writer"; {(.hdb.aiu.ready; asc .hdb.aiu.indexedIDs; .hdb.capabilityFlags[])}; (1b; asc ("a";"b";"c"); `vectorCapable`vectorWriter`vectorIndexDegraded!100b)];
.ut.true["the BM25 file was loaded"; {logged "*Loaded BM25 index from disk: %d rows*"}];
.ut.match["searches work on the reader"; {(first ids V 0 0 1e; first (T 4 5!1 1)`vectorID)}; ("c"; "c")];
.ut.match["a reader registers the retry timer"; {`aiuReaderRetry in key .timer.funcs}; 1b];
.ut.match["the retry is a no-op while ready"; {LOGS::(); .timer.funcs[`aiuReaderRetry][]; count LOGS}; 0];
.ut.match["not ready: the retry reloads the shared copies"; {.hdb.aiu.ready:0b; LOGS::(); .timer.funcs[`aiuReaderRetry][]; (logged "Reader: shared index not loaded yet — retrying"; .hdb.aiu.ready)}; (1b; 1b)];
.ut.match["the hook on a reader loads, never builds"; {LOGS::(); .hdb.hooks.afterLoad[`dualModeIndex]`full; (logged "*Reader: loaded shared vectors index*"; logged "*Built vectors*")}; 10b];

.ut.feature "reader decisions: lag is served with a warning, an empty shared index is not";
vectors:corpus,([] date:enlist D; time:enlist 0D10:00; sym:enlist `embed; vectorID:enlist "d"; denseVector:enlist 1 1 0e; denseModel:enlist `m; tokens:enlist 2 9!1 1; tokenModel:enlist `m);
.ut.match["shared copy behind the live rows -> served, warned"; {LOGS::(); .hdb.aiu.loadShared[]; (.hdb.aiu.ready; count .hdb.aiu.indexedIDs; logged "*Reader: shared index has %d rows vs %d live (writer lag?) — serving shared copy*")}; (1b; 3; 1b)];
.ut.match["an EMPTY shared index while indexable rows exist (writer mid-rebuild) -> stays NOT capable"; {.aiu.i.recover:{[]}; .aiu.loadTable:{[p] .aiu.registry[`default;`vectors;`data]:0#.aiu.registry[`default;`vectors;`data]; `success`error!(1b; "")}; LOGS::(); .hdb.aiu.loadShared[]; .aiu.i.recover:REC; .aiu.loadTable:LT; (.hdb.aiu.ready; .hdb.aiu.indexedIDs; logged "*Reader: shared index is EMPTY but %d indexable row(s) exist locally (writer mid-rebuild?) — staying NOT vector-capable*")}; (0b; (); 1b)];
.ut.match["the shared load fails -> not capable"; {.aiu.i.recover:{[]}; .aiu.loadTable:{[p] `success`error!(0b; "disk gone")}; LOGS::(); .hdb.aiu.loadShared[]; .aiu.i.recover:REC; .aiu.loadTable:LT; (.hdb.aiu.ready; logged "Reader: shared index load failed: disk gone")}; (0b; 1b)];
// the latent `and` (hdb-ext.q loadShared): a shared image that is not a table signalled 'type out of loadShared
.ut.match["a shared image that is not a table: no signal, read as no ids -> stays NOT capable"; {.aiu.i.recover:{[]}; .aiu.loadTable:{[p] .aiu.registry[`default;`vectors;`data]:(::); `success`error!(1b; "")}; LOGS::(); ok:@[{.hdb.aiu.loadShared[]; 1b}; ::; {x}]; .aiu.i.recover:REC; .aiu.loadTable:LT; (ok; .hdb.aiu.ready; .hdb.aiu.indexedIDs; logged "*Reader: shared index is EMPTY but %d indexable row(s) exist locally*")}; (1b; 0b; (); 1b)];
.ut.match["no shared index yet -> not capable, told to wait for the writer"; {.aiu.i.recover:{[]}; reg:.aiu.registry; .aiu.registry:(enlist `default)!enlist (`symbol$())!(); LOGS::(); .hdb.aiu.loadShared[]; .aiu.registry:reg; .aiu.i.recover:REC; (.hdb.aiu.ready; logged "Reader: shared index not present yet; not vector-capable until writer builds")}; (0b; 1b)];
.ut.match["recovery: the real copy loads again"; {.hdb.aiu.loadShared[]; (.hdb.aiu.ready; count .hdb.aiu.indexedIDs)}; (1b; 3)];
.ut.match["a reader never persists BM25 (indexVectors on a reader leaves the file alone)"; {before:-9!get bm25f; .hdb.bm25.indexVectors[]; (count .hdb.bm25.vectorIDs; count before[1]; (-9!get bm25f)~before)}; (4; 3; 1b)];

// ═══ 5. Index discovery extension seam ══════════════════════════════════════════════════
.ut.feature ".hdb.indexSources (another backend's rows appended to indexList)";
.ut.match["the reader's own two rows first"; {.hdb.indexList[]}; ([] table:`vectors`vectors; index:`hnsw0`bm25; kind:`hnsw`bm25; column:`vector`tokens; dims:3 0N; metric:`CS`bm25)];
.ut.match["a source's rows are appended after the built-in ones"; {.hdb.indexSources[`gpu]:{[] enlist (`vectors; `cagra0; `cagra; `vector; 3; `CS)}; r:.hdb.indexList[]; .hdb.indexSources:(`symbol$())!(); (r`index; r`kind)}; (`hnsw0`bm25`cagra0; `hnsw`bm25`cagra)];
.ut.match["a source that signals is warned about and skipped"; {.hdb.indexSources[`bad]:{[] '"boom"}; LOGS::(); r:.hdb.indexList[]; .hdb.indexSources:(`symbol$())!(); (count r; logged "indexSources?bad? failed: boom")}; (2; 1b)];
// V2 (fixed, reports/2026-11-17-coverage-defects-fix.md): `(),x[]` wrapped only an atom, so a
// source returning ONE bare row had its six fields spliced in as six malformed rows. A source
// may now return (), one bare row (list or dict), a list of rows or a table of them.
one:`table`index`kind`column`dims`metric!(`vectors; `x0; `flat; `vector; 3; `L2);
.ut.match["a source returning one bare row is taken as one row"; {.hdb.indexSources[`one]:{[] (`vectors; `x0; `flat; `vector; 3; `L2)}; r:.hdb.indexList[]; .hdb.indexSources:(`symbol$())!(); (count r; r 2)}; (3; one)];
.ut.match["a source returning a dict row"; {.hdb.indexSources[`d]:{[] one}; r:.hdb.indexList[]; .hdb.indexSources:(`symbol$())!(); (count r; r 2)}; (3; one)];
.ut.match["a source returning a table of rows (any column order)"; {.hdb.indexSources[`t]:{[] ([] metric:`L2`IP; table:`vectors`vectors; index:`x0`x1; kind:`flat`flat; column:`vector`vector; dims:3 3)}; r:.hdb.indexList[]; .hdb.indexSources:(`symbol$())!(); (count r; r 2; r[3;`index`metric])}; (4; one; (`x1; `IP))];
.ut.match["a source returning () contributes nothing (the gpu source before its artifact exists)"; {.hdb.indexSources[`none]:{[] ()}; r:.hdb.indexList[]; .hdb.indexSources:(`symbol$())!(); count r}; 2];
.ut.match["enlisted rows (the gpu source) are unchanged, and sources are appended in registration order"; {.hdb.indexSources[`gpu]:{[] enlist (`vectors; `cagra0; `cagra; `denseVector; 3; `CS)}; .hdb.indexSources[`one]:{[] (`vectors; `x0; `flat; `vector; 3; `L2)}; r:.hdb.indexList[]; .hdb.indexSources:(`symbol$())!(); (r`index; r`column)}; (`hnsw0`bm25`cagra0`x0; `vector`tokens`denseVector`vector)];
.ut.match["a source whose rows do not have six fields is warned about and skipped; the others survive"; {.hdb.indexSources[`short]:{[] (`vectors; `x0; `flat)}; .hdb.indexSources[`one]:{[] (`vectors; `x0; `flat; `vector; 3; `L2)}; LOGS::(); r:.hdb.indexList[]; .hdb.indexSources:(`symbol$())!(); (count r; logged "indexSources?short? failed: an index row must have six fields*")}; (3; 1b)];
.ut.match["the normaliser itself"; {.hdb.i.indexRows each ((); (`vectors; `x0; `flat; `vector; 3; `L2); enlist (`vectors; `x0; `flat; `vector; 3; `L2); one; enlist one)}; ((); enlist value one; enlist value one; enlist value one; enlist value one)];
