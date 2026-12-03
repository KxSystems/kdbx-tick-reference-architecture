// components/doc-ingest/src/ingest.q — INGEST: document ingest listener (NVIDIA .rag.* q-IPC protocol)
//
// Accepts documents from an external RAG pipeline (createCollection, insert, search,
// listCollections, getDocuments*, explicit errors for the unsupported operations), tokenizes
// each chunk on write with the embedding model's own tokenizer (pykx + transformers, best
// effort), writes content THEN vectors into today's partitions through the batch-ingest splay
// primitives, and tells every HDB to refresh incrementally — the vector writer first, readers
// only after the writer succeeded. Searches are forwarded to the gateway's .api.searchVec and
// joined back to content for text and provenance.
//
// q components/doc-ingest/src/ingest.q -p $INGEST_PORT -hdbDir $HDB_DIR -schemaDir $SCHEMA_DIR
//     -gwPort $GW_PORT [-gwHost h] -hdbPort p [p ...] [-hdbHost h [h ...]] -procName INGEST
// Env: EMBED_MODEL EMBED_DIMS EMBED_METRIC (dual-mode), INGEST_TOKENIZE, INGEST_PYTHON, PYKX_Q.
//
// Carried from the dual-mode reference ingest.q with these changes: paths resolve from RA_HOME /
// RA_CORE, the role tables come from .catalog.roles (`content / `vectors), the splay primitives
// come from components/batch-ingest/utils/hdbwrite.q, HDBs are refreshed through the core's
// .hdb.refresh with the -T disarm protocol and probed through .hdb.capability`vectorWriter, the
// GW handle is released through the .hooks.pc chain, pykx.q is located from INGEST_PYTHON /
// PYKX_Q, and the vectors-write error text reports the id range once (minor fix M1).

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";
.ra.load "components/batch-ingest/utils/hdbwrite.q";

.log.info["Initialising document ingest (.rag.*) listener"];

// ── Config ────────────────────────────────────────────────────────────────
HDB_DIR     :hsym `$$[`hdbDir in key CLI_ARGS; first CLI_ARGS[`hdbDir]; getenv `HDB_DIR];
GW_PORT     :$[`gwPort in key CLI_ARGS; first CLI_ARGS[`gwPort]; getenv `GW_PORT];
GW_HOST     :.cli.host`gwHost;
EMBED_MODEL :`$getenv `EMBED_MODEL;
EMBED_DIMS  :"J"$getenv `EMBED_DIMS;
EMBED_METRIC:`$getenv `EMBED_METRIC;
INGEST_TOKENIZE:$[0<count getenv`INGEST_TOKENIZE; 1=first "J"$getenv`INGEST_TOKENIZE; 1b];

if[()~key HDB_DIR; .ra.fatal["HDB dir not found: ",1_string HDB_DIR]];
if[null EMBED_DIMS; .ra.fatal["EMBED_DIMS is unset or non-numeric (dual-mode component.env sets it)"]];
if[null EMBED_METRIC; .ra.fatal["EMBED_METRIC is unset (dual-mode component.env sets it)"]];
if[0=count GW_PORT; .ra.fatal["GW port unknown: pass -gwPort or set GW_PORT"]];

// Schemas (SCHEMA_DIR may be a colon-separated list; dual-mode appends its role tables)
.main.loadDir["Schema"; $[`schemaDir in key CLI_ARGS; first CLI_ARGS[`schemaDir]; getenv`SCHEMA_DIR]];
.catalog.checkSchemas[tables`.];
.ingest.content:.catalog.roles`content;
.ingest.vectors:.catalog.roles`vectors;
if[any null (.ingest.content;.ingest.vectors); .ra.fatal["doc-ingest: .catalog.roles`content / `vectors are not set — is the dual-mode component attached (catalog-ext.q early extension)?"]];
if[not all (.ingest.content;.ingest.vectors) in tables`.; .ra.fatal["doc-ingest: content/vectors role tables not loaded from SCHEMA_DIR"]];

