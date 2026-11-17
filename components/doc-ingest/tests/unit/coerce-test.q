// components/doc-ingest/tests/unit/coerce-test.q — the pure parts of src/ingest.q, loaded BY
// DEFINITION (the script is a listener process that connects at load): the value-coercion
// helpers shared by the q-client and PyKX marshalling paths (.ingest.asStr / .toSym / .mval /
// .pj / .sf / .lf / .i.normaliseIds), the tokenizer wrapper with a stubbed encoder, pykx.q
// resolution, the collection catalogue (.rag.createCollection rules, persistence) and the
// fixed .rag.* answers. Disk I/O goes to the suite's scratch dir.
// Run through: q tests/unit/run-unit.q -suite coerce -q
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x}; .log.error:{[x] LOGS,:enlist x};
tmp:.ut.tmpdir[];
HDB_DIR:hsym `$tmp,"/hdb"; system"mkdir -p ",tmp,"/hdb";
EMBED_DIMS:3; EMBED_METRIC:`CS; EMBED_MODEL:`$"test-model";
.ut.loadDefs["components/doc-ingest/src/ingest.q";
    `.ingest.tok.enabled`.ingest.tok.f`.ingest.tok.pykxq`.ingest.tokenize,
    `.ingest.asStr`.ingest.toSym`.ingest.mval`.ingest.pj`.ingest.sf`.ingest.lf`.ingest.i.parseLong`.ingest.i.normaliseIds,
    `.ingest.collections`.ingest.catalogueReadOnly`.ingest.i.isCatalogue`.ingest.saveCollections`.ingest.loadCollections,      / catalogueDir/File are set below (defined with a space before ':' in the source)
    `.rag.ping`.rag.collectionExists`.rag.listCollections`.rag.createCollection`.rag.getMetadataSchema`.rag.addMetadataSchema,
    `.rag.deleteDocumentsByMeta`.rag.rehydrate`.rag.emptyHit];

.ut.feature ".ingest.asStr";
.ut.match["string -> itself"; {.ingest.asStr "abc"}; "abc"];
.ut.match["char atom -> one-char string"; {.ingest.asStr "a"}; enlist "a"];
.ut.match["symbol -> string (PyKX str)"; {.ingest.asStr `doc1}; "doc1"];
.ut.match["symbol list -> space-joined"; {.ingest.asStr `a`b}; "a b"];
.ut.match["(::) -> empty"; {.ingest.asStr (::)}; ""];
.ut.match["long -> text"; {.ingest.asStr 42}; "42"];
.ut.match["anything else -> .Q.s1"; {.ingest.asStr 1.5}; "1.5"];
.ut.match["empty string stays empty"; {.ingest.asStr ""}; ""];

