// components/doc-ingest/tests/unit/insert-search-test.q — the .rag.* data path of src/ingest.q,
// loaded BY DEFINITION (the script is a listener that connects at load): .rag.insert writing
// content then vectors partitions through the REAL batch-ingest splay primitives into a scratch
// HDB root (payload coercion, the in-batch duplicate / empty / single-string id rules, the
// dimension and length checks, the two write failures and what each leaves behind, the HDB
// refresh fan-out called once per committed batch), .rag.search over a stubbed gateway handle
// (request shape, hit order preserved from the dense search, the content join and the
// provenance it yields, every empty-hit path), .rag.getDocuments*, .ingest.hdbTargets and the
// writer-first refresh protocol of .ingest.i.refreshOne / .ingest.refreshHDBs against lambda
// handles. The coercion helpers themselves (.ingest.asStr/.toSym/.mval/.pj/.sf/.lf) are
// coerce-test.q's; nothing here asserts them directly.
// Run through: q tests/unit/run-unit.q -suite insert-search -q
LOGS:();
// one full string per log line: a kx.log (fmt;args) list is rendered as the text then its
// arguments (.Q.s1 would truncate at the child's console width; `LOGS,:` would wrap strings)
LOG:{[x] LOGS::LOGS,enlist $[10h=type x; x; " " sv {$[10h=type x; x; -11h=type x; string x; .Q.s1 x]} each x]};
.log.info:LOG; .log.warn:LOG; .log.error:LOG;
logged:{[pat] any .ut.like[;pat] each LOGS};
tmp:.ut.tmpdir[];
HDB_DIR:hsym `$tmp,"/hdb"; system"mkdir -p ",tmp,"/hdb";
EMBED_DIMS:3; EMBED_METRIC:`CS; EMBED_MODEL:`$"test-model";
GW_HOST:"localhost"; GW_PORT:"45499";                       / never dialled: .ingest.gw is stubbed below
CLI_ARGS:(enlist `procName)!enlist enlist "INGEST_UT";
system"l ",.ut.home,"/components/dual-mode/schemas/dual-mode-schemas.q";     / the content / vectors role tables
.ingest.content:`content; .ingest.vectors:`vectors;
// table ownership as the INGEST process sees it with src/catalog-ext.q loaded: the two role
// tables belong to the writer role `ingest, which this process states (ingest.q does at start)
.catalog.partitioned:`content`vectors;
OWNER:`content`vectors!`ingest`ingest;
.catalog.owner:{[t] $[t in key OWNER; OWNER t; `]};
.catalog.owned:{[r] where OWNER=r};
.catalog.persisted:{[] `symbol$()};
system"l ",.ut.home,"/components/batch-ingest/utils/hdbwrite.q";             / the real splay writer (and core/utils/part.q)
.part.setRole `ingest;
setenv[`TLS_MODE; ""]; setenv[`TLS_HOST; ""]; system"l ",.ut.home,"/core/utils/tls.q";   / .tls.dial, .cli.host, .cli.hostList
.ut.loadDefs["components/doc-ingest/src/ingest.q";
    `.ingest.tok.enabled`.ingest.tok.f`.ingest.tokenize,
    `.ingest.asStr`.ingest.toSym`.ingest.mval`.ingest.pj`.ingest.sf`.ingest.lf`.ingest.i.normaliseIds,
    `.ingest.collections`.ingest.catalogueReadOnly`.ingest.i.isCatalogue`.ingest.saveCollections`.ingest.loadCollections,
    `.rag.ping`.rag.collectionExists`.rag.listCollections`.rag.createCollection`.rag.insert,
    `.rag.getDocumentsWithMeta`.rag.getDocuments`.rag.emptyHit`.rag.search`.rag.emptyJoin`.rag.i.joinRow`.ingest.i.gwErrText,
    `.ingest.gwH`.ingest.gw`.ingest.dropGw`.ingest.gwq`.ingest.hdbTargets`.ingest.i.refreshOne`.ingest.refreshHDBs];
.ingest.catalogueDir:.Q.dd[HDB_DIR; `ingestState];           / defined with a space before ':' in the source
.ingest.catalogueFile:.Q.dd[.ingest.catalogueDir; `collections];
// a deterministic stand-in for the model tokenizer: token id = character code, count = occurrences
.ingest.tok.enabled:1b;
.ingest.tok.f:{[t] g:group `long$t; (enlist `)!enlist (key g; count each value g)};
bag:{[t] g:group `long$t; (key g)!count each value g};
// the HDB refresh fan-out is counted here and exercised on its own below
REFRESH:.ingest.refreshHDBs; REFRESHED:0; .ingest.refreshHDBs:{[] REFRESHED::REFRESHED+1};
dt:.z.D;
part:{[t] hsym `$tmp,"/hdb/",string[dt],"/",string[t],"/"};
rows:{[t] $[()~key part t; 0; count get part t]};
M:{[sid;sn;pg;ty] `source`content_metadata!(.j.j `source_id`source_name!(sid;sn); .j.j `page_number`type!(pg;ty))};

.ut.feature ".rag.insert: a first batch lands as content then vectors partitions";
metas:(M["s1";"doc.pdf";1;"para"]; M["s1";"doc.pdf";2;"table"]);
n:.rag.insert["docs"; ("c1";"c2"); (1 0 0e; 0 1 0e); ("hello world";"second chunk"); metas];
.ut.match["returns the number of records"; {n}; 2];
.ut.match["the collection is registered on first use with the deployment's dim / metric / index"; {exec name, dim, metric, indexType from .ingest.collections}; `name`dim`metric`indexType!(enlist `docs; enlist 3; enlist `CS; enlist `hnsw)];
.ut.match["one content row and one vectors row per record, in today's partition"; {(rows `content; rows `vectors)}; 2 2];
C:get part `content; W:get part `vectors;
.ut.match["content columns are the role schema's, in order"; {cols C}; cols content];
.ut.match["vectors columns are the role schema's, in order"; {cols W}; cols vectors];
.ut.match["content: recordID, the text, the collection as sym, sourceType doc"; {(C`recordID; C`content; value C`sym; value C`sourceType)}; (("c1";"c2"); ("hello world";"second chunk"); `docs`docs; `doc`doc)];
.ut.match["content: provenance from the source JSON (sourceID, sourceURI) and content_metadata (page, chunkType)"; {(C`sourceID; C`sourceURI; C`page; value C`chunkType)}; (("s1";"s1"); ("doc.pdf";"doc.pdf"); 1 2; `para`table)];
.ut.match["content: the raw content_metadata JSON is kept verbatim"; {C`metadata}; (.j.j `page_number`type!(1;"para"); .j.j `page_number`type!(2;"table"))];
.ut.match["content: vectorID is the one-element list of the record's own id (many-to-many shape)"; {C`vectorID}; (enlist "c1"; enlist "c2")];
.ut.match["vectors: vectorID, the dense vector as reals, the model"; {(W`vectorID; W`denseVector; value W`denseModel)}; (("c1";"c2"); (1 0 0e; 0 1 0e); 2#`$"test-model")];
.ut.match["vectors: a token bag per chunk from the model tokenizer, and the tokenizer model"; {(W`tokens; value W`tokenModel)}; ((bag "hello world"; bag "second chunk"); 2#`$"test-model")];
.ut.match["vectors: sym is the embed feed"; {value W`sym}; `embed`embed];
.ut.true["both rows carry the same event timestamp and the content eventTime is a timestamp"; {(1=count distinct C`eventTime) and -12h=type first C`eventTime}];
.ut.true["the partition is a proper splay: .d files, sym file at the HDB root, parted sym"; {(`.d in key hsym `$tmp,"/hdb/",string[dt],"/content") and (`sym in key HDB_DIR) and `p=attr C`sym}];
.ut.match["the HDBs were refreshed once for the batch"; {REFRESHED}; 1];
.ut.true["logged"; {logged "*ingest: wrote %d chunks to content/vectors partition %s (collection %s)*2*docs*"}];

.ut.feature ".rag.insert: the first write of a date is a rename, later writes append in place";
mk:{[t] .part.owner[HDB_DIR;dt;t]};
builds:{[] count (),@[key; ` sv HDB_DIR,.part.wip; {()}]};
.ut.match["the first batch was built aside and renamed in: both tables carry the .owner marker of the ingest role"; {{`role`writer`delegate#mk x} each `content`vectors}; 2#enlist `role`writer`delegate!("ingest";"ingest";enlist "0")];
.ut.false["neither is a stub"; {any .part.isStub[HDB_DIR;dt] each `content`vectors}];
.ut.match["no build is left under stage$"; {builds[]}; 0];
MK0:mk each `content`vectors;

.ut.feature ".rag.insert: payload shapes";
.ut.match["symbols for ids and docs, a single metadata dict for one record, float vectors"; {r:.rag.insert[`docs; enlist `c3; enlist 0 0 1f; enlist `third; M["s2";"b.pdf";7;"para"]]; (r; rows `content; (get part `content)[2;`recordID]; (get part `vectors)[2;`denseVector])}; (1; 3; "c3"; 0 0 1e)];
.ut.match["a general-list vector (JSON numbers) is cast through float to real"; {.rag.insert["docs"; enlist "c4"; enlist (1;1;0); enlist "mixed"; enlist M["s2";"b.pdf";8;"para"]]; (get part `vectors)[3;`denseVector]}; 1 1 0e];
.ut.match["metadata as a table (one row per record; a list of same-key dicts is one)"; {.rag.insert["docs"; ("c5";"c6"); (1 0 1e; 0 1 1e); ("e";"f"); metas]; (98h=type metas; rows `content; (get part `content)[5;`page])}; (1b; 6; 2)];
.ut.match["metadata without source/content_metadata keys: empty provenance, null page, empty chunkType"; {.rag.insert["docs"; enlist "c7"; enlist 1 1 1e; enlist "bare"; enlist ()!()]; c:(get part `content) 6; (c`sourceID; c`sourceURI; c`page; null c`chunkType; c`metadata)}; (""; ""; 0N; 1b; "")];
.ut.match["an empty batch writes nothing, refreshes nothing, returns 0"; {b:REFRESHED; r:.rag.insert["docs"; (); (); (); ()]; (r; rows `content; REFRESHED-b)}; (0; 7; 0)];
.ut.match["the same id in a later batch is appended again (dedupe is per batch; the index dedupes on vectorID)"; {.rag.insert["docs"; enlist "c1"; enlist 1 0 0e; enlist "resent"; enlist metas 0]; (rows `content; rows `vectors; count where (get part `vectors)[`vectorID]~\:"c1")}; (8; 8; 2)];
.ut.match["refreshed once per committed batch"; {REFRESHED}; 6];
.ut.true["every later batch was appended in place: the markers of the first commit are unchanged, and no build was made"; {(MK0~mk each `content`vectors) and 0=builds[]}];

.ut.feature ".rag.insert: rejections leave the partitions untouched";
nC:rows `content; nV:rows `vectors; b:REFRESHED;
// (("x";"x") would be the string "xx": ids and docs here are two-character strings)
.ut.err["a duplicate id in the batch"; {.rag.insert["docs"; ("xa";"xa"); (1 0 0e; 0 1 0e); ("da";"db"); metas]}; "Duplicate record IDs in batch"];
.ut.err["an empty id"; {.rag.insert["docs"; ("xa";""); (1 0 0e; 0 1 0e); ("da";"db"); metas]}; "Empty record ID"];
.ut.err["one string where a list of ids is expected"; {.rag.insert["docs"; "x1"; enlist 1 0 0e; enlist "a"; enlist metas 0]}; "IDs must be a list, not a single string"];
.ut.err["a vector of the wrong width"; {.rag.insert["docs"; ("xa";"ya"); (1 0 0e; 0 1e); ("da";"db"); metas]}; "insert_dim_mismatch"];
.ut.true["...logged with the expected width"; {logged "insert dim mismatch: expected %d 3"}];
.ut.err["payload lengths that differ"; {.rag.insert["docs"; ("xa";"ya"); (1 0 0e; 0 1 0e); enlist "da"; metas]}; "insert payload lengths differ"];
.ut.err["a second collection"; {.rag.insert["other"; enlist "xa"; enlist 1 0 0e; enlist "da"; enlist metas 0]}; "This adapter supports one collection per deployment"];
.ut.match["nothing was written and no refresh was sent"; {(rows[`content]-nC; rows[`vectors]-nV; REFRESHED-b)}; 0 0 0];

.ut.feature ".rag.insert: a write failure (content first, then vectors)";
SP:.hdbw.savePart;
.ut.err["content write fails -> insert_content_write_failed"; {.hdbw.savePart:{[d;dt;t;r;c] if[t=`content; '"disk full"]; SP[d;dt;t;r;c]}; r:.[.rag.insert; ("docs"; enlist "z1"; enlist 1 0 0e; enlist "da"; enlist metas 0); {[e] .hdbw.savePart::SP; 'e}]; .hdbw.savePart:SP; r}; "insert_content_write_failed"];
.ut.match["...nothing committed: neither table grew, no refresh, the error logged"; {(rows[`content]-nC; rows[`vectors]-nV; REFRESHED-b; logged "ingest: content write FAILED — nothing committed for this batch: disk full")}; (0; 0; 0; 1b)];
.ut.err["vectors write fails after content -> insert_vector_write_failed"; {.hdbw.savePart:{[d;dt;t;r;c] if[t=`vectors; '"boom"]; SP[d;dt;t;r;c]}; r:.[.rag.insert; ("docs"; ("z1";"z2"); (1 0 0e; 0 1 0e); ("da";"db"); metas); {[e] .hdbw.savePart::SP; 'e}]; .hdbw.savePart:SP; r}; "insert_vector_write_failed"];
.ut.match["...the content rows ARE committed (unsearchable), vectors are not, no refresh"; {(rows[`content]-nC; rows[`vectors]-nV; REFRESHED-b)}; 2 0 0];
.ut.true["...the error names the partition, the count and the id range once (M1)"; {logged "ingest: vectors write FAILED after content was committed — partition %s now has content rows whose vectors are MISSING*%d recordID(s) %s..%s need re-ingesting. Error: %s ",string[dt]," 2 z1 z2 boom"}];
.hdbw.savePart:SP;

.ut.feature ".rag.insert: the ownership guard at the write";
// the catalog now names another role the owner of content (as if doc-ingest's claim were not
// loaded and the core default applied): the listener's write is refused, nothing is written
nC:rows `content; nV:rows `vectors; b:REFRESHED;
.ut.err["content owned by another role -> insert_content_write_failed"; {OWNER[`content]:`batch; r:.[.rag.insert; ("docs"; enlist "o1"; enlist 1 0 0e; enlist "da"; enlist metas 0); {[e] OWNER[`content]:`ingest; 'e}]; OWNER[`content]:`ingest; r}; "insert_content_write_failed"];
.ut.true["...the log carries the ownership refusal"; {logged "ingest: content write FAILED*ownership: ingest may not write content for *: owned by batch"}];
.ut.match["...nothing committed, no refresh, no build"; {(rows[`content]-nC; rows[`vectors]-nV; REFRESHED-b; builds[])}; 0 0 0 0];
.ut.err["vectors owned by another role -> insert_vector_write_failed (content was committed first)"; {OWNER[`vectors]:`batch; r:.[.rag.insert; ("docs"; enlist "o2"; enlist 1 0 0e; enlist "da"; enlist metas 0); {[e] OWNER[`vectors]:`ingest; 'e}]; OWNER[`vectors]:`ingest; r}; "insert_vector_write_failed"];
.ut.match["...content grew, vectors did not"; {(rows[`content]-nC; rows[`vectors]-nV)}; 1 0];
.ut.match["a write over a stub is a rename too: a date whose content is a stub gets the real table, not an append into the stub"; {.part.stub[HDB_DIR;dt-1;`content;.Q.en[HDB_DIR] 0#content]; s:.part.isStub[HDB_DIR;dt-1;`content]; .hdbw.savePart[HDB_DIR;dt-1;`content;(cols content) xcols 1#get part `content;cols content]; (s; .part.isStub[HDB_DIR;dt-1;`content]; (.part.owner[HDB_DIR;dt-1;`content])`writer; count get hsym `$tmp,"/hdb/",string[dt-1],"/content/")}; (1b; 0b; "ingest"; 1)];

// ── .rag.search over a stubbed gateway handle ──────────────────────────────────────────────
// A lambda stands in for the GW handle: .rag.search applies it to (`.api.searchVec; params)
// and (`.kxgw.query; `hdb; query); the stub records every message and answers from two slots.
.ut.feature ".rag.search: the dense search request and the content join";
CALLS:(); SEARCH:(); CONTENT:(); DROPPED:0;
GWH:{[m] CALLS::CALLS,enlist m; $[`.api.searchVec~m 0; SEARCH; `.kxgw.query~m 0; CONTENT; '"unexpected message"]};
GWDOWN:{[m] '"gw down"};                                     / a handle whose every call fails
GWJOINFAIL:{[m] $[`.api.searchVec~m 0; SEARCH; '"hdb gone"]};  / the search answers, the content join fails
.ingest.gw:{[] GWH};
DG:.ingest.dropGw; .ingest.dropGw:{[] DROPPED::DROPPED+1; DG[]};
// the dense search ranks c2, c1, c3 (CS similarity descending); c3 has no content row
SEARCH:`success`result`error!(1b; ([] vectorID:("c2";"c1";"c3"); date:3#dt; distance:0.9 0.5 0.1e); "");
// the content join comes back in ITS order (c1 then c2), with the many-to-many vectorID lists
CONTENT:([] vectorID:(enlist "c1"; enlist "c2"); content:("hello world";"second chunk"); sourceID:("s1";"s1"); sourceURI:("doc.pdf";"doc.pdf"); chunkType:`para`table; page:1 2; metadata:("{\"page_number\":1}";"{\"page_number\":2}"));
R:.rag.search["docs"; 0 1 0e; 2; ()];
.ut.match["the hit envelope keys"; {key R}; `ids`distances`docs`metas];
.ut.match["hit order is the dense search's, not the content join's; a hit without content is dropped"; {R`ids}; ("c2";"c1")];
.ut.match["distances follow the hits, as reals"; {R`distances}; 0.9 0.5e];
.ut.match["docs are the joined chunk texts, in hit order"; {R`docs}; ("second chunk";"hello world")];
.ut.match["metas: source JSON (source_id, source_name, source_type from chunkType) and the raw content_metadata"; {R[`metas] 0}; `source`content_metadata!(.j.j `source_id`source_name`source_type!("s1";"doc.pdf";"table"); "{\"page_number\":2}")];
.ut.match["two messages went to the GW: the search, then the content query"; {(count CALLS; CALLS[0;0]; CALLS[1;0])}; (2; `.api.searchVec; `.kxgw.query)];
.ut.match["the search request: real vector, the vectors role, hnsw0, n=k, an empty query text"; {CALLS[0;1]}; `vector`table`index`n`query!(0 1 0e; `vectors; `hnsw0; 2; "")];
.ut.match["the content query goes to the hdb tier with (table; hit ids; hit dates; collection)"; {q:CALLS[1;2]; (CALLS[1;1]; 1_q)}; (`hdb; (`content; ("c2";"c1";"c3"); enlist dt; `docs))];
.ut.match["the content query itself selects the hit rows of that collection and date"; {q:CALLS[1;2]; t:([] date:4#dt; sym:`docs`docs`other`docs; sourceType:`doc`doc`doc`img; vectorID:(enlist "c1"; enlist "c2"; enlist "c1"; enlist "c2"); content:("a";"b";"c";"d"); sourceID:4#enlist "s"; sourceURI:4#enlist "u"; chunkType:4#`para; page:1 2 3 4; metadata:4#enlist ""); r:q[0][t; q 2; q 3; q 4]; (r`content; cols r)}; (("a";"b"); `vectorID`content`sourceID`sourceURI`chunkType`page`metadata)];
.ut.match["k null -> 10; a float k is cast"; {CALLS::(); .rag.search["docs"; 0 1 0e; 0N; ()]; .rag.search["docs"; 0 1 0e; 5f; ()]; (CALLS[0;1;`n]; CALLS[2;1;`n])}; 10 5];
.ut.match["a float query vector is sent as reals"; {CALLS::(); .rag.search["docs"; 0 1 0f; 1; ()]; CALLS[0;1;`vector]}; 0 1 0e];
.ut.match["a hit whose content row lacks the id is dropped even when others match"; {CONTENT::1#CONTENT; r:.rag.search["docs"; 0 1 0e; 3; ()]; (r`ids; r`docs)}; (enlist "c1"; enlist "hello world")];

.ut.feature ".rag.search: refusals and every empty-hit path";
.ut.err["an unknown collection"; {.rag.search["other"; 0 1 0e; 2; ()]}; "Unknown collection"];
.ut.err["a metadata filter"; {.rag.search["docs"; 0 1 0e; 2; "{\"a\":1}"]}; "Metadata search filters are not supported by this adapter"];
.ut.match["the empty hit envelope"; {.rag.emptyHit}; `ids`distances`docs`metas!(();`real$();();())];
.ut.match["no gateway handle -> empty hit, nothing sent"; {.ingest.gw:{[] 0Ni}; CALLS::(); r:.rag.search["docs"; 0 1 0e; 2; ()]; .ingest.gw:{[] GWH}; (r; count CALLS)}; (.rag.emptyHit; 0)];
.ut.match["the search call fails -> empty hit, logged, the handle dropped for a redial"; {SEARCH::(); .ingest.gw:{[] GWDOWN}; d:DROPPED; LOGS::(); r:.rag.search["docs"; 0 1 0e; 2; ()]; .ingest.gw:{[] GWH}; (r; DROPPED-d; logged "rag.search .api.searchVec failed: gw down")}; (.rag.emptyHit; 1; 1b)];
.ut.match["the search answers no envelope"; {SEARCH::42; .rag.search["docs"; 0 1 0e; 2; ()]}; .rag.emptyHit];
.ut.match["an envelope without a result (the GW's error dict)"; {SEARCH::`error`msg!("bad";""); .rag.search["docs"; 0 1 0e; 2; ()]}; .rag.emptyHit];
.ut.match["a result that is not a table"; {SEARCH::`success`result`error!(0b; (); "no index"); .rag.search["docs"; 0 1 0e; 2; ()]}; .rag.emptyHit];
.ut.match["no hits"; {SEARCH::`success`result`error!(1b; ([] vectorID:(); date:`date$(); distance:`real$()); ""); .rag.search["docs"; 0 1 0e; 2; ()]}; .rag.emptyHit];
SEARCH:`success`result`error!(1b; ([] vectorID:("c2";"c1"); date:2#dt; distance:0.9 0.5e); "");
// D4 / D5 (fixed, reports/2026-11-17-coverage-defects-fix.md): a content join that fails — the
// call signals, or the GW returns its `error`msg!(text;detail) dict — keeps EVERY hit, with empty
// text and empty provenance (D4: the hits used to be filtered against the empty join and all
// dropped), and the one warning carries the GW's `error text, not its usually empty `msg (D5)
noProv:`source`content_metadata!("{}";"{}");
JOIN:([] vectorID:(enlist "c1"; enlist "c2"); content:("hello world";"second chunk"); sourceID:("s1";"s1"); sourceURI:("doc.pdf";"doc.pdf"); chunkType:`para`table; page:1 2; metadata:("{}";"{}"));
.ut.match["a content join that signals -> the hits come back without text/provenance, warned once with the signal text"; {.ingest.gw:{[] GWJOINFAIL}; LOGS::(); r:.rag.search["docs"; 0 1 0e; 2; ()]; .ingest.gw:{[] GWH}; (r; count LOGS; logged "rag.search content join failed (signalled: hdb gone) — returning hits without document text/provenance")}; (`ids`distances`docs`metas!(("c2";"c1"); 0.9 0.5e; ("";""); (noProv;noProv)); 1; 1b)];
.ut.match["the GW's error dict from the content join: hits kept, the warning shows its `error text"; {CONTENT::`error`msg!("tier down";""); LOGS::(); r:.rag.search["docs"; 0 1 0e; 2; ()]; (r`ids; r`docs; r`metas; logged "rag.search content join failed (tier down) — returning hits without document text/provenance")}; (("c2";"c1"); ("";""); (noProv;noProv); 1b)];
.ut.match["...and the `msg detail after it when the GW gives one"; {CONTENT::`error`msg!("HDB query failed";"nyi"); LOGS::(); r:.rag.search["docs"; 0 1 0e; 2; ()]; (r`ids; logged "rag.search content join failed (HDB query failed: nyi) — *")}; (("c2";"c1"); 1b)];
.ut.match["a non-table, non-dict answer from the join is rendered as is"; {CONTENT::42; LOGS::(); r:.rag.search["docs"; 0 1 0e; 2; ()]; (r`ids; logged "rag.search content join failed (42) — *")}; (("c2";"c1"); 1b)];
.ut.match["a join answering no rows (the content rows are gone) drops the hits, as before: the empty hit, nothing warned"; {CONTENT::0#JOIN; LOGS::(); r:.rag.search["docs"; 0 1 0e; 2; ()]; (r; count LOGS)}; (.rag.emptyHit; 0)];
.ut.match["gwErrText: error text, msg text, both, neither, not a dict"; {.ingest.i.gwErrText each (`error`msg!("err";""); `error`msg!("";"msg"); `error`msg!("err";"msg"); `error`msg!("";""); (enlist `x)!enlist 1; 42; (::))}; ("err"; "msg"; "err: msg"; "`error`msg!(\"\";\"\")"; "(,`x)!,1"; "42"; "::")];
.ut.match["joinRow: the row whose one-element vectorID list holds the id, :: when absent or the join is empty"; {(.rag.i.joinRow[JOIN;"c2"]`content; .rag.i.joinRow[JOIN;"zz"]; .rag.i.joinRow[.rag.emptyJoin;"c1"]; .rag.i.joinRow[0#JOIN;"c1"])}; ("second chunk"; (::); (::); (::))];
CONTENT:JOIN;

.ut.feature ".rag.getDocuments / .rag.getDocumentsWithMeta through the gateway";
.ut.match["getDocumentsWithMeta queries the hdb tier for the collection's doc rows and returns the table"; {CALLS::(); r:.rag.getDocumentsWithMeta "docs"; (CALLS[0;0]; CALLS[0;1]; 1_CALLS[0;2]; r~CONTENT)}; (`.kxgw.query; `hdb; (`content; `docs); 1b)];
.ut.match["its query: id, source, metadata of the doc rows of that collection"; {q:CALLS[0;2]; t:([] sym:`docs`docs`other; sourceType:`doc`img`doc; recordID:("r1";"r2";"r3"); sourceURI:("u1";"u2";"u3"); metadata:("m1";"m2";"m3")); q[0][t; q 2]}; ([] id:enlist "r1"; source:enlist "u1"; metadata:enlist "m1")];
.ut.match["getDocuments: the distinct sources"; {CALLS::(); .rag.getDocuments `docs; q:CALLS[0;2]; t:([] sym:`docs`docs`docs; sourceType:`doc`doc`doc; sourceURI:("u1";"u1";"u2")); q[0][t; q 2]}; ([] source:("u1";"u2"))];
.ut.match["a gateway failure -> an empty table, warned, the handle dropped"; {.ingest.gw:{[] GWDOWN}; d:DROPPED; LOGS::(); r:.rag.getDocuments "docs"; .ingest.gw:{[] GWH}; (r; DROPPED-d; logged "ingest gw query failed: gw down")}; (([]); 1; 1b)];
.ut.match["a non-table answer -> an empty table, warned"; {CONTENT::`error`msg!("x";""); LOGS::(); r:.rag.getDocuments "docs"; (r; logged "ingest gw query returned no table: *")}; (([]); 1b)];
.ut.match["no gateway -> an empty table"; {.ingest.gw:{[] 0Ni}; r:.rag.getDocuments "docs"; .ingest.gw:{[] GWH}; r}; ([])];
.ingest.dropGw:DG;

.ut.feature ".ingest.hdbTargets";
.ut.match["-hdbPort with -hdbHost: the two lists"; {CLI_ARGS::`procName`hdbPort`hdbHost!(enlist "X"; ("45001";"45002"); ("h1";"h2")); .ingest.hdbTargets[]}; (("h1";"h2"); ("45001";"45002"))];
.ut.match["-hdbPort alone: localhost for every port"; {CLI_ARGS::`procName`hdbPort!(enlist "X"; ("45001";"45002")); .ingest.hdbTargets[]}; (("localhost";"localhost"); ("45001";"45002"))];
.ut.match["no -hdbPort: HDB_PORT is the single fallback"; {CLI_ARGS::(enlist `procName)!enlist enlist "X"; setenv[`HDB_PORT; "45003"]; r:.ingest.hdbTargets[]; setenv[`HDB_PORT; ""]; r}; (enlist "localhost"; enlist "45003")];
.ut.match["nothing configured: no targets"; {CLI_ARGS::(enlist `procName)!enlist enlist "X"; setenv[`HDB_PORT; ""]; .ingest.hdbTargets[]}; (();())];

.ut.feature ".ingest.i.refreshOne: disarm the query timeout, refresh, restore";
CALLS2:();
// a lambda HDB handle: the probe string answers whether .hdb.tmo exists; the sync messages are recorded
mkHdb:{[hasTmo;onRefresh] {[hasTmo;onRefresh;m] CALLS2::CALLS2,enlist m; $[10h=type m; hasTmo; `.hdb.refresh~first m; onRefresh[]; `ok]}[hasTmo;onRefresh]};
conn:{[h] `port`h`writer!("45001"; h; 1b)};
.ut.match["with .hdb.tmo: probe, disarm, refresh, restore; returns 1b"; {CALLS2::(); r:.ingest.i.refreshOne conn mkHdb[1b; {`ok}]; (r; 1_CALLS2)}; (1b; ((`.hdb.tmo.disarm;`); (`.hdb.refresh;`); (`.hdb.tmo.restore;`)))];
.ut.true["the probe asks for .hdb.tmo and .hdb.tmo.disarm"; {.ut.like[first CALLS2; "*`tmo in key `.hdb*`disarm in key `.hdb.tmo*"]}];
.ut.match["without .hdb.tmo: just the refresh"; {CALLS2::(); r:.ingest.i.refreshOne conn mkHdb[0b; {`ok}]; (r; 1_CALLS2)}; (1b; enlist (`.hdb.refresh;`))];
.ut.match["a refresh that reports (`error; text): 0b, logged, the timeout restored first"; {CALLS2::(); LOGS::(); r:.ingest.i.refreshOne conn mkHdb[1b; {(`error;"partition missing")}]; (r; last CALLS2; logged "ingest refresh call failed: refresh: partition missing")}; (0b; (`.hdb.tmo.restore;`); 1b)];
.ut.match["a refresh that signals: 0b, logged"; {LOGS::(); r:.ingest.i.refreshOne conn mkHdb[1b; {'"timeout"}]; (r; logged "ingest refresh call failed: refresh: timeout")}; (0b; 1b)];
.ut.match["a probe that signals counts as no .hdb.tmo"; {CALLS2::(); r:.ingest.i.refreshOne conn {[m] CALLS2::CALLS2,enlist m; $[10h=type m; '"nope"; `ok]}; (r; 1_CALLS2)}; (1b; enlist (`.hdb.refresh;`))];

.ut.feature ".ingest.refreshHDBs: the fan-out's guards (no handle can be injected: hopen is real)";
.ut.match["no targets: warned, nothing done"; {CLI_ARGS::(enlist `procName)!enlist enlist "X"; setenv[`HDB_PORT; ""]; LOGS::(); REFRESH[]; logged "ingest refresh: no HDB targets configured (-hdbPort / HDB_PORT)"}; 1b];
.ut.match["every target unreachable: each warned, then no writer -> refused, readers untouched"; {CLI_ARGS::`procName`hdbPort!(enlist "X"; ("45498";"45499")); LOGS::(); REFRESH[]; (logged "*ingest refresh: HDB localhost:45498 unreachable*"; logged "*ingest refresh: HDB localhost:45499 unreachable*"; logged "ingest refresh: no vector WRITER reachable — NOT refreshing readers*")}; 111b];
.ut.skip["writer-first ordering with live HDB handles"; "needs real HDB processes (hopen inside .ingest.refreshHDBs cannot be stubbed): covered by the doc-ingest e2e suite"];