// ── Ownership (writer role `ingest) ───────────────────────────────────────
// This process owns the content and vectors role tables (src/catalog-ext.q claims them, in
// every process). It refuses to start when the catalog says otherwise — the claim was not
// loaded, or another role claims the tables — instead of failing at the first insert. Every
// write is checked again (.hdbw.savePart -> .part.check). The first write of a date, and a
// write over a stub, are built aside and renamed in; later writes append in place.
.part.setRole`ingest;
{[t] if[not `ingest~o:.catalog.owner t;
    .ra.fatal["doc-ingest: table ",string[t]," is owned by the writer role [",string[o],"], not [ingest]: load components/doc-ingest/src/catalog-ext.q as an early extension (RA_EXT_ALL / -extAll; the launcher's env hook does), and check that no other role claims it"]]
 } each (.ingest.content;.ingest.vectors);
@[.part.ensureSym; HDB_DIR; {[e] .ra.fatal["doc-ingest: cannot create the HDB sym file under ",(1_string HDB_DIR),": ",e]}];
// Builds a dead writer left under <HDB_DIR>/stage$ are removed (every writer sweeps at start;
// a live build, and another host's recent one, are kept: .part.sweep)
@[.part.sweep[;.part.staleMin]; HDB_DIR; {[e] .log.warn["Could not sweep abandoned builds under stage$: ",e]}];

// ── Tokenizer (pykx + transformers), best effort ─────────────────────────
// Mirrors the offline producer's tokenization (same model tokenizer, add_special_tokens=False)
// so ingested chunks land token-aligned with the enrichment pipeline's token bags. The encode
// helper is defined inside Python so the kwarg stays natural; raw q strings are passed (the
// helper decodes bytes) so document text is never interned into the sym pool.
.ingest.tok.enabled:0b;
.ingest.tok.f:(::);

// Locate pykx.q: PYKX_Q (explicit) > the pykx package inside INGEST_PYTHON > $QHOME/pykx.q
.ingest.tok.pykxq:{[]
    if[count p:getenv`PYKX_Q; :p];
    if[count py:getenv`INGEST_PYTHON;
        if[not ()~key hsym `$py;
            setenv[`PYKX_EXECUTABLE; py];
            r:@[{system x}; py," -c \"import pykx,os;print(os.path.join(os.path.dirname(pykx.__file__),'pykx.q'))\" 2>/dev/null"; {()}];
            if[count r; :first r]]];
    "pykx.q"
 };

.ingest.tok.init:{[]
    if[not INGEST_TOKENIZE; .log.info["INGEST_TOKENIZE=0 — dense-only ingest (token bags empty)"]; :()];
    if[null EMBED_MODEL; .log.warn["EMBED_MODEL unset — ingesting dense-only (token bags empty)"]; :()];
    ok:@[{
        pq:.ingest.tok.pykxq[];
        .log.info[("Loading pykx from [%s]"; pq)];
        system"l ",pq;
        .pykx.pyexec"import collections, builtins";
        .pykx.pyexec"from transformers import AutoTokenizer as _KDBX_AT";
        .pykx.pyexec"_kdbx_tok=_KDBX_AT.from_pretrained('",string[EMBED_MODEL],"',trust_remote_code=True)";
        .pykx.pyexec"def _kdbx_encode(t):\n",
            "    if isinstance(t,(bytes,bytearray)): t=t.decode('utf-8','replace')\n",
            "    elif not isinstance(t,str): t=bytes(t).decode('utf-8','replace')\n",
            "    ids=_kdbx_tok(t, add_special_tokens=False)['input_ids']\n",
            "    c=collections.Counter(ids)\n",
            "    return [list(c.keys()), list(c.values())]";
        .pykx.pyexec"builtins._kdbx_encode=_kdbx_encode";
        .ingest.tok.f:(.pykx.import`builtins)[`:_kdbx_encode];
        1b
      }; ::; {[e] .log.warn["tokenizer init failed — ingesting dense-only (token bags empty): ",e,
                "  (needs pykx.q loadable by q and a Python with pykx + transformers: INGEST_PYTHON / PYKX_Q)"]; 0b}];
    .ingest.tok.enabled:ok;
    if[ok; .log.info[("tokenizer ready: %s"; string EMBED_MODEL)]];
 };