.ut.feature ".ingest.toSym";
.ut.match["string -> symbol"; {.ingest.toSym "docs"}; `docs];
.ut.match["char atom -> symbol"; {.ingest.toSym "d"}; `d];
.ut.match["symbol -> itself"; {.ingest.toSym `docs}; `docs];
.ut.match["other -> symbol of its text"; {.ingest.toSym 7}; `7];

.ut.feature ".ingest.mval (metadata field as string)";
.ut.match["symbol-keyed dict, symbol key"; {.ingest.mval[`source`other!("{}";"x"); `source]}; "{}"];
.ut.match["the value is coerced with asStr"; {.ingest.mval[(enlist `page)!enlist 3; `page]}; enlist "3"];
.ut.match["a missing key -> empty"; {.ingest.mval[(enlist `source)!enlist "{}"; `nope]}; ""];
.ut.match["a non-dict -> empty"; {.ingest.mval["not a dict"; `source]}; ""];
// D2 (fixed): the string-key fallback re-cast the key to a SYMBOL (`$string k) and looked that
// up again, so a string-keyed metadata dict always read as "". Keys and k are now compared as
// symbols whichever form each arrives in, so the documented "symbol or string key" holds.
.ut.match["string-keyed dict (PyKX) with the matching symbol key (D2)"; {.ingest.mval[(enlist "source")!enlist "{}"; `source]}; "{}"];
.ut.match["(D2) string-keyed dict, string key"; {.ingest.mval[("source";"other")!("{}";"xy"); "other"]}; "xy"];
.ut.match["(D2) symbol-keyed dict, string key"; {.ingest.mval[`source`other!("{}";"x"); "source"]}; "{}"];
.ut.match["(D2) a missing key in a string-keyed dict -> empty"; {.ingest.mval[(enlist "source")!enlist "{}"; `nope]}; ""];
.ut.match["(D2) a one-char string key is matched too"; {.ingest.mval[(enlist enlist "k")!enlist 7; `k]}; enlist "7"];

.ut.feature ".ingest.pj / .sf / .lf";
.ut.match["pj: JSON text -> dict"; {.ingest.pj "{\"a\":1,\"b\":\"xy\"}"}; `a`b!(1f;"xy")];
.ut.match["pj: invalid JSON -> empty dict"; {.ingest.pj "{not json"}; ()!()];
.ut.match["pj: a symbol is stringified first"; {.ingest.pj `$"{\"a\":1}"}; (enlist `a)!enlist 1f];
.ut.match["pj: a number is stringified and parsed as JSON (42 -> 42f), not an empty dict"; {.ingest.pj 42}; 42f];
.ut.match["pj: (::) -> empty dict"; {.ingest.pj (::)}; ()!()];
.ut.match["sf: string field"; {.ingest.sf[(enlist `source_id)!enlist "s1"; `source_id]}; "s1"];
.ut.match["sf: symbol field"; {.ingest.sf[(enlist `type)!enlist `para; `type]}; "para"];
.ut.match["sf: other field -> .Q.s1"; {.ingest.sf[(enlist `n)!enlist 2f; `n]}; "2f"];
.ut.match["sf: missing -> empty"; {.ingest.sf[(enlist `a)!enlist "x"; `b]}; ""];
// D3 (fixed): `if[not (99h=type d) and f in key d; :""]` was not short-circuit, so a non-dict
// argument reached `key d` and signalled 'type. The guards are nested now: "" / 0Nj as documented.
.ut.match["sf: non-dict -> empty (D3)"; {.ingest.sf[3; `b]}; ""];
.ut.match["sf on a string -> empty"; {.ingest.sf["xx"; `b]}; ""];
.ut.match["(D3) sf on (::), a table and a symbol -> empty, no signal"; {.ingest.sf[;`b] each ((::); ([] b:1 2); `b)}; ("";"";"")];
.ut.match["lf: float (JSON number) -> long"; {.ingest.lf[(enlist `page_number)!enlist 3f; `page_number]}; 3];
.ut.match["lf: long -> long"; {.ingest.lf[(enlist `page_number)!enlist 3; `page_number]}; 3];
.ut.match["lf: missing -> null"; {.ingest.lf[()!(); `page_number]}; 0N];
.ut.match["lf: non-dict -> null (D3)"; {.ingest.lf[3; `page_number]}; 0N];
.ut.match["(D3) lf on (::), a string and a table -> null, no signal"; {.ingest.lf[;`page_number] each ((::); "xx"; ([] page_number:1 2))}; 0N 0N 0N];
.ut.match["lf: a symbol value is bad -> null"; {.ingest.lf[(enlist `page_number)!enlist `x; `page_number]}; 0N];
// D1 (fixed): "j"$ on text was a per-character ASCII cast, so a page number that arrived as the
// text "3" read as 51 and "many" as 109 97 110 121. Text is parsed now ("J"$, then "F"$ for a
// decimal spelling); non-numeric text is the null. JSON numbers still arrive as floats (above).
.ut.match["(D1) lf: numeric text is parsed, not cast per character"; {.ingest.lf[(enlist `page_number)!enlist enlist "3"; `page_number]}; 3];
.ut.match["(D1) lf: multi-digit text"; {.ingest.lf[(enlist `page_number)!enlist "42"; `page_number]}; 42];
.ut.match["(D1) lf: non-numeric text is the null, not ASCII codes"; {.ingest.lf[(enlist `page_number)!enlist "many"; `page_number]}; 0N];
.ut.match["(D1) lf: a decimal spelling is rounded to a long"; {.ingest.lf[(enlist `page_number)!enlist "3.0"; `page_number]}; 3];
.ut.match["(D1) lf: empty text and blanks are the null"; {{.ingest.lf[(enlist `page_number)!enlist x; `page_number]} each (""; "  ")}; 0N 0N];
.ut.match["(D1) lf: a char atom (one-char text) parses"; {.ingest.lf[(enlist `page_number)!enlist "7"; `page_number]}; 7];
.ut.match["(D1) lf: a negative and a padded number"; {{.ingest.lf[(enlist `page_number)!enlist x; `page_number]} each ("-2"; " 12 ")}; -2 12];
.ut.match["(D1) parseLong on its own: 3, 3.0, many, empty"; {.ingest.i.parseLong each (enlist "3"; "3.0"; "many"; "")}; 3 3 0N 0N];

.ut.feature ".ingest.i.normaliseIds";
.ut.match["a list of strings is returned as strings"; {.ingest.i.normaliseIds ("aa";"bb")}; ("aa";"bb")];
.ut.match["symbols are stringified"; {.ingest.i.normaliseIds `a`b}; (enlist "a";enlist "b")];
.ut.err["a single string is not a list of ids"; {.ingest.i.normaliseIds "abc"}; "IDs must be a list, not a single string"];
.ut.err["an empty id"; {.ingest.i.normaliseIds ("a";"")}; "Empty record ID"];
.ut.err["duplicate ids in one batch"; {.ingest.i.normaliseIds ("aa";"bb";"aa")}; "Duplicate record IDs in batch"];

.ut.feature ".ingest.tokenize";
.ut.match["disabled -> empty long!long"; {.ingest.tok.enabled:0b; .ingest.tokenize "hello world"}; (`long$())!`long$()];
// the PyKX wrapper is indexed with ` to convert to q: the stub returns a dict with that key
py:{[r] (enlist `)!enlist r};
.ut.match["enabled: the encoder's (ids; counts) become a long!long dictionary"; {.ingest.tok.enabled:1b; .ingest.tok.f:{[t] py (101 7 33; 2 1 1)}; .ingest.tokenize "hello world"}; 101 7 33!2 1 1];
.ut.match["floats from Python are cast to longs"; {.ingest.tok.f:{[t] py (101 7f; 2 1f)}; .ingest.tokenize "x"}; 101 7!2 1];
.ut.match["the raw text is passed to the encoder"; {.ingest.tok.f:{[t] SEEN::t; py (enlist 1;enlist 1)}; .ingest.tokenize "some text"; SEEN}; "some text"];
.ut.match["an encoder failure is logged and yields an empty bag"; {.ingest.tok.f:{[t] '"python died"}; n:count LOGS; r:.ingest.tokenize "x"; (r; count[LOGS]>n)}; ((`long$())!`long$(); 1b)];
.ut.match["an empty encoding is an empty bag"; {.ingest.tok.f:{[t] py ()}; .ingest.tokenize "x"}; (`long$())!`long$()];
.ingest.tok.enabled:0b;

.ut.feature ".ingest.tok.pykxq";
.ut.match["PYKX_Q wins"; {setenv[`PYKX_Q; "/opt/pykx/pykx.q"]; r:.ingest.tok.pykxq[]; setenv[`PYKX_Q; ""]; r}; "/opt/pykx/pykx.q"];
.ut.match["nothing set -> pykx.q from QHOME"; {setenv[`PYKX_Q; ""]; setenv[`INGEST_PYTHON; ""]; .ingest.tok.pykxq[]}; "pykx.q"];
.ut.match["INGEST_PYTHON pointing nowhere falls back"; {setenv[`INGEST_PYTHON; tmp,"/no/python"]; r:.ingest.tok.pykxq[]; setenv[`INGEST_PYTHON; ""]; r}; "pykx.q"];

.ut.feature "collection catalogue";
.ingest.catalogueDir:.Q.dd[HDB_DIR; `ingestState];
.ingest.catalogueFile:.Q.dd[.ingest.catalogueDir; `collections];
.ut.match["empty at start"; {.rag.listCollections[]}; `symbol$()];
.ut.match["ping"; {.rag.ping[]}; `pong];
.ut.match["createCollection registers and returns the index type"; {.rag.createCollection["docs"; 3; (); "hnsw"; "CS"]}; `hnsw];
.ut.match["listed, with the deployment's dim / metric / index"; {exec name, dim, metric, indexType from .ingest.collections}; `name`dim`metric`indexType!(enlist `docs; enlist 3; enlist `CS; enlist `hnsw)];
.ut.true["collectionExists accepts a string or a symbol"; {(.rag.collectionExists "docs") and .rag.collectionExists `docs}];
.ut.false["an unknown collection"; {.rag.collectionExists "other"}];
.ut.match["re-creating the SAME collection is fine (the reference's keyed-lookup bug)"; {.rag.createCollection[`docs; 3; (); "hnsw"; "CS"]}; `hnsw];
.ut.match["dim 0 / null mean the deployment's EMBED_DIMS"; {(.rag.createCollection[`docs; 0; (); ""; ""]; .rag.createCollection[`docs; 0N; (); ""; ""]; exec dim from .ingest.collections)}; (`hnsw; `hnsw; enlist 3)];
.ut.match["empty index type / metric mean the deployment's"; {.rag.createCollection[`docs; 3; (); ""; ""]; exec metric from .ingest.collections}; enlist `CS];
.ut.err["a second collection is refused"; {.rag.createCollection[`other; 3; (); "hnsw"; "CS"]}; "This adapter supports one collection per deployment"];
.ut.err["a dim mismatch"; {.rag.createCollection[`docs; 4; (); "hnsw"; "CS"]}; "createCollection_dim_mismatch"];
.ut.err["server-side metadata schemas are not supported"; {.rag.createCollection[`docs; 3; enlist "x"; "hnsw"; "CS"]}; "Server-side metadata schemas are not supported"];
.ut.err["only hnsw"; {.rag.createCollection[`docs; 3; (); "ivf"; "CS"]}; "Only the configured HNSW index is supported by this adapter"];
.ut.err["the metric must match EMBED_METRIC"; {.rag.createCollection[`docs; 3; (); "hnsw"; "L2"]}; "Collection metric must match EMBED_METRIC"];
.ut.true["the catalogue is persisted under <HDB_DIR>/ingestState (never a bare file at the HDB root)"; {(not ()~key .ingest.catalogueFile) and (key HDB_DIR)~enlist `ingestState}];
.ut.match["loadCollections restores it"; {.ingest.collections:0#.ingest.collections; .ingest.loadCollections[]; .rag.listCollections[]}; enlist `docs];
.ut.match["loadCollections with no file is a no-op"; {f:.ingest.catalogueFile; .ingest.catalogueFile:hsym `$tmp,"/nope"; .ingest.loadCollections[]; .ingest.catalogueFile:f; .rag.listCollections[]}; enlist `docs];
.ut.match["a corrupt catalogue file is logged, not fatal"; {f:.ingest.catalogueFile; bad:hsym `$tmp,"/bad"; bad 0: enlist "junk"; .ingest.catalogueFile:bad; n:count LOGS; .ingest.loadCollections[]; .ingest.catalogueFile:f; count[LOGS]>n}; 1b];

// The guard: a load that fails (unreadable file, or a file holding something that is not a
// catalogue) makes the catalogue read-only, so the next save (createCollection) cannot replace
// the persisted file with the near-empty in-memory table. A good load, or no file, clears it.
.ut.feature "catalogue guard: a failed load never lets a save overwrite the persisted file";
good:.ingest.catalogueFile;                                 / persisted above, holds `docs
goodDir:.ingest.catalogueDir;
bad:hsym `$tmp,"/bad";                                      / the text file from the assertion above
wrong:hsym `$tmp,"/wrong"; wrong set 1 2 3;                 / a q object that is not a catalogue
reset:{[] .ingest.catalogueFile:good; .ingest.catalogueDir:goodDir; .ingest.collections:0#.ingest.collections; .ingest.loadCollections[]};
// (list literals evaluate right to left: sequence the side effects into named results first)
.ut.match["a good load returns 1b and leaves the catalogue writable"; {r:reset[]; (r; .ingest.catalogueReadOnly; .rag.listCollections[])}; (1b; 0b; enlist `docs)];
.ut.match["isCatalogue: the catalogue shape, and nothing else"; {.ingest.i.isCatalogue each (.ingest.collections; 0#.ingest.collections; 1 2 3; ()!(); ([] name:`a`b); `a`b!1 2; "junk")}; 1100000b];
.ut.match["an unreadable file: load returns 0b, the table stays empty, the catalogue is READ-ONLY"; {reset[]; .ingest.collections:0#.ingest.collections; .ingest.catalogueFile:bad; r:.ingest.loadCollections[]; (r; count .ingest.collections; .ingest.catalogueReadOnly)}; (0b; 0; 1b)];
.ut.true["the failed load is logged as an error naming the file and READ-ONLY"; {any .ut.like[;"*failed to load persisted collection catalogue*",(1_string bad),"*READ-ONLY*"] each LOGS}];
.ut.match["createCollection still registers in memory while read-only"; {.rag.createCollection["docs"; 3; (); "hnsw"; "CS"]}; `hnsw];
.ut.match["...and the collection is served from memory"; {.rag.listCollections[]}; enlist `docs];
.ut.match["the save was refused (0b) and the file is untouched"; {s:.ingest.saveCollections[]; (s; read0 bad)}; (0b; enlist "junk")];
.ut.true["the refused save is logged as an error (NOT persisting, in memory only)"; {any .ut.like[;"*NOT persisting the collection catalogue*in memory only*"] each LOGS}];
.ut.match["a file holding a non-catalogue q object is refused the same way"; {.ingest.collections:0#.ingest.collections; .ingest.catalogueFile:wrong; r:.ingest.loadCollections[]; .rag.createCollection["docs"; 3; (); "hnsw"; "CS"]; s:.ingest.saveCollections[]; (r; .ingest.catalogueReadOnly; s; get wrong)}; (0b; 1b; 0b; 1 2 3)];
.ut.true["the non-catalogue reason names the type"; {any .ut.like[;"*not a collection catalogue (type *"] each LOGS}];
.ut.match["recovery: a readable file loads, clears the flag and saves succeed again"; {r:reset[]; (r; .ingest.catalogueReadOnly; .ingest.saveCollections[])}; (1b; 0b; 1b)];
.ut.match["a fresh root (no file) is writable: load 1b, save 1b creates the file"; {.ingest.catalogueDir:hsym `$tmp,"/fresh/ingestState"; .ingest.catalogueFile:.Q.dd[.ingest.catalogueDir; `collections]; r:.ingest.loadCollections[]; s:.ingest.saveCollections[]; (r; .ingest.catalogueReadOnly; s; (get .ingest.catalogueFile)~.ingest.collections)}; (1b; 0b; 1b; 1b)];
.ut.true["a save never writes the file in place (temp file + rename)"; {.ingest.saveCollections[]; not (`$"collections.tmp") in key .ingest.catalogueDir}];
reset[];

.ut.feature "fixed .rag.* answers";
.ut.match["getMetadataSchema is empty"; {.rag.getMetadataSchema `docs}; ""];
.ut.err["addMetadataSchema is unsupported"; {.rag.addMetadataSchema[`docs; "{}"]}; "Server-side metadata schemas are not supported"];
.ut.err["deleteDocumentsByMeta needs the application workflow"; {.rag.deleteDocumentsByMeta[`docs; ()]}; "Document deletion requires an application reconciliation workflow"];
.ut.match["rehydrate is a no-op (0)"; {.rag.rehydrate[]}; 0];
.ut.match["the empty hit envelope"; {.rag.emptyHit}; `ids`distances`docs`metas!(();`real$();();())];
// .rag.search's failure path only (the sweep of the D3 shape): a failed .api.searchVec call
// leaves res as (::), and `(99h=type res) and `result in key res` evaluated `key (::)`, a 'type.
// The GW handle is a lambda that signals; the search is otherwise unreachable without a stack.
.ut.loadDefs["components/doc-ingest/src/ingest.q"; enlist `.rag.search];
.ingest.vectors:`vectors; .ingest.content:`content;
.ingest.gw:{[] {[q] '"gw down"}}; .ingest.dropGw:{[] DROPPED::1b}; DROPPED:0b;
.ut.match["a failed .api.searchVec call returns the empty hit envelope, not a 'type (the GW handle is dropped, the failure logged)"; {LOGS::(); r:.rag.search[`docs; 1 0 0e; 0N; ()]; (r; DROPPED; any .ut.like[;"*rag.search .api.searchVec failed*gw down*"] each LOGS)}; (.rag.emptyHit; 1b; 1b)];
.ingest.gw:{[] {[q] `error`msg!("boom";"")}};
.ut.match["an error envelope from the GW (no `result) is the empty hit too"; {.rag.search[`docs; 1 0 0e; 0N; ()]}; .rag.emptyHit];
.ingest.gw:{[] 0Ni};
.ut.match["no GW handle: the empty hit"; {.rag.search[`docs; 1 0 0e; 0N; ()]}; .rag.emptyHit];
.ut.skip[".rag.insert / .rag.search (hit path) / HDB refresh"; "need the gateway, HDBs and the splay writers end to end: covered by the doc-ingest e2e suite"];
