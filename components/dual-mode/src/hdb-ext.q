// components/dual-mode/src/hdb-ext.q — HDB extension: dense (HNSW) and lexical (BM25) indexes
// over the vectors role table, capability flags for routing, index discovery and the search
// entry points the gateway (or a query worker) calls.
//
// Loaded at the HDB's extension point (the database is already mounted). Active only when the
// HDB was launched with -buildIndex 1; a data-only HDB loads this file and advertises nothing.
//   -buildIndex 1     hold the indexes in RAM
//   -vectorWriter 1   this HDB builds and persists the shared on-disk index (AIUROOT); other
//                     vector HDBs are READERS that load the writer's copy (their AIUROOT
//                     default/ is a symlink the launcher creates)
// Env: AIU_LIB (ai_utilities.q path), EMBED_DIMS, EMBED_METRIC (CS|L2|IP), EMBED_HNSW_M,
//      EMBED_HNSW_EFC, EMBED_HNSW_EFSEARCH (optional).
//
// Carried from the dual-mode reference (hdb.q index block) with these changes: the vector table
// is the catalog role `vectors (.catalog.roles), the GPU/cuVS gates moved to the gpu component,
// the index-build function is .hdb.aiu.indexVectors, capabilities are registered through the
// core's .hdb.capabilities, refreshes hang off .hdb.hooks.afterLoad, readers retry until the
// writer's index appears, and the search execution (formerly on the query processor) lives here
// as .hdb.search / .hdb.searchTokens so it works with the core's synchronous gateway too.

.dm.vectors:.catalog.roles`vectors;
if[null .dm.vectors; .ra.fatal["dual-mode: .catalog.roles`vectors is not set (is catalog-ext.q loaded early?)"]];


BUILD_INDEX:(`buildIndex in key CLI_ARGS) and 1=first "J"$CLI_ARGS[`buildIndex];
// Sole on-disk index owner. Only meaningful when BUILD_INDEX=1. The writer
// builds/appends/persists; readers (BUILD_INDEX=1, VECTOR_WRITER=0) only load.
VECTOR_WRITER:BUILD_INDEX and (`vectorWriter in key CLI_ARGS) and 1=first "J"$CLI_ARGS[`vectorWriter];

// ── Index rebuild policy (pure; components/dual-mode/tests/unit/index-rebuild-test.q) ───────
// A persisted index is only ever replaced by a rebuild over a live row set that could be READ,
// and a non-empty persisted index is never replaced by an empty one unless the vectors role is
// verifiably empty. The failure this closes (B2, reports/2026-11-04-deployment-combos.md): a
// date partition lacking the vectors table (B1) made the live count error or read 0 off the
// in-memory schema stub, and the "stale, rebuilding" path persisted an EMPTY index over the
// good one. Now that HDB keeps serving the persisted copy, flagged degraded, until the
// partitions are fixed.
.hdb.aiu.degraded:"";                 / "" when healthy; the reason while served degraded or withheld
.hdb.aiu.i.degrade:{[m]
    .hdb.aiu.degraded:m;
    .log.error["vectors index DEGRADED: ",m,". Every date partition must carry every partitioned table (the stub fill every writer runs at its commit, .part.fill); fix the partitions and reload, or delete this HDB's AIUROOT to force a rebuild"];
 };
// @desc Verifiably empty: mounted from disk as a partitioned table (in .Q.pt, so the last
// partition has it) and counting zero rows across every partition. An in-memory schema stub
// (the table missing from the last partition) is NOT verifiable; nor is a root with no partitions.
.hdb.aiu.verifiedEmpty:{[]
    onDisk:$[`pt in key `.Q; .dm.vectors in .Q.pt; 0b];
    onDisk and 0=@[{count value x}; .dm.vectors; 0W]
 };