// One chunk text -> (`long$tokenID)!(`long$count), the shape of a vectors.tokens cell
.ingest.tokenize:{[txt]
    if[not .ingest.tok.enabled; :(`long$())!`long$()];
    r:@[{(.ingest.tok.f x)`}; txt; {[e] .log.warn["tokenize failed for a chunk: ",e]; ()}];
    if[0=count r; :(`long$())!`long$()];
    (`long$r 0)!`long$r 1
 };

// ── Value coercion helpers (q-client and PyKX marshalling) ───────────────
.ingest.asStr:{[x]
    t:type x;
    $[10h=t;   x;                 / char vector
      -10h=t;  enlist x;          / char atom
      -11h=t;  string x;          / symbol atom (PyKX str -> symbol)
      11h=t;   " " sv string x;   / symbol vector (rare)
      x~(::);  "";
      -7h=t;   string x;          / long atom
               .Q.s1 x] };
.ingest.toSym:{[x] $[10h=abs type x; `$x; -11h=type x; x; `$string x]};
.ingest.mval:{[m;k]                                     / value for key k (symbol or string key), as a string
    if[not 99h=type m; :""];
    // keys arrive as symbols (q client) or strings (PyKX): both the dict's keys and k are
    // compared as symbols (D2: the string-key fallback re-cast k to a symbol and looked THAT
    // up again, so a string-keyed dict always read as "")
    ks:key m; ks:$[11h=type ks; ks; `$.ingest.asStr each ks];
    i:ks?.ingest.toSym k;
    $[i<count ks; .ingest.asStr (value m) i; ""]
 };
.ingest.pj:{[s] s:.ingest.asStr s; $[10h=type s; @[.j.k; s; ()!()]; ()!()]};   / JSON string -> dict (empty on failure)
// sf / lf: the guards are nested, not `and`: q's `and` evaluates both sides, so a non-dict
// reached `key d` and signalled 'type instead of returning "" / 0Nj (D3)
.ingest.sf:{[d;f]                                       / dict field as string
    if[not 99h=type d; :""];
    if[not f in key d; :""];
    v:d f; $[10h=abs type v; v; -11h=type v; string v; .Q.s1 v]
 };
.ingest.lf:{[d;f]                                       / dict field as long (0Nj if absent or bad)
    if[not 99h=type d; :0Nj];
    if[not f in key d; :0Nj];
    v:d f;
    // text is PARSED, never cast per character ("j"$"3" was 51 and "j"$"many" its codes, D1)
    $[10h=abs type v; .ingest.i.parseLong v; @[{"j"$x}; v; 0Nj]]
 };
.ingest.i.parseLong:{[s] s:(),s; r:"J"$s; $[null r; "j"$"F"$s; r]};   / "3" -> 3, "3.0" -> 3, "many" -> 0Nj
.ingest.i.normaliseIds:{[ids]
    if[10h=type ids; '"IDs must be a list, not a single string"];
    texts:.ingest.asStr each ids;
    if[any 0=count each texts; '"Empty record ID"];
    if[count[texts]<>count distinct texts; '"Duplicate record IDs in batch"];
    texts
 };

// ── Collection catalogue ─────────────────────────────────────────────────
// Persisted so it survives a restart. It lives one level UNDER HDB_DIR in a directory whose
// name is not a partition value, never as a bare file at the HDB root: the HDB's `\l <hdbDir>`
// parses any top-level file it does not recognise as a q script.
.ingest.collections:([name:`symbol$()] dim:`long$(); metric:`symbol$(); indexType:`symbol$(); created:`timestamp$());
.ingest.catalogueDir :.Q.dd[HDB_DIR; `ingestState];
.ingest.catalogueFile:.Q.dd[.ingest.catalogueDir; `collections];

// The persisted file is never replaced by a table that was not loaded from it. A load that FAILS
// (the file exists but cannot be read, or holds something that is not a catalogue) leaves the
// in-memory table empty and marks the catalogue READ-ONLY for this run: .ingest.saveCollections
// refuses and logs an error, so the next createCollection cannot overwrite the persisted
// catalogue with a near-empty one. Registrations made meanwhile live in memory only; repairing
// or removing the file and restarting INGEST clears the flag. The write itself is atomic (temp
// file + rename), so a crash mid-save leaves the previous file intact. Both return 1b on success.
.ingest.catalogueReadOnly:0b;
.ingest.i.isCatalogue:{[t] $[not 99h=type t; 0b; not 98h=type key t; 0b; (cols .ingest.collections)~cols t]};   / $[..] not `and`: cols on a non-table signals

.ingest.saveCollections:{[]
    if[.ingest.catalogueReadOnly;
        .log.error["ingest: NOT persisting the collection catalogue: ",(1_string .ingest.catalogueFile)," could not be loaded at startup, so writing the in-memory table would replace it. Collections registered since then are in memory only; repair or remove the file and restart INGEST"];
        :0b];
    .[{[d;f]
        system"mkdir -p ",1_string d;
        tmp:`$string[f],".tmp";
        tmp set .ingest.collections;
        system"mv ",(1_string tmp)," ",1_string f;
        1b
     }; (.ingest.catalogueDir; .ingest.catalogueFile);
     {[e] .log.warn["ingest: failed to persist collection catalogue: ",e]; 0b}]
 };
.ingest.loadCollections:{[]
    f:.ingest.catalogueFile;
    if[()~key f; .ingest.catalogueReadOnly:0b; :1b];              / fresh root: nothing persisted yet
    r:@[{(1b; get x)}; f; {(0b; x)}];
    if[r 0; if[not .ingest.i.isCatalogue r 1; r:(0b; "not a collection catalogue (type ",.Q.s1[type r 1],")")]];
    if[not r 0;
        .ingest.catalogueReadOnly:1b;
        .log.error["ingest: failed to load persisted collection catalogue ",(1_string f),": ",r[1],". The catalogue is READ-ONLY for this run (saves are refused so the file is not overwritten); repair or remove it and restart INGEST"];
        :0b];
    .ingest.collections:r 1;
    .ingest.catalogueReadOnly:0b;
    1b
 };

// ── .rag.* contract ──────────────────────────────────────────────────────
.rag.ping:{[] `pong};
.rag.collectionExists:{[cname] (.ingest.toSym cname) in exec name from .ingest.collections};
.rag.listCollections:{[] exec name from .ingest.collections};

// createCollection[name; dim; metaSchema; indexType; metric] -> indexType. No table is created
// (the role tables already exist); the dimension and metric must match the deployment's.
.rag.createCollection:{[cname;dim;metaSchema;indexType;metric]
    cname:.ingest.toSym cname;
    // exec the column: `kt`name` on a KEYED table looks up the key value `name (the reference's
    // latent bug, which made re-creating the SAME collection fail)
    if[(count .ingest.collections) and not cname in exec name from .ingest.collections; '"This adapter supports one collection per deployment"];
    if[count metaSchema; '"Server-side metadata schemas are not supported"];
    d:$[null dim; EMBED_DIMS; 0=dim; EMBED_DIMS; "j"$dim];
    if[d<>EMBED_DIMS;
        .log.error[("createCollection dim mismatch: got %d, deployment EMBED_DIMS=%d"; d; EMBED_DIMS)];
        '`createCollection_dim_mismatch];
    it:.ingest.toSym $[0=count indexType; "hnsw"; indexType];
    mt:.ingest.toSym $[0=count metric; string EMBED_METRIC; metric];
    if[not it in `hnsw; '"Only the configured HNSW index is supported by this adapter"];
    if[mt<>EMBED_METRIC; '"Collection metric must match EMBED_METRIC"];
    `.ingest.collections upsert (cname; d; mt; it; .z.P);
    .ingest.saveCollections[];
    .log.info[("registered collection %s (dim=%d metric=%s index=%s)"; string cname; d; string mt; string it)];
    it
 };
.rag.getMetadataSchema:{[cname] ""};
.rag.addMetadataSchema:{[cname;schemaJson] '"Server-side metadata schemas are not supported"};

// insert[cname; ids; vecs; docs; metas] -> count inserted. One content row (sourceType=`doc)
// and one vectors row per record, written for the local date .z.D and stamped .z.N (the TP's
// clock: local, like every feed of this tree), then every HDB is refreshed.
.rag.insert:{[cname;ids;vecs;docs;metas]
    cname:.ingest.toSym cname;
    ids:(),ids;
    n:count ids;
    if[0=n; :0];
    ids:.ingest.i.normaliseIds ids;
    docs :.ingest.asStr each (),docs;
    vecs :{"e"$$[0h=type x; "f"$x; x]} each (),vecs;
    metas:$[98h=type metas; metas; 99h=type metas; enlist metas; (),metas];
    if[not cname in exec name from .ingest.collections;
        .rag.createCollection[cname; EMBED_DIMS; (); "hnsw"; string EMBED_METRIC]];
    if[not all n=count each (vecs;docs;metas); '"insert payload lengths differ"];
    if[not all EMBED_DIMS=count each vecs;
        .log.error[("insert dim mismatch: expected %d"; EMBED_DIMS)]; '`insert_dim_mismatch];
    srcs :.ingest.pj each .ingest.mval[;`source] each metas;
    cms  :.ingest.pj each .ingest.mval[;`content_metadata] each metas;
    cmRaw:.ingest.mval[;`content_metadata] each metas;   / raw JSON kept verbatim in content.metadata
    now:.z.P; dt:.z.D;
    cv:([] time:n#.z.N; sym:n#`embed; vectorID:ids;
        denseVector:vecs; denseModel:n#EMBED_MODEL;
        tokens:.ingest.tokenize each docs; tokenModel:n#EMBED_MODEL);
    ch:([] time:n#.z.N; sym:n#cname;
        sourceID:.ingest.sf[;`source_id] each srcs;
        recordID:ids; eventTime:n#now; content:docs;
        vectorID:enlist each ids;
        sourceType:n#`doc;
        sourceURI:.ingest.sf[;`source_name] each srcs;
        page:.ingest.lf[;`page_number] each cms;
        chunkType:`$.ingest.sf[;`type] each cms;
        metadata:cmRaw);
    scCh:cols .ingest.content; scCV:cols .ingest.vectors;
    // Each write is checked against the table's owner (.hdbw.savePart -> .part.check; this
    // process is the owner, so a refusal means the catalog changed under it). The first write
    // of a date, and a write over a stub, are built aside and renamed in; later ones append.
    // Content FIRST, then vectors: two splay writes with no transaction between them. A
    // vectors-side failure leaves content rows whose chunks are simply unsearchable (nothing
    // wrong is ever returned); the reverse order would index vectors with no text behind them.
    // savePart signals only when the rows themselves could not be written: its closing step,
    // empty tables where a partition lacks one (.hdbw.fill, core/utils/part.q), builds each
    // stub aside and renames it in only where nothing exists, never touches another writer's
    // table directory, and logs rather than signals — so a batch that is on disk is never
    // reported as failed (the former .Q.chk raised after the write when it met another
    // writer's half-written table, and a client retry then duplicated the batch).
    @[{[a] .hdbw.savePart[HDB_DIR; a`dt; .ingest.content; a`t; a`sc]};
        `dt`t`sc!(dt; scCh xcols ch; scCh);
        {[e] .log.error["ingest: content write FAILED — nothing committed for this batch: ",e];
             '`insert_content_write_failed}];
    @[{[a] .hdbw.savePart[HDB_DIR; a`dt; .ingest.vectors; a`t; a`sc]};
        `dt`t`sc!(dt; scCV xcols cv; scCV);
        {[ids;dt;e] .log.error[("ingest: vectors write FAILED after content was committed — partition %s now has content rows whose vectors are MISSING and therefore unsearchable. %d recordID(s) %s..%s need re-ingesting. Error: %s";
             string dt; count ids; first ids; last ids; e)];
             '`insert_vector_write_failed}[ids;dt]];
    .log.info[("ingest: wrote %d chunks to content/vectors partition %s (collection %s)"; n; string dt; string cname)];
    .ingest.refreshHDBs[];
    n
 };

.rag.getDocumentsWithMeta:{[cname]
    cname:.ingest.toSym cname;
    .ingest.gwq[`hdb; ({[t;cn] select id:recordID, source:sourceURI, metadata from t where sourceType=`doc, sym=cn}; .ingest.content; cname)]
 };
.rag.getDocuments:{[cname]
    cname:.ingest.toSym cname;
    .ingest.gwq[`hdb; ({[t;cn] distinct select source:sourceURI from t where sourceType=`doc, sym=cn}; .ingest.content; cname)]
 };
.rag.deleteDocumentsByMeta:{[cname;srcBlobs] '"Document deletion requires an application reconciliation workflow"};
.rag.rehydrate:{[] 0};              / partitions are loaded by the HDBs themselves; nothing to rebuild here

// search[cname; queryVec; k; filter] -> `ids`distances`docs`metas. Dense search through the
// gateway, then a content join for text and provenance, scoped to the hit dates and collection.
.rag.emptyHit:`ids`distances`docs`metas!(();`real$();();());
.rag.search:{[cname;qvec;k;filter]
    if[count filter; '"Metadata search filters are not supported by this adapter"];
    if[not .rag.collectionExists cname; '"Unknown collection"];
    h:.ingest.gw[];
    if[null h; :.rag.emptyHit];
    qv:"e"$qvec; kk:$[null k; 10; "j"$k];
    res:.[{[h;qv;kk] h(`.api.searchVec; `vector`table`index`n`query!(qv;.ingest.vectors;`hnsw0;kk;""))};
        (h;qv;kk);
        {[e] .log.error["rag.search .api.searchVec failed: ",e]; .ingest.dropGw[]; (::)}];
    // nested, not `and`: the trap above returns (::) and `key (::)` signals (the D3 shape)
    if[not 99h=type res; :.rag.emptyHit];
    if[not `result in key res; :.rag.emptyHit];
    tbl:res`result;
    if[not 98h=type tbl; :.rag.emptyHit];
    vids:tbl`vectorID;
    if[0=count vids; :.rag.emptyHit];
    dts:distinct tbl`date;
    cq:({[t;vids;dts;cn] select vectorID, content, sourceID, sourceURI, chunkType, page, metadata
            from t where date in dts, sym=cn, sourceType=`doc, {any x in y}[;vids] each vectorID};
        .ingest.content; vids; dts; .ingest.toSym cname);
    ch:@[{[h;cq] h(`.kxgw.query;`hdb;cq)}[h]; cq; {[e] `error`msg!("signalled";e)}];
    // A join that fails — the call signals, or the GW RETURNS its `error`msg dict — degrades to
    // "no provenance": every hit is kept with empty text and empty provenance (D4: filtering the
    // hits against the empty join dropped them all, contradicting this very message), and the
    // warning carries the GW's `error text, not its usually empty `msg (D5)
    joined:98h=type ch;
    if[not joined;
        .log.warn["rag.search content join failed (",.ingest.i.gwErrText[ch],") — returning hits without document text/provenance"];
        ch:.rag.emptyJoin];
    // A join that answered drops the hits it has no content row for (a chunk whose text is gone)
    if[joined; keep:where vids in raze ch`vectorID; tbl:tbl keep; vids:vids keep];
    docOf:{[ch;v] r:.rag.i.joinRow[ch;v]; $[99h=type r; r`content; ""]};
    metaOf:{[ch;v] r:.rag.i.joinRow[ch;v];
        if[not 99h=type r; :`source`content_metadata!("{}";"{}")];
        src:.j.j `source_id`source_name`source_type!(.ingest.asStr r`sourceID; .ingest.asStr r`sourceURI; string r`chunkType);
        `source`content_metadata!(src; .ingest.asStr r`metadata)};
    `ids`distances`docs`metas!(vids; "e"$tbl`distance; docOf[ch;] each vids; metaOf[ch;] each vids)
 };
// The content join's shape with no rows (what a failed join degrades to)
.rag.emptyJoin:([] vectorID:(); content:(); sourceID:(); sourceURI:(); chunkType:`symbol$(); page:`long$(); metadata:());
// The content row of hit v in the join (its vectorID cells are one-element lists), :: when absent.
// The empty join is guarded first: `()?"c2"` finds each CHARACTER and gives a list, not an index.
.rag.i.joinRow:{[ch;v] if[0=count ch; :(::)]; i:(first each ch`vectorID)?v; $[i<count ch; ch i; (::)]};
// The text of a GW `error`msg!(text;detail) answer (or of a signal trapped into that shape);
// any other non-table answer is rendered as is
.ingest.i.gwErrText:{[r]
    if[not 99h=type r; :.Q.s1 r];
    e:$[`error in key r; .ingest.asStr r`error; ""]; m:$[`msg in key r; .ingest.asStr r`msg; ""];
    $[(0=count e) and 0=count m; .Q.s1 r; 0=count m; e; 0=count e; m; e,": ",m]
 };

// ── Gateway connection (for .rag.search / .rag.getDocuments*) ────────────
.ingest.gwH:0Ni;
.ingest.gw:{[]
    if[not null .ingest.gwH; :.ingest.gwH];
    .ingest.gwH:@[{hopen .tls.dial[GW_HOST; GW_PORT]}; ::; {[e] .log.warn["ingest: GW connect failed: ",e]; 0Ni}];
    .ingest.gwH
 };
// Drop the GW handle after a failed call: close it (a remote error leaves the socket open, so
// nulling alone would leak one descriptor per failure) and redial lazily on the next call
.ingest.dropGw:{[] if[not null .ingest.gwH; @[hclose; .ingest.gwH; ::]]; .ingest.gwH:0Ni};
.ingest.gwq:{[target;q]                                 / run a query through the GW; empty table on failure
    h:.ingest.gw[]; if[null h; :([])];
    r:@[{[h;t;q] h(`.kxgw.query; t; q)}[h;target]; q; {[e] .log.warn["ingest gw query failed: ",e]; .ingest.dropGw[]; ([])}];
    $[98h=type r; r; [.log.warn["ingest gw query returned no table: ",.Q.s1 r]; ([])]]
 };
.hooks.pc[`ingestGw]:{[h] if[h~.ingest.gwH; .ingest.gwH:0Ni]};

// ── HDB fan-out ──────────────────────────────────────────────────────────
// After a partition write, tell every HDB to remap and append the new rows to its indexes
// (.hdb.refresh = `incr). Targets are the -hdbPort/-hdbHost lists the launcher passes (core HDB
// plus every query-scaling worker HDB); HDB_PORT is the fallback. The writer is refreshed first
// and synchronously; readers only after it succeeded, so a reader never loads a half-written
// shared index. The HDB's per-query timeout (-T) is disarmed around the refresh through its
// own .hdb.tmo API, which restores it if this process disappears.
.ingest.hdbTargets:{[]
    if[`hdbPort in key CLI_ARGS; :(.cli.hostList[`hdbHost; count CLI_ARGS`hdbPort]; CLI_ARGS`hdbPort)];
    p:getenv`HDB_PORT;
    $[count p; (enlist "localhost"; enlist p); (();())]
 };
.ingest.i.refreshOne:{[c]
    h:c`h;
    ok:@[{[h]
        hasTmo:@[h; "$[(`tmo in key `.hdb) and `disarm in key `.hdb.tmo; 1b; 0b]"; {0b}];
        if[hasTmo; h(`.hdb.tmo.disarm;`)];
        // Restore on BOTH paths: the HDB also restores when this handle closes (.hooks.pc), but
        // an explicit restore does not depend on the hclose below reaching the HDB first
        r:@[h; (`.hdb.refresh;`); {[e] (`error;e)}];
        if[hasTmo; @[h; (`.hdb.tmo.restore;`); ::]];
        if[(0h=type r) and (`error~first r); '"refresh: ",last r];
        1b}; h; {[e] .log.warn["ingest refresh call failed: ",e]; 0b}];
    @[hclose; h; ::];
    ok
 };
.ingest.refreshHDBs:{[]
    targets:.ingest.hdbTargets[];
    hosts:targets 0; ports:targets 1;
    if[0=count ports; .log.warn["ingest refresh: no HDB targets configured (-hdbPort / HDB_PORT)"]; :()];
    conns:{[host;p]
        h:.[{[host;p] hopen .tls.dial[host;p]}; (host;p);
            {[host;p;e] .log.warn[("ingest refresh: HDB ",host,":",p," unreachable — ",e)]; 0Ni}[host;p]];
        `port`h`writer!(p; h; $[null h; 0b; @[{1b~x".hdb.capability`vectorWriter"}; h; {0b}]])
     }'[hosts;ports];
    conns:conns where not null conns[;`h];
    writers:conns where conns[;`writer];
    readers:conns where not conns[;`writer];
    if[0=count writers;
        .log.error["ingest refresh: no vector WRITER reachable — NOT refreshing readers (they would load a stale shared index). Chunks are on disk; run reload-hdb.sh once the writer is back."];
        {@[hclose; x`h; ::]} each readers;
        :()];
    if[not all .ingest.i.refreshOne each writers;
        .log.error["ingest refresh: WRITER refresh FAILED — NOT refreshing readers. Chunks are on disk but unsearchable until a successful reload-hdb.sh."];
        {@[hclose; x`h; ::]} each readers;
        :()];
    .ingest.i.refreshOne each readers;
    .log.info[("ingest refresh fanned out to %d HDB(s) (writer-first: %d writer, %d reader)"; count conns; count writers; count readers)];
 };

// ── Boot ─────────────────────────────────────────────────────────────────
.ingest.loadCollections[];
.ingest.tok.init[];
.ra.extend[];
if[not system"t"; system"t 60000"];
.log.info[("Document ingest listener ready on port %s (hdbDir=%s, tokenize=%s, hdb targets=%s)";
    string system"p"; 1_string HDB_DIR; .Q.s1 .ingest.tok.enabled; " " sv .ingest.hdbTargets[] 1)];

// ── Metrics ──────────────────────────────────────────────────────────────
.metrics.collectors[`ingest]:{[]
    raze (
        .metrics.g[`ingest_collections;     "Registered ingest collections (.ingest.collections).";count .ingest.collections];
        .metrics.g[`ingest_catalogue_readonly; "1 if the persisted collection catalogue failed to load and saves are refused (.ingest.catalogueReadOnly).";.ingest.catalogueReadOnly];
        .metrics.g[`ingest_tokenizer_ready; "1 if the ingest-time tokenizer initialised (INGEST_TOKENIZE and model load succeeded).";.ingest.tok.enabled];
        .metrics.g[`ingest_gw_connected;    "1 if the lazily-opened GW handle is currently open.";not null .ingest.gwH]
    )
 };