// @desc The writer's decision for its persisted dense index: (`keep|`rebuild|`refuse|`unavailable; reason)
//   persisted  vectorIDs read from the persisted copy (() when none)
//   loaded     1b when a persisted index is resident
//   live       (1b; live indexable vectorIDs) or (0b; error) from a protected read
//   empty      .hdb.aiu.verifiedEmpty[]
// `refuse serves the persisted copy with .hdb.aiu.degraded set; `unavailable withholds capability.
// @desc The same id set, as counted lists: two EMPTY lists match whatever their types (an empty
// select over a general-list column gives "", a persisted empty index (), and `asc` keeps the
// difference), so an index rebuilt empty over a verifiably empty role is kept on restart
.hdb.aiu.i.sameIDs:{[a;b] (count[a]=count b) and ((0=count a) or (asc a)~asc b)};
.hdb.aiu.rebuildDecision:{[persisted;loaded;live;empty]
    if[not live 0;
        :$[loaded;
            (`refuse; "live vectors read failed (",live[1],"); keeping the ",string[count persisted],"-row persisted index, NOT rebuilding");
            (`unavailable; "live vectors read failed (",live[1],") and no persisted index to fall back on")]];
    want:live 1;
    // (.hdb.aiu.i.sameIDs inlined: index-rebuild-test.q loads this function on its own)
    if[loaded and (count[persisted]=count want) and ((0=count want) or (asc persisted)~asc want); :(`keep; "persisted index matches the live rows")];
    if[loaded and (0=count want) and (0<count persisted) and not empty;
        :(`refuse; "live vectors reads 0 indexable rows but is not verifiably empty (not mounted from every partition?); keeping the ",string[count persisted],"-row persisted index, NOT overwriting it with an empty rebuild")];
    (`rebuild; $[loaded; "persisted index stale (disk ",string[count persisted]," rows vs live ",string[count want],")"; "no persisted index on disk"])
 };
// @desc Operator view of the dense index on this HDB
.hdb.aiu.status:{[]
    `ready`degraded`indexed`writer!(
        $[`ready in key `.hdb.aiu; .hdb.aiu.ready; 0b]; .hdb.aiu.degraded;
        $[`indexedIDs in key `.hdb.aiu; count .hdb.aiu.indexedIDs; 0N]; VECTOR_WRITER)};

if[BUILD_INDEX;
    AIU_LIB:getenv `AIU_LIB;
    if[0=count AIU_LIB; .log.fatal["BUILD_INDEX requested but AIU_LIB unset"]; exit 1];
    // AIU acquires a process-level lock on AIUROOT/.lock; give each HDB
    // instance its own dir so co-located triplets don't collide. Place it
    // as a sibling of HDB_DIR (e.g. app/aiu/<procName>) so date partitions
    // and AIU files stay separated. Readers keep their own AIUROOT (and lock)
    // but their `default/` subdir is a symlink to the writer's, so the index
    // data is one physical copy while the per-process lock stays uncontended.
    // Normalise a trailing slash BEFORE splitting. `"/" vs "/x/app/hdb/"` yields a
    // trailing empty token, so `-1_` dropped only that and left "/x/app/hdb" —
    // putting AIUROOT at app/hdb/aiu, i.e. a non-date directory INSIDE the
    // partitioned HDB root, which the next `\l .` mis-loads. Without the slash the
    // same expression correctly gives app/aiu. The launch scripts derive it with
    // `dirname` (slash-insensitive), so the two also disagreed.
    .hdb.i.hdbDirNorm:{[d] while[(1<count d) and "/"=last d; d:-1_d]; d};
    .aiu.AIUROOT:hsym `$("/" sv -1_"/" vs .hdb.i.hdbDirNorm first CLI_ARGS[`hdbDir]),"/aiu/",first CLI_ARGS[`procName];
    system"l ",AIU_LIB;
    .log.info[("Loaded ai_utilities from [%s]"; AIU_LIB)];

    // Fail fast on the two settings the index cannot be built without, matching
    // how AIU_LIB above and CAGRA_INDEX_HOME are handled. Previously both were
    // read unguarded: an unset EMBED_DIMS gave 0N, which matches no row, so
    // `.hdb.aiu.dims = count each vector` filtered out EVERYTHING and the HDB
    // came up advertising vector capability over an empty index — every search
    // then returned zero rows with no error anywhere. An unset EMBED_METRIC
    // similarly gave a null symbol straight into the index definition.
    .hdb.aiu.dims  :"J"$getenv `EMBED_DIMS;
    if[null .hdb.aiu.dims;
        .log.fatal["BUILD_INDEX requested but EMBED_DIMS is unset or non-numeric — cannot index; exiting"];
        exit 1];
    if[0>=.hdb.aiu.dims;
        .log.fatal[("EMBED_DIMS must be positive, got %d — cannot index; exiting"; .hdb.aiu.dims)];
        exit 1];
    .hdb.aiu.metric:`$getenv `EMBED_METRIC;
    if[null .hdb.aiu.metric;
        .log.fatal["BUILD_INDEX requested but EMBED_METRIC is unset — cannot index; exiting"];
        exit 1];
    // HNSW tunables, env-driven so they can be swept without code edits.
    // Defaults preserve current behaviour (M=32, efC=64). M/efC are baked into
    // the graph at build time (a change needs a full rebuild); efSearch is
    // applied to the loaded index object at startup (a change needs only a
    // restart) — 0N/unset leaves the library default of 2*n.
    .hdb.aiu.i.envJ:{[k;d] v:getenv k; $[0=count v; d; "J"$v]};
    .hdb.aiu.M  :.hdb.aiu.i.envJ[`EMBED_HNSW_M; 32];
    .hdb.aiu.efC:.hdb.aiu.i.envJ[`EMBED_HNSW_EFC; 64];
    .hdb.aiu.efS:.hdb.aiu.i.envJ[`EMBED_HNSW_EFSEARCH; 0N];
    // Set true once an index (built by the writer, or loaded from the shared
    // copy by a reader) is actually resident. .hdb.vectorCapable gates on it,
    // so QR won't route search here until the index is genuinely available.
    .hdb.aiu.ready:0b;
    // vectorID is a STRING column (`C) — per-chunk unique ids are kept out of
    // the shared HDB sym file. Verified: .aiu create/insert/search all accept
    // a C-typed payload column and return it untouched in search results.
    .hdb.aiu.schema:(
        `name`type!(`vectorID;`C);
        `name`type!(`date    ;`d);
        `name`type!(`vector  ;`E));
    .hdb.aiu.idxDef:enlist `name`column`type`params!(
        `hnsw0; `vector; `hnsw;
        `dims`M`efConstruction`metric!(.hdb.aiu.dims; .hdb.aiu.M; .hdb.aiu.efC; .hdb.aiu.metric));

    // Apply the configured query-time efSearch onto the loaded hnsw0 index
    // object (in-memory only — NOT persisted, so changing EMBED_HNSW_EFSEARCH
    // needs only a process restart, never a graph rebuild). Runs on writer and
    // readers alike since each searches its own RAM copy. No-op when efSearch is
    // unset (0N) or the index isn't resident (library then defaults to 2*n at
    // search time, floored at n — see .aiu.i.searchIndex: `efs:n|dget[idxObj;`efSearch;2*n]`,
    // a floor we patch into the vendored ai_utilities.q ourselves — reapply on every vendor upgrade).
    //
    // ai_utilities 1.2.9 (AIS-515) ships `.aiu.setIndexParams`, which does the
    // same whole-`indexObjects`-dict rebuild our hand-rolled amend used to do
    // (to dodge the 'mismatch a partial-key leaf write causes once the dict
    // promotes to a table) but additionally validates through the same path
    // createTable uses and enforces a hard int32 ceiling on efSearch (values
    // above 2^31-1 or 0W can crash inside the vendor's HNSW lib) — so we use
    // it instead of doing our own registry surgery.
    // @desc The vectorIDs of a loaded AIU data image, () when the image is not a table carrying
    // the column. Nested, not `and`: q evaluates both sides of `and`, so `(98h=type got) and
    // `vectorID in cols got` signalled 'type on a non-table image (`cols` of ::, () or an atom).
    .hdb.aiu.i.imageIDs:{[got] $[98h=type got; $[`vectorID in cols got; got`vectorID; ()]; ()]};

    .hdb.aiu.applyEfSearch:{[]
        if[null .hdb.aiu.efS; :()];
        r:.aiu.setIndexParams `database`table`index`params!(
            `default; .dm.vectors; `hnsw0; enlist[`efSearch]!enlist .hdb.aiu.efS);
        if[not r`success; .log.warn["setIndexParams(efSearch) failed: ",r`error]; :()];
        .log.info[("Applied query-time efSearch=%d to hnsw0"; .hdb.aiu.efS)];
     };

    // Full wipe + recreate + bulk-insert + PERSIST. This is the expensive
    // path — HNSW graph construction over every vectors row — used on first
    // build and on every .hdb.reload (data changed). inMemory:0b makes
    // .aiu.insertData persist the splayed data + the aiuidx_hnsw0 graph object
    // to AIUROOT (app/aiu/<procName>), so a subsequent PROCESS restart reuses
    // the graph via .hdb.aiu.loadOrBuild instead of paying this cost again.
    .hdb.aiu.indexVectors:{[]
        if[not .dm.vectors in tables`.;
            .log.warn["vectors table not present; skipping index build"]; :()];
        // Read the live rows BEFORE destroying anything (B2): a read that fails — a partition
        // missing the vectors table (B1) — or one that reads 0 rows from a table that is not
        // verifiably empty leaves the resident and the persisted index exactly as they are.
        // `count each` on the anymap denseVector column signals nyi inside a partitioned
        // WHERE-constraint when the length compared is a variable (a literal is fine) — so
        // materialize the projection first (safe), then filter the resulting in-memory table.
        live:@[{(1b; select vectorID, date, vector:"e"$denseVector from .dm.vectors)}; ::; {(0b; x)}];
        if[not live 0;
            .hdb.aiu.i.degrade["live vectors read failed (",live[1],"); rebuild refused, the current index is left as it is"]; :()];
        raw:live 1;
        payload:select from raw where .hdb.aiu.dims = count each vector;
        cur:$[`indexedIDs in key `.hdb.aiu; count .hdb.aiu.indexedIDs; 0];
        if[(0=count raw) and (0<cur) and not .hdb.aiu.verifiedEmpty[];
            .hdb.aiu.i.degrade["live vectors reads 0 rows but is not verifiably empty; rebuild refused, the ",string[cur],"-row index is left as it is"]; :()];
        // Stop advertising capability BEFORE destroying the current index.
        // Every early return below used to leave .hdb.aiu.ready at whatever it
        // already was, so a .hdb.reload that failed AFTER deleteTable left the
        // HDB claiming to be vector-capable with no index at all. QR kept
        // routing searches here, which then either errored persistently
        // ("Table name is not found") or — if only insertData failed — returned
        // an empty SUCCESS result. Clearing it first means QR fails over to a
        // healthy reader instead.
        .hdb.aiu.ready:0b;
        @[.aiu.deleteTable; `database`table!(`default;.dm.vectors); ::];
        @[.aiu.createDatabase; enlist[`database]!enlist `default; ::];
        r:.aiu.createTable `database`table`schema`indexes`inMemory!(
            `default; .dm.vectors; .hdb.aiu.schema; .hdb.aiu.idxDef; 0b);
        if[not r`success; .log.error["createTable failed: ",r`error]; :()];
        // payload: the live rows read above, coerced to real-list (E) for AIU, restricted to
        // rows whose vector matches the configured dim (placeholder rows are skipped).
        // An empty corpus is a legitimate ready state (searches correctly return
        // nothing). Rows present but ALL filtered out is not: it means
        // .hdb.aiu.dims doesn't match the stored vectors, and claiming capability
        // would answer every search with zero rows, indistinguishable at the API
        // from "no data".
        if[0=count payload;
            $[0=count raw;
                [.log.info["No vectors rows yet — index empty but ready"];
                 .hdb.aiu.indexedIDs:(); .hdb.aiu.ready:1b; .hdb.aiu.degraded:""];
                [.log.error[("vectors has %d row(s) but NONE match EMBED_DIMS=%d — refusing to advertise vector capability";
                    count raw; .hdb.aiu.dims)];
                 .hdb.aiu.indexedIDs:()]];
            :()];
        ir:.aiu.insertData `database`table`payload!(`default; .dm.vectors; payload);
        $[ir`success;
            [.hdb.aiu.indexedIDs:payload`vectorID;   / high-water mark for incremental inserts
             .hdb.aiu.ready:1b;
             .hdb.aiu.degraded:"";
             .hdb.aiu.applyEfSearch[];
             .log.info[("Built vectors index: %d rows dims=%d metric=%s";
                count payload; .hdb.aiu.dims; string .hdb.aiu.metric)]];
            // ready deliberately left 0b — the index was destroyed above and the
            // rebuild did not complete.
            .log.error["insertData failed (HDB stays NOT vector-capable): ",ir`error]];
     };

    // Startup fast path: reuse the HNSW graph persisted under AIUROOT rather
    // than rebuilding it. .aiu.i.recover scans AIUROOT for persisted table
    // metadata; .aiu.loadTable then mmaps the splayed data and loads the
    // persisted aiuidx_hnsw0 graph object (it rebuilds only as an internal
    // fallback when the graph file is missing/rowCount-stale). We add our own
    // guard against a stale on-disk copy: if vectors gained/lost indexable
    // rows since the last persist (e.g. an enrich load without a matching
    // persist), the vectorID sets won't match and we do a full rebuild.
    // The decision itself is .hdb.aiu.rebuildDecision (above, pure): a live read that fails
    // or reads 0 rows from a table that is not verifiably empty never replaces a persisted
    // index — the persisted copy is served, flagged degraded, instead of being overwritten.
    .hdb.aiu.loadOrBuild:{[]
        if[not .dm.vectors in tables`.;
            .log.warn["vectors table not present; skipping index build"];
            .hdb.aiu.indexedIDs:(); :()];
        live:@[{lens:select vectorID, n:count each denseVector from .dm.vectors; (1b; lens[`vectorID] where .hdb.aiu.dims = lens`n)};
            ::; {(0b; x)}];
        @[.aiu.i.recover; ::; {.log.warn["AIU recover failed, will rebuild: ",x]}];
        haveTbl:$[`default in key .aiu.registry;
            .dm.vectors in key .aiu.registry `default; 0b];
        loaded:0b; gotIDs:();
        if[haveTbl;
            r:@[.aiu.loadTable; `database`table!(`default;.dm.vectors); {`success`error!(0b;x)}];
            $[r`success;
                [gotIDs:.hdb.aiu.i.imageIDs .aiu.registry[`default][.dm.vectors]`data;
                 loaded:1b];
                .log.warn["AIU loadTable failed: ",r`error]]];
        dec:.hdb.aiu.rebuildDecision[gotIDs; loaded; live; .hdb.aiu.verifiedEmpty[]];
        $[`keep=dec 0;
            [.hdb.aiu.indexedIDs:gotIDs; .hdb.aiu.ready:1b; .hdb.aiu.degraded:""; .hdb.aiu.applyEfSearch[];
             .log.info[("Loaded persisted vectors index from disk: %d rows (skipped HNSW rebuild)"; count gotIDs)]];
          `refuse=dec 0;
            [.hdb.aiu.indexedIDs:gotIDs; .hdb.aiu.ready:1b; .hdb.aiu.applyEfSearch[]; .hdb.aiu.i.degrade dec 1];
          `unavailable=dec 0;
            [.hdb.aiu.indexedIDs:(); .hdb.aiu.ready:0b; .hdb.aiu.i.degrade dec 1];
          [.log.info["Vectors index: ",dec[1],"; rebuilding"]; .hdb.aiu.indexVectors[]]]
     };

    // Reader-side load of the shared on-disk index (writer's AIUROOT via the
    // `default/` symlink). NEVER builds — a reader must not write the shared
    // dir. If the writer hasn't produced the index yet, stay not-ready; the
    // next writer-first reload (or the QP capability re-probe) brings us online.
    // Unlike loadOrBuild we don't rebuild on a live-vs-disk mismatch: the disk
    // copy is the shared source of truth, so we load it and just warn on lag.
    .hdb.aiu.loadShared:{[]
        .hdb.aiu.ready:0b;
        if[not .dm.vectors in tables`.; .hdb.aiu.indexedIDs:(); :()];
        @[.aiu.i.recover; ::; {.log.warn["AIU recover failed: ",x]}];
        haveTbl:$[`default in key .aiu.registry;
            .dm.vectors in key .aiu.registry `default; 0b];
        if[not haveTbl;
            .log.info["Reader: shared index not present yet; not vector-capable until writer builds"];
            .hdb.aiu.indexedIDs:(); :()];
        r:@[.aiu.loadTable; `database`table!(`default;.dm.vectors); {`success`error!(0b;x)}];
        if[not r`success;
            .log.warn["Reader: shared index load failed: ",r`error]; .hdb.aiu.indexedIDs:(); :()];
        gotIDs:.hdb.aiu.i.imageIDs .aiu.registry[`default][.dm.vectors]`data;
        lens:select n:count each denseVector from .dm.vectors;
        want:count lens[`n] where .hdb.aiu.dims = lens`n;
        // An EMPTY shared index while indexable rows exist locally is not "lag" —
        // it's the writer's rebuild window. .aiu.createTable persists the table
        // meta immediately, but the splayed data and .d only appear once the whole
        // HNSW build finishes (minutes at scale). A reader loading in that window
        // finds meta, loads zero rows, and previously flipped to ready:1b — so QR
        // routed searches to it and every one returned an empty SUCCESS result.
        // startup.sh backgrounds writer and readers together, so a cold start
        // lands here routinely.
        if[(0=count gotIDs) and want>0;
            .log.warn[("Reader: shared index is EMPTY but %d indexable row(s) exist locally (writer mid-rebuild?) — staying NOT vector-capable";
                want)];
            .hdb.aiu.indexedIDs:(); :()];
        // A non-empty but lagging copy is still served deliberately: refusing
        // would take search offline for the whole of every incremental catch-up.
        // Warn loudly so the skew is visible rather than silent.
        if[not count[gotIDs]=want;
            .log.warn[("Reader: shared index has %d rows vs %d live (writer lag?) — serving shared copy";
                count gotIDs; want)]];
        .hdb.aiu.indexedIDs:gotIDs;
        .hdb.aiu.ready:1b;
        .hdb.aiu.applyEfSearch[];
        .log.info[("Reader: loaded shared vectors index: %d rows"; count gotIDs)];
     };

    // Writer builds-or-loads (and persists) its own AIUROOT; readers load the
    // shared copy the writer persisted. See VECTOR_WRITER.
    $[VECTOR_WRITER; .hdb.aiu.loadOrBuild[]; .hdb.aiu.loadShared[]];

    // Incremental HNSW insert — add only vectors rows not already in the
    // index, via .aiu.insertData with its default rebuild:0b (which routes to
    // .aiu.i.incInsertGlobalIdx, which as of AIU 1.2.6 SKIPS hnsw here entirely —
    // the graph absorbs new rows via the searchable tail + a background fold
    // instead of a synchronous .ai.hnsw.put). Called by the online ingest path
    // (ingest.q) after it writes a partition, so a live
    // document push is searchable without the full delete+recreate+reinsert of
    // .hdb.aiu.indexVectors. Falls back to a full build if no baseline yet.
    // Dedupe on vectorID makes it idempotent across INGEST/nv-ingest resends.
    .hdb.aiu.addIncremental:{[]
        if[not .dm.vectors in tables`.; :()];
        if[not `indexedIDs in key `.hdb.aiu; :.hdb.aiu.indexVectors[]];
        // Light projection (vectorID + length) to pick the fresh, correctly-
        // dimensioned rows in-memory (anymap count-each nyi guard, as above),
        // then fetch only those rows' vectors.
        lens:select vectorID, n:count each denseVector from .dm.vectors;
        newIDs:lens[`vectorID] where (.hdb.aiu.dims = lens`n) and not lens[`vectorID] in .hdb.aiu.indexedIDs;
        if[0=count newIDs; :()];
        payload:select vectorID, date, vector:"e"$denseVector from .dm.vectors where vectorID in newIDs;
        if[0=count payload; :()];
        ir:.aiu.insertData `database`table`payload!(`default; .dm.vectors; payload);
        $[ir`success;
            [.hdb.aiu.indexedIDs,:payload`vectorID;
             .log.info[("Incremental HNSW insert: %d rows (total indexed %d)";
                count payload; count .hdb.aiu.indexedIDs)]];
            [.log.error["incremental insertData failed, full rebuild: ",ir`error];
             .hdb.aiu.indexVectors[]]];
     };

    .hdb.bm25.k:`real$1.25;
    .hdb.bm25.b:`real$0.75;

    // File holding (idx; vectorIDs; dates), under the shared `default/` dir.
    .hdb.bm25.path:{` sv .aiu.dbPath[`default],`bm25};

    // Atomic persist (write .tmp then rename) so a reader mid-load never sees a
    // half-written file. Writer-only. Serialize to a flat byte vector via -8!
    // so the whole (idx; vectorIDs; dates) tuple is ONE file — a plain `set`
    // of the token dict writes anymap sidecar files (name#/name##) that a
    // single-file rename would strip.
    .hdb.bm25.persist:{[]
        if[not `idx in key `.hdb.bm25; :()];
        p:.hdb.bm25.path[];
        tmp:hsym `$(1_string p),".tmp";
        ok:@[{x set -8!y; 1b}[tmp]; (.hdb.bm25.idx; .hdb.bm25.vectorIDs; .hdb.bm25.dates);
            {[e] .log.error["BM25 persist (stage) failed: ",e]; 0b}];
        if[not ok; :()];
        @[{system "mv ",(1_string x)," ",1_string y}[tmp]; p;
            {[e] .log.error["BM25 persist (swap) failed: ",e]}];
        .log.info[("Persisted BM25 index: %d rows"; count .hdb.bm25.vectorIDs)];
     };

    // Reader-side load of the shared BM25 file. Returns 1b if loaded.
    .hdb.bm25.load:{[]
        p:.hdb.bm25.path[];
        if[null @[hcount; p; 0N]; .log.info["No persisted BM25 index found"]; :0b];
        v:@[{-9!get x}; p; {[e] .log.warn["BM25 load failed: ",e]; ()}];
        if[not 3=count v; :0b];
        .hdb.bm25.idx:v 0; .hdb.bm25.vectorIDs:v 1; .hdb.bm25.dates:v 2;
        .log.info[("Loaded BM25 index from disk: %d rows"; count .hdb.bm25.vectorIDs)];
        1b
     };

    .hdb.bm25.indexVectors:{[]
        if[not .dm.vectors in tables`.;
            .log.warn["vectors table not present; skipping BM25 build"]; :()];
        if[not `tokens in cols .dm.vectors;
            .log.warn["vectors has no tokens column; skipping BM25 build (re-enrich old partitions with components/dual-mode/scripts/enrich.sh --rebuild)"]; :()];
        // Protected read (B2): a failure leaves the resident and persisted index as they are
        live:@[{(1b; select vectorID, date, tokens from .dm.vectors where 0<count each tokens)}; ::; {(0b; x)}];
        if[not live 0;
            .log.error["BM25: live vectors.tokens read failed (",live[1],"); rebuild refused, the current index is left as it is"]; :()];
        payload:live 1;
        if[0=count payload;
            // Verifiably empty (the dense path's rule, V3): the index is rebuilt EMPTY so a stale
            // resident / persisted copy does not outlive its rows. .ai.bm25.put refuses an empty
            // document list, so the empty index is the `()!()` seed the vendor build itself starts
            // from: .hdb.bm25.search answers the empty table without calling the library, and the
            // next .hdb.bm25.addIncremental appends onto it exactly as a fresh build would.
            // Not verifiable (an in-memory stub, a root with no partitions): a resident index is
            // kept, as before.
            if[.hdb.aiu.verifiedEmpty[];
                .hdb.bm25.idx:()!(); .hdb.bm25.vectorIDs:(); .hdb.bm25.dates:`date$();
                .log.info["vectors role is verifiably empty — BM25 index rebuilt empty"];
                if[VECTOR_WRITER; .hdb.bm25.persist[]];
                :()];
            .log.info["No indexable vectors.tokens rows yet",$[$[`vectorIDs in key `.hdb.bm25; 0<count .hdb.bm25.vectorIDs; 0b]; " — keeping the resident index"; ""]]; :()];
        .hdb.bm25.idx       :.ai.bm25.put[()!(); .hdb.bm25.k; .hdb.bm25.b; payload`tokens];
        .hdb.bm25.vectorIDs :payload`vectorID;
        .hdb.bm25.dates     :payload`date;
        .log.info[("Built vectors BM25 index: %d rows k=%s b=%s";
            count payload; string .hdb.bm25.k; string .hdb.bm25.b)];
        if[VECTOR_WRITER; .hdb.bm25.persist[]];
     };

    // Writer startup fast path (mirrors .hdb.aiu.loadOrBuild): the persisted
    // file is a complete index, so a restart should LOAD it, not repay the full
    // term-count + -8! serialize (a large transient at multi-million-row scale).
    // Keep the loaded copy only if its vectorIDs match the live indexable tokens
    // rows; otherwise rebuild+persist. Readers stay load-only (never rebuild).
    // Same policy as the dense index (B2): a live read that fails, or reads 0 rows from a
    // table that is not verifiably empty, keeps the persisted copy instead of rebuilding.
    .hdb.bm25.loadOrBuild:{[]
        if[not .dm.vectors in tables`.; :()];
        live:@[{(1b; (select vectorID from .dm.vectors where 0<count each tokens)`vectorID)}; ::; {(0b; x)}];
        loaded:.hdb.bm25.load[];
        if[not live 0;
            .log.error["BM25: live vectors.tokens read failed (",live[1],"); ",
                $[loaded; "serving the persisted index as it is"; "no persisted index — BM25 unavailable"],", NOT rebuilding"];
            :()];
        want:live 1;
        if[loaded;
            if[.hdb.aiu.i.sameIDs[.hdb.bm25.vectorIDs; want];
                .log.info[("Loaded persisted BM25 index from disk: %d rows (skipped rebuild)";
                    count .hdb.bm25.vectorIDs)];
                :()];
            if[(0=count want) and (0<count .hdb.bm25.vectorIDs) and not .hdb.aiu.verifiedEmpty[];
                .log.error[("BM25: live vectors reads 0 indexable rows but is not verifiably empty; keeping the %d-row persisted index, NOT overwriting it with an empty rebuild"; count .hdb.bm25.vectorIDs)];
                :()]];
        .log.info["Persisted BM25 index missing or stale; rebuilding"];
        .hdb.bm25.indexVectors[]
     };

    // Search the global BM25 index. qTokens is a `long$tokenID -> `long$count
    // dict (same shape as a vectors.tokens cell). Returns a table sorted
    // by score descending — higher = closer.
    //
    // Uses .ai.bm25.score (per-doc score vector) + manual top-k rather than
    // .ai.bm25.search (built-in top-k): the latter signals `'k` when k exceeds
    // the index's own document count (AIU 1.2.6 clamps this internally for its
    // OWN .aiu-registered bm25 indexes — see .aiu.i.searchIndex — but our
    // global BM25 index here is built via raw .ai.bm25.put entirely outside
    // .aiu, so that clamp never reaches this handle). .ai.bm25.score works on
    // the same handle and gives us full per-doc scores — manual `idesc` +
    // sublist for top-n is trivially cheap compared with BM25 scoring itself,
    // and n is already clamped below.
    .hdb.bm25.search:{[qTokens;n]
        if[not `idx in key `.hdb.bm25;
            '"BM25 index not built (no tokens data yet, or BUILD_INDEX disabled)"];
        if[not 99h=type qTokens; '"qTokens must be a dict (`long$id->`long$count)"];
        if[0=count qTokens; '"qTokens cannot be empty"];
        if[1>n;             '"n must be >= 1"];
        // the empty index (a verifiably empty vectors role): nothing to score, no library call
        if[0=count .hdb.bm25.vectorIDs; :([] vectorID:(); date:`date$(); score:`real$())];
        scores:.ai.bm25.score[.hdb.bm25.idx; qTokens; .hdb.bm25.k; .hdb.bm25.b];
        ord:idesc scores;
        topN:$[n<count ord; n#ord; ord];
        ([] vectorID:.hdb.bm25.vectorIDs topN; date:.hdb.bm25.dates topN; score:scores topN)
     };

    // Writer: load persisted if fresh, else rebuild+persist; readers load only.
    $[VECTOR_WRITER; .hdb.bm25.loadOrBuild[]; .hdb.bm25.load[]];

    // BM25 incremental append (ai_utilities AIS-509). The belief behind the old
    // full-rebuild-per-ingest ("`.ai.bm25.put[existingIdx;...]` appends but does
    // NOT recompute IDF/avgdl") was checked against the index object and found
    // wrong: the vendor append recomputes postings, per-document lengths and
    // avgdl-derived denoms for every already-present document — an appended
    // index is byte-identical to a from-scratch build over the concatenated
    // corpus. The one thing it leaves wrong is `noccurs` (document frequency),
    // left null for a token first seen in the appended batch, which silently
    // made those tokens unsearchable. Fix: append, then repair that one column
    // as `count each document` (O(vocab), idempotent). Same repair the AIU
    // wrapper applies in `.aiu.i.bm25AppendRepair` — we carry it ourselves
    // because this index is built raw, outside `.aiu`.
    .hdb.bm25.addIncremental:{[]
        if[not `idx in key `.hdb.bm25; .hdb.bm25.indexVectors[]; :()];
        if[not .dm.vectors in tables`.;
            .log.warn["vectors table not present; skipping BM25 incremental insert"]; :()];
        if[not `tokens in cols .dm.vectors;
            .log.warn["vectors has no tokens column; skipping BM25 incremental insert"]; :()];
        payload:select vectorID, date, tokens from .dm.vectors
            where (0<count each tokens) and not vectorID in .hdb.bm25.vectorIDs;
        if[0=count payload;
            .log.info["No new indexable vectors.tokens rows"]; :()];
        o:.ai.bm25.put[.hdb.bm25.idx; .hdb.bm25.k; .hdb.bm25.b; payload`tokens];
        tt:o`token;
        .hdb.bm25.idx       :@[o;`token;:;update noccurs:"j"$count each document from tt];
        .hdb.bm25.vectorIDs :.hdb.bm25.vectorIDs, payload`vectorID;
        .hdb.bm25.dates     :.hdb.bm25.dates, payload`date;
        .log.info[("Appended to vectors BM25 index: %d new rows (total %d)";
            count payload; count .hdb.bm25.vectorIDs)];
        if[VECTOR_WRITER; .hdb.bm25.persist[]];
     };
 ];


// ── Core integration ─────────────────────────────────────────────────────
.hdb.capabilities[`vectorCapable]:{[] BUILD_INDEX and $[`ready in key `.hdb.aiu; .hdb.aiu.ready; 0b]};
.hdb.capabilities[`vectorWriter]:{[] VECTOR_WRITER};
// 1b while the dense index is served from a persisted copy that could not be checked against
// the live rows (or is withheld): .hdb.aiu.status[] has the reason
.hdb.capabilities[`vectorIndexDegraded]:{[] 0<count .hdb.aiu.degraded};

// @desc Extension points for another index backend on this HDB (the gpu component's CAGRA):
//   .hdb.searchBackends[indexName]:{[ps] ...}  called by .hdb.search instead of .aiu.search when
//                                              the request names that index; same `ps` dict in,
//                                              same `success`result`error envelope out
//   .hdb.indexSources[name]:{[] rows}          rows of (table; index; kind; column; dims; metric)
//                                              appended to .hdb.indexList
.hdb.searchBackends:(`symbol$())!();
.hdb.indexSources:(`symbol$())!();

.hdb.i.indexCols:`table`index`kind`column`dims`metric;
// @desc What an .hdb.indexSources function returned, as a list of six-field rows: () (nothing
// resident), ONE bare row (a six-field list or a `table`index..-keyed dict), a list of rows, or
// a table of them. `(),x[]` (V2) wrapped only an atom: a bare row is a list already, so its six
// fields were spliced in as six malformed rows. Anything else signals, so the caller's trap
// warns and skips that source instead of .hdb.indexList failing as a whole.
.hdb.i.indexRows:{[r]
    if[98h=type r; :flip r .hdb.i.indexCols];
    if[99h=type r; :enlist r .hdb.i.indexCols];
    if[0=count r; :()];
    rows:$[all 0h=type each r; r; enlist r];
    if[not all 6=count each rows; '"an index row must have six fields (table; index; kind; column; dims; metric)"];
    rows
 };

// @desc Indexes resident on this HDB
.hdb.indexList:{[]
    rows:();
    if[`aiu in key`.hdb; if[`idxDef in key`.hdb.aiu;
        rows:rows,{[def] (.dm.vectors; def`name; def`type; def`column; `long$(def`params)`dims; (def`params)`metric)} each .hdb.aiu.idxDef]];
    if[`bm25 in key`.hdb; if[`idx in key`.hdb.bm25;
        rows:rows,enlist (.dm.vectors; `bm25; `bm25; `tokens; 0Nj; `bm25)]];
    rows:rows,raze {[k] @[{.hdb.i.indexRows x[]}; .hdb.indexSources k; {[k;e] .log.warn["indexSources[",string[k],"] failed: ",e]; ()}[k]]} each key .hdb.indexSources;
    if[0=count rows; :([] table:`$(); index:`$(); kind:`$(); column:`$(); dims:`long$(); metric:`$())];
    flip .hdb.i.indexCols!flip rows
 };

// @desc After every reload/refresh: the writer rebuilds (`full) or appends (`incr) both indexes
// and persists them; a reader loads the writer's copies. Callers refresh the writer first.
if[BUILD_INDEX;
    .hdb.hooks.afterLoad[`dualModeIndex]:{[mode]
        $[VECTOR_WRITER;
            [$[mode=`full; .hdb.aiu.indexVectors[]; .hdb.aiu.addIncremental[]];
             $[mode=`full; .hdb.bm25.indexVectors[]; .hdb.bm25.addIncremental[]]];
            [.hdb.aiu.loadShared[]; .hdb.bm25.load[]]];
     };
    // A reader that starts while the writer is still building stays non-capable until the next
    // refresh; retry on the housekeeping timer so it comes online by itself
    if[not VECTOR_WRITER;
        .timer.funcs[`aiuReaderRetry]:{[]
            if[not .hdb.aiu.ready;
                .log.info["Reader: shared index not loaded yet — retrying"];
                .hdb.aiu.loadShared[];
                if[`bm25 in key `.hdb; .hdb.bm25.load[]]]}];
 ];

// ── Search entry points (called over IPC by the GW or a query worker) ────
// params (validated upstream by .api.searchVec): `vector (required), `table, `index (default
// hnsw0), `database (default `default), `n (default 10), `where (parse-tree triples over
// vectorID/date/distance), `n_overfetch (default 4), `includeVector (default 0b),
// `includeDuplicates (default 0b; a backend that collapses identical vectors returns the
// `vectorIDs`dates posting lists only when asked), `searchParams (backend-specific dict).
// An index registered in .hdb.searchBackends is served by that backend; anything else by .aiu.
// Returns the .aiu envelope `success`result`error with __distance renamed to distance.
.hdb.search:{[params]
    if[not `vector in key params; :`success`result`error!(0b; (); "Missing required param: vector")];
    db    :$[`database in key params; params`database; `default];
    tbl   :$[`table in key params; params`table; .dm.vectors];
    idx   :$[`index in key params; params`index; `hnsw0];
    n     :$[`n in key params; params`n; 10];
    wh    :$[`where in key params; params`where; ()];
    ovf   :$[`n_overfetch in key params; params`n_overfetch; 4];
    fetchN:$[count wh; n*ovf; n];
    incVec:$[`includeVector in key params; params`includeVector; 0b];
    incDup:$[`includeDuplicates in key params; params`includeDuplicates; 0b];
    ps:`database`table`vectors`n!(db; tbl; enlist[idx]!enlist enlist "e"$params`vector; fetchN);
    if[`searchParams in key params; ps[`searchParams]:params`searchParams];
    // Capability BEFORE the backend is resolved (V1): a data-only HDB never loaded ai_utilities,
    // so naming .aiu.search first signalled '.aiu.search where this envelope is documented
    if[(not idx in key .hdb.searchBackends) and not .hdb.capability`vectorCapable;
        :`success`result`error!(0b; (); "No vector index resident on this HDB")];
    backend:$[idx in key .hdb.searchBackends; .hdb.searchBackends idx; .aiu.search];
    out:@[backend; ps; {`success`result`error!(0b; (); x)}];
    if[not 99h=type out; :`success`result`error!(0b; (); "search backend returned no envelope")];
    if[not out`success; :out];
    r:out`result;
    // (cols below would signal on a success envelope carrying no table)
    if[not 98h=type r; :`success`result`error!(0b; (); "search backend returned no result table")];
    d:`$"__distance";
    if[d in cols r; r:(enlist[d]!enlist`distance) xcol r];
    if[(not incVec) and `vector in cols r; r:delete vector from r];
    if[not incDup; r:(cols[r] except `vectorIDs`dates)#r];
    if[count wh; r:?[r; wh; 0b; ()]];
    if[n<count r; r:n#r];
    out[`result]:r;
    out
 };

// params: `tokens (required; `long$id -> `long$count), `n (default 10), `where, `n_overfetch.
// Returns a table (vectorID, date, score) sorted by score descending.
.hdb.searchTokens:{[params]
    if[not `tokens in key params; '"Missing required param: tokens"];
    n     :$[`n in key params; params`n; 10];
    wh    :$[`where in key params; params`where; ()];
    ovf   :$[`n_overfetch in key params; params`n_overfetch; 4];
    fetchN:$[count wh; n*ovf; n];
    r:.hdb.bm25.search[params`tokens; fetchN];
    if[count wh; r:?[r; wh; 0b; ()]];
    $[n<count r; n#r; r]
 };

.metrics.collectors[`hdbIndex]:{[]
    idxVecs:$[`indexedIDs in key `.hdb.aiu; count .hdb.aiu.indexedIDs; 0N];
    raze (
        .metrics.g[`hdb_vector_capable; "1 when a dense index is resident (.hdb.capability`vectorCapable).";.hdb.capability`vectorCapable];
        .metrics.g[`hdb_build_index;    "Launched with -buildIndex 1.";BUILD_INDEX];
        .metrics.g[`hdb_vector_writer;  "Launched with -vectorWriter 1 (sole on-disk index writer).";VECTOR_WRITER];
        .metrics.g[`hdb_index_vectors;  "Vectors resident in the HNSW index; null when BUILD_INDEX is off.";idxVecs];
        .metrics.g[`hdb_vector_index_degraded; "1 while the dense index is served degraded or withheld because the live rows could not be verified (.hdb.aiu.status[]).";0<count .hdb.aiu.degraded]
    )
 };
