// components/gpu/src/hdb-gpu-ext.q — HDB extension: GPU CAGRA index (kx.cuvs) over the vectors role
//
// Loaded after dual-mode's hdb-ext.q (RA_EXT_HDB order follows component dependency order).
// Activates only behind three gates, so ONLY a designated GPU-server HDB ever touches the
// device:
//   -buildIndex 1      (dual-mode) this HDB holds indexes at all
//   -cuvsServe 1       the launcher's GPU-server designation (comp_gpu_core_args: the core HDB,
//                      or the first CUVS_HDB_COUNT vector worker HDBs with query-scaling)
//   CUVS_ENABLE=1      env, exactly "1"
// Provides a SECOND selectable dense index (default name `cagra0) beside hnsw0; callers pick the
// backend purely by index name through the same .api.searchVec. Registered through dual-mode's
// extension points — .hdb.searchBackends (dispatch by index name), .hdb.indexSources
// (.hdb.indexList rows) — and the core's .hdb.capabilities (`cuvsCapable) and .hdb.hooks.afterLoad.
//
// Lifecycle: at startup the WRITER builds the graph if no artifact exists at CAGRA_INDEX_HOME
// and persists it (<name>.cagra + .kdb + a .maps sidecar); every designated HDB then loads the
// artifact into VRAM on CUVS_GPU_ID and reads the row -> vectorID/date map before it advertises
// `cuvsCapable. CAGRA has no incremental append: the index serves the snapshot it was built
// from until the artifact is deleted and the writer rebuilds (a full .hdb.reload with the
// artifact absent, or reload-hdb.sh --rebuild after `rm CAGRA_INDEX_HOME/<name>.*`).
//
// KEY CONSTRAINT: CAGRA neighbours are ROW INDICES into build/insert order, not vectorIDs. The
// row -> vectorID/date map is therefore PERSISTED by the build (.maps) and read back on load so
// it agrees with the graph by construction; a count mismatch means a torn artifact pair and the
// index refuses to serve rather than return wrong vectorIDs.
//
// DUPLICATE VECTORS: one row per DISTINCT vector with a posting list. Identical content embeds to
// an identical vector, and RAFT refuses to build a graph over many duplicates ("too many invalid
// or duplicated neighbor nodes"), so readCorpus collapses exact duplicates and keeps every
// vectorID/date that collapsed into a row. Search returns the canonical vectorID/date plus
// dupCount; the full `vectorIDs`dates lists are dropped by .hdb.search unless includeDuplicates.
//
// Config (env): CAGRA_INDEX_HOME (required when enabled), CUVS_GPU_ID, CUVS_INDEX_NAME,
//   CUVS_BUILD_ALGO (IVF_PQ | nn_descent), CUVS_INS_BATCH, CUVS_GRAPH_DEGREE,
//   CUVS_INT_GRAPH_DEGREE, CUVS_NN_DESCENT_NITER (0 = cuVS default), EMBED_DIMS (shared with
//   HNSW), CUVS_SEARCH_* search-time defaults (see .hdb.cuvs.i.SEARCHSPEC; unset = cuVS default).
//
// Carried from the dual-mode reference hdb-cuvs.q with these changes: the vector table is the
// catalog role (.dm.vectors), the module load is trapped (a host without kx.cuvs keeps serving
// hnsw0/bm25 and reports why), registration goes through the extension points above instead
// of edits to hdb.q/qp.q, and a reload hook rebuilds/loads when the artifact changes. Every HDB
// (designated or not) lists the index once the shared artifact exists, so .api.listIndexes is the
// same whichever query-scaling worker answers it.

if[not `BUILD_INDEX in key `.; .ra.fatal["gpu hdb-gpu-ext.q needs the dual-mode component's hdb-ext.q loaded first"]];

CUVS_SERVE:(`cuvsServe in key CLI_ARGS) and 1=first "J"$CLI_ARGS[`cuvsServe];
// The atom-vs-vector getenv gotcha: "1"~getenv is ALWAYS false (char atom vs char vector), so the
// gate parses the value — see tests/cuvs-enable-test.q, which pins this exact expression. The
// boolean env reader .hdb.cuvs.i.envB below uses the same parse.
CUVS_ENABLED:BUILD_INDEX and CUVS_SERVE and $[0<count getenv`CUVS_ENABLE; 1=first "J"$getenv`CUVS_ENABLE; 0b];

.hdb.cuvs.i.envJ:{[k;d] v:getenv k; $[0=count v; d; "J"$v]};
.hdb.cuvs.i.envS:{[k;d] v:getenv k; $[0=count v; d; `$v]};
.hdb.cuvs.i.envF:{[k;d] v:getenv k; $[0=count v; d; "F"$v]};
// Booleans parse exactly like the CUVS_ENABLE gate above: "1" (also "1\r") -> 1b, anything else
// set -> 0b. The previous "1"~v was the atom-vs-vector trap (G2): always 0b for a set value, so
// CUVS_SEARCH_PERSISTENT=1 could never be switched on.
.hdb.cuvs.i.envB:{[k;d] v:getenv k; $[0=count v; d; 1=first "J"$v]};
.hdb.cuvs.i.fsize:{[p] @[{hcount hsym `$x}; p; 0]};

.hdb.cuvs.name     :.hdb.cuvs.i.envS[`CUVS_INDEX_NAME; `cagra0];
.hdb.cuvs.available:0b;              / kx.cuvs loaded and the index code armed
.hdb.cuvs.loaded   :0b;              / graph resident on the GPU
// Artifact location and identity, on EVERY HDB (designated or not): under query-scaling
// .api.listIndexes is answered by whichever vector worker the router picks, and the GPU index is
// nameable from every entry point, so each HDB lists it once the shared artifact exists on disk
// (the designated HDB serves it). The .maps sidecar is PART of the artifact: an index without it
// reads as ABSENT so the writer rebuilds and produces both.
.hdb.cuvs.home   :getenv `CAGRA_INDEX_HOME;
.hdb.cuvs.dims   :.hdb.cuvs.i.envJ[`EMBED_DIMS; 0];
.hdb.cuvs.metric :`IP;               / cosine == IP on unit-normalised vectors
.hdb.cuvs.stem   :{[] .hdb.cuvs.home,"/",string .hdb.cuvs.name};
.hdb.cuvs.mapFile:{[] hsym `$.hdb.cuvs.stem[],".maps"};
.hdb.cuvs.exists :{[] (0<count .hdb.cuvs.home) and all 0 < .hdb.cuvs.i.fsize each (.hdb.cuvs.stem[]),/:(".cagra";".kdb";".maps")};

// Regression guard: a DESIGNATED HDB whose CUVS_ENABLE did not enable cuVS, or a non-designated
// HDB with cuVS enabled in the env (its cagra0 searches route elsewhere)
{[]
    raw:getenv`CUVS_ENABLE;
    $[CUVS_SERVE;
        if[(0<count raw) and (not CUVS_ENABLED) and not "0"~first raw;
            .log.warn["CUVS_ENABLE=\"",raw,"\" did not enable cuVS (use exactly 1) — ",string[.hdb.cuvs.name]," unavailable on this HDB"]];
        if[(0<count raw) and not "0"~first raw;
            .log.info["cuVS enabled but this HDB is not a designated GPU server (-cuvsServe 1 absent) — ",string[.hdb.cuvs.name]," searches route elsewhere"]]];
 }[];

// ── Core/dual-mode registration (always, so every HDB answers consistently) ──
.hdb.capabilities[`cuvsCapable]:{[] CUVS_ENABLED and .hdb.cuvs.available and .hdb.cuvs.loaded};
// Default backend for the GPU index name: a clean envelope error instead of an .aiu 'index
// not found' until the real backend replaces it below
.hdb.searchBackends[.hdb.cuvs.name]:{[ps]
    `success`result`error!(0b; (); $[CUVS_ENABLED;
        "cuVS index not resident on this HDB (kx.cuvs unavailable or graph not built yet)";
        "cuVS not enabled on this HDB — needs CUVS_ENABLE=1 (env) and -cuvsServe 1 (launch designation; see CUVS_HDB_COUNT)"])};
// The index row for .hdb.indexList / .api.listIndexes, from every HDB once the artifact exists
.hdb.indexSources[`gpuCagra]:{[]
    $[.hdb.cuvs.exists[]; enlist (.dm.vectors; .hdb.cuvs.name; `cagra; `denseVector; `long$.hdb.cuvs.dims; .hdb.cuvs.metric); ()]};
// One-line status for operators (scripts/hooks.sh verify)
.hdb.cuvs.status:{[]
    $[not CUVS_SERVE; "not designated (-cuvsServe 1 absent)";
      not CUVS_ENABLED; "disabled (CUVS_ENABLE<>1 or -buildIndex 0)";
      not .hdb.cuvs.available; "kx.cuvs unavailable — ",string[.hdb.cuvs.name]," not served (hnsw0/bm25 unaffected)";
      .hdb.cuvs.loaded; "serving ",string[.hdb.cuvs.name]," (",string[count .hdb.cuvs.rowVids]," distinct vectors on GPU ",string[.hdb.cuvs.gpuid],")";
      "enabled, graph not resident (writer building, or shared artifact absent)"]
 };

if[CUVS_ENABLED;
    if[0=count .hdb.cuvs.home; .ra.fatal["CUVS_ENABLED but CAGRA_INDEX_HOME unset (the gpu component.env derives it from HDB_DIR)"]];
    // Module load, trapped: libcuvs must be on this process's LD_LIBRARY_PATH (scripts/cuvs-env.sh via
    // the launcher's core_env hook) and the kx.cuvs module under $QHOME/mod/kx
    .hdb.cuvs.available:@[{.cuvs:use`kx.cuvs; 1b}; ::;
        {[e] .log.error["gpu: kx.cuvs module unavailable (",e,") — ",string[.hdb.cuvs.name]," unavailable on this HDB; hnsw0/bm25 unaffected. Needs the kx.cuvs module under $QHOME/mod/kx and libcuvs.so on this process's LD_LIBRARY_PATH (CUVS_LIB_PATH; see components/gpu/README.md)"]; 0b}];
 ];

if[CUVS_ENABLED and .hdb.cuvs.available;
    .hdb.cuvs.gpuid    :.hdb.cuvs.i.envJ[`CUVS_GPU_ID;   0];
    .hdb.cuvs.buildAlgo:.hdb.cuvs.i.envS[`CUVS_BUILD_ALGO; `IVF_PQ];
    .hdb.cuvs.batch    :.hdb.cuvs.i.envJ[`CUVS_INS_BATCH; 250000];
    // Graph-build tuning, 0 = leave it to cuVS (the key is omitted, not sent as 0)
    .hdb.cuvs.graphDeg   :.hdb.cuvs.i.envJ[`CUVS_GRAPH_DEGREE;     0];
    .hdb.cuvs.intGraphDeg:.hdb.cuvs.i.envJ[`CUVS_INT_GRAPH_DEGREE; 0];
    .hdb.cuvs.nnIter     :.hdb.cuvs.i.envJ[`CUVS_NN_DESCENT_NITER; 0];

    // Search-time tuning per the KX cuvs module reference (search-parameters). Each row:
    // (key; env reader; env var; sentinel meaning "omit, let cuVS default"). Read once at load.
    .hdb.cuvs.searchAlgoEnum  :`SINGLE_CTA`MULTI_CTA`MULTI_KERNEL`AUTO;
    .hdb.cuvs.hashmapModeEnum :`HASH`SMALL`AUTO_HASH;
    .hdb.cuvs.i.SEARCHSPEC:(
        (`max_queries;             .hdb.cuvs.i.envJ; `CUVS_SEARCH_MAX_QUERIES;             0);
        (`itopk_size;              .hdb.cuvs.i.envJ; `CUVS_SEARCH_ITOPK_SIZE;              0);
        (`max_iterations;          .hdb.cuvs.i.envJ; `CUVS_SEARCH_MAX_ITERATIONS;          0);
        (`algo;                    .hdb.cuvs.i.envS; `CUVS_SEARCH_ALGO;                    `);
        (`team_size;               .hdb.cuvs.i.envJ; `CUVS_SEARCH_TEAM_SIZE;               0);
        (`search_width;            .hdb.cuvs.i.envJ; `CUVS_SEARCH_WIDTH;                   0);
        (`min_iterations;          .hdb.cuvs.i.envJ; `CUVS_SEARCH_MIN_ITERATIONS;          0);
        (`thread_block_size;       .hdb.cuvs.i.envJ; `CUVS_SEARCH_THREAD_BLOCK_SIZE;       0);
        (`hashmap_mode;            .hdb.cuvs.i.envS; `CUVS_SEARCH_HASHMAP_MODE;            `);
        (`hashmap_min_bitlen;      .hdb.cuvs.i.envJ; `CUVS_SEARCH_HASHMAP_MIN_BITLEN;      0);
        (`hashmap_max_fill_rate;   .hdb.cuvs.i.envF; `CUVS_SEARCH_HASHMAP_MAX_FILL_RATE;   0f);
        (`num_random_samplings;    .hdb.cuvs.i.envJ; `CUVS_SEARCH_NUM_RANDOM_SAMPLINGS;    0);
        (`rand_xor_mask;           .hdb.cuvs.i.envJ; `CUVS_SEARCH_RAND_XOR_MASK;           0);
        (`persistent;              .hdb.cuvs.i.envB; `CUVS_SEARCH_PERSISTENT;              0b);
        (`persistent_lifetime;     .hdb.cuvs.i.envF; `CUVS_SEARCH_PERSISTENT_LIFETIME;     0f);
        (`persistent_device_usage; .hdb.cuvs.i.envF; `CUVS_SEARCH_PERSISTENT_DEVICE_USAGE; 0f));
    // The two enum-typed knobs: an unrecognised env value is a config mistake, not a reason to
    // fail startup — warn and fall back to the native default (omit the key)
    .hdb.cuvs.i.searchSpecValue:{[row]
        k:row 0; rd:row 1; ev:row 2; d:row 3;
        v:rd[ev; d];
        if[k=`algo; if[not v in `,.hdb.cuvs.searchAlgoEnum;
            .log.warn["cuVS: ignoring invalid ",string[ev],"=",string[v]," — valid: ",", " sv string .hdb.cuvs.searchAlgoEnum]; v:`]];
        if[k=`hashmap_mode; if[not v in `,.hdb.cuvs.hashmapModeEnum;
            .log.warn["cuVS: ignoring invalid ",string[ev],"=",string[v]," — valid: ",", " sv string .hdb.cuvs.hashmapModeEnum]; v:`]];
        (k; v; d)
     };
    .hdb.cuvs.i.searchSpecVals:.hdb.cuvs.i.searchSpecValue each .hdb.cuvs.i.SEARCHSPEC;
    .hdb.cuvs.i.searchSpecSet :where not .hdb.cuvs.i.searchSpecVals[;1] ~' .hdb.cuvs.i.searchSpecVals[;2];
    .hdb.cuvs.searchDefaults  :(.hdb.cuvs.i.searchSpecVals[.hdb.cuvs.i.searchSpecSet;0])!(.hdb.cuvs.i.searchSpecVals[.hdb.cuvs.i.searchSpecSet;1]);
    // Merge server defaults with a per-call override, then enforce the one hard invariant cuVS
    // itself enforces: itopk_size must be >= n or search raises 'value
    .hdb.cuvs.i.searchParams:{[n;ov]
        sp:.hdb.cuvs.searchDefaults,ov;
        itkFloor:128|n;
        itk:$[`itopk_size in key sp; itkFloor|sp`itopk_size; itkFloor];
        sp,(enlist `itopk_size)!enlist itk
     };

    // Mutable state: row maps in build/insert order, all the same length as the index.
    // rowVids/rowDates are the CANONICAL (first) id/date of each collapsed group; the *All
    // variants are the full posting lists.
    .hdb.cuvs.idx        :(::);
    .hdb.cuvs.rowVids    :();
    .hdb.cuvs.rowDates   :`date$();
    .hdb.cuvs.rowVidsAll :();
    .hdb.cuvs.rowDatesAll:();
    .hdb.cuvs.rowDups    :`long$();

    // Progress + memory logging: the build is this process's memory high-water mark, so each
    // phase reports .Q.w — an OOM leaves the last phase logged
    .hdb.cuvs.i.phase:{[msg]
        w:.Q.w[];
        .log.info["cuVS: ",msg," [used ",string[`long$w[`used]%1048576],"MB heap ",string[`long$w[`heap]%1048576],"MB]"] };

    // Deterministic corpus read shared by build and map reconstruction: materialise the "e"$
    // projection first, then filter on vector length (the anymap count-each-in-WHERE nyi guard),
    // drop degenerate (zero-norm / non-finite / norm-overflow) vectors, collapse duplicates.
    // Returns ONE ROW PER DISTINCT VECTOR: vector, vectorID + date (canonical), vectorIDs + dates
    // (posting lists), dupCount.
    .hdb.cuvs.readCorpus:{[]
        raw:select vectorID, date, vector:"e"$denseVector from .dm.vectors;
        p:select from raw where .hdb.cuvs.dims = count each vector;
        t:p`vector;
        nrm:sum each t*t;
        // Component-wise finiteness is implied by the norm: squares are non-negative, so an inf
        // component gives nrm=0w and a nan component propagates
        good:(1e-12 < nrm) and (nrm < 0w) and not null nrm;
        if[any not good;
            .log.warn["cuVS: dropping ",string[count where not good]," degenerate vector(s) (zero-norm / non-finite / norm overflow)"]];
        p:p where good;
        .hdb.cuvs.i.collapse p
     };

    // Collapse exact-duplicate vectors into one row each, carrying the full posting list. Group
    // on an md5 FINGERPRINT of each vector's bytes (not the vectors themselves: `group` over large
    // values would retain a second copy of the corpus), re-check exactness inside every multi-row
    // bucket, and keep canonical order = ascending first row index so build order equals load order.
    .hdb.cuvs.i.collapse:{[p]
        if[0=count p; :p];
        fp:{md5 "c"$-8!x} each p`vector;
        v:p`vector;
        buckets:raze {[v;ix] $[1=count ix; enlist ix; ix value group v ix]}[v] each value group fp;
        buckets:buckets iasc first each buckets;
        canon:first each buckets;
        res:flip `vector`vectorID`date`vectorIDs`dates`dupCount!(
            v canon;
            (p`vectorID) canon;
            (p`date) canon;
            (p`vectorID) @/: buckets;
            (p`date)     @/: buckets;
            `long$count each buckets);
        dup:count where 1 < res`dupCount;
        .log.info["cuVS: collapsed ",string[count p]," rows -> ",string[count res]," distinct vectors (",string[dup]," duplicated contents, largest group ",string[max res`dupCount],")"];
        res
     };

    // Unit-normalise the rows (cosine == IP on unit vectors): kx.cuvs's normalise when the module
    // is resident, otherwise the q fallback. The module function is resolved under a trap and must
    // be a function — an explicit presence check, NOT a trap around the call: a trap handler
    // receives the error TEXT, not m (G3: the fallback ran on a string and signalled 'type), and a
    // genuine .cuvs failure must surface rather than be hidden behind a CPU result. (::) is itself
    // type 101h, so the absent case is excluded by match, not by type alone.
    .hdb.cuvs.normalize:{[m]
        f:@[{.cuvs.cagra.normalize}; ::; {[e] (::)}];
        $[(not (::)~f) and (type f) within 100 112h; f m; .hdb.cuvs.i.normalizeQ m]
     };
    // The q fallback keeps the vectors REAL: sqrt of a real sum is a float, and x%'float promotes
    // every row to 9h, which .cuvs.cagra.insert rejects with 'type. A zero row divides 0 by 0 and
    // comes back as null components (0N 0Ne, which is what .cuvs.cagra.normalize returns for it
    // too), never a signal; readCorpus has already dropped zero-norm rows before a build.
    .hdb.cuvs.i.normalizeQ:{[m] "e"$m%'sqrt sum each m*m};

    // Build-param dict for .cuvs.cagra.init: gpuid/metric/build_algo/graph_degree/
    // intermediate_graph_degree + nn_descent_niter are the entire build-side tuning surface the
    // module accepts (`dims is NOT among them: dimensionality is fixed by the first insert)
    .hdb.cuvs.i.buildParams:{[]
        ip:`gpuid`metric`build_algo!(.hdb.cuvs.gpuid; .hdb.cuvs.metric; .hdb.cuvs.buildAlgo);
        if[0<.hdb.cuvs.graphDeg;    ip[`graph_degree]:.hdb.cuvs.graphDeg];
        if[0<.hdb.cuvs.intGraphDeg; ip[`intermediate_graph_degree]:.hdb.cuvs.intGraphDeg];
        if[(0<.hdb.cuvs.nnIter) and .hdb.cuvs.buildAlgo=`nn_descent; ip[`nn_descent_niter]:.hdb.cuvs.nnIter];
        ip
     };
    // Guarded init: a tuned init falls back to the minimal dict rather than failing the build —
    // LOUDLY; an untuned init calls straight through so a genuine failure still propagates
    .hdb.cuvs.i.init:{[]
        ip:.hdb.cuvs.i.buildParams[];
        base:`gpuid`metric`build_algo#ip;
        .log.info["cuVS: init params ",-3!ip];
        $[ip~base;
            .cuvs.cagra.init ip;
            @[.cuvs.cagra.init; ip;
                {[b;e] .log.warn["cuVS: init rejected tuning keys (",e,") — falling back to minimal init; graph degree NOT applied"]; .cuvs.cagra.init b}[base]]]
     };

    // BUILD + persist. Insert uses a projection, not a closure over locals.
    .hdb.cuvs.build:{[]
        if[not .dm.vectors in tables`.; .log.warn["cuVS: vectors absent; skip build"]; :0b];
        .hdb.cuvs.i.phase["reading corpus"];
        p:.hdb.cuvs.readCorpus[];
        if[0=count p; .log.info["cuVS: no indexable rows yet; skip build"]; :0b];
        .hdb.cuvs.i.phase["normalizing ",string[count p]," distinct vectors"];
        M:.hdb.cuvs.normalize p`vector;
        n:count M;
        n2:sum each M*M;
        if[0.01 < max abs 1f - n2;
            '"cuVS: normalize did not produce unit-norm rows (norm2 range ",string[min n2],"-",string[max n2],") — check .cuvs.cagra.normalize"];
        p:(cols[p] except `vector)#p;
        .Q.gc[];
        idx:.hdb.cuvs.i.init[];
        {[ix;m;rows]
            .hdb.cuvs.i.phase["inserting rows ",string[first rows],"-",string[last rows]];
            .cuvs.cagra.insert[ix; m rows]}[idx;M] each .hdb.cuvs.batch cut til n;
        system "mkdir -p ",.hdb.cuvs.home;
        @[{.cuvs.cagra.write[x;y]}[idx]; .hdb.cuvs.stem[]; {[e] .log.error["cuVS: persist failed: ",e]}];
        .hdb.cuvs.i.persistMaps p;
        .hdb.cuvs.idx:idx;
        .hdb.cuvs.i.setMaps p;
        .hdb.cuvs.loaded:1b;
        .log.info[("cuVS: built CAGRA index %d distinct vectors (%d source rows) -> %s (GPU %d)";
            n; sum p`dupCount; .hdb.cuvs.stem[]; .hdb.cuvs.gpuid)];
        p:M:();
        .Q.gc[];
        1b
     };
    // Persist the row maps beside the index, WITHOUT the vectors (already in the .cagra file)
    .hdb.cuvs.i.persistMaps:{[p]
        @[{.hdb.cuvs.mapFile[] set (cols[x] except `vector)#x}; p; {[e] .log.error["cuVS: map persist failed: ",e]}];
     };
    // Row maps, set identically by build and load. vectorID stays a STRING (as hnsw0 returns it)
    .hdb.cuvs.i.setMaps:{[p]
        .hdb.cuvs.rowVids    :p`vectorID;
        .hdb.cuvs.rowDates   :p`date;
        .hdb.cuvs.rowVidsAll :p`vectorIDs;
        .hdb.cuvs.rowDatesAll:p`dates;
        .hdb.cuvs.rowDups    :p`dupCount;
     };
    // Load into GPU memory + read the row map off disk. Never re-derive maps from the corpus.
    .hdb.cuvs.load:{[]
        if[.hdb.cuvs.loaded; :1b];
        if[not .hdb.cuvs.exists[]; '"cuVS: no on-disk index + .maps at ",.hdb.cuvs.stem[]," (writer not built yet?)"];
        idx:.cuvs.cagra.read[.hdb.cuvs.stem[]; .hdb.cuvs.gpuid];
        p:get .hdb.cuvs.mapFile[];
        cnt:.cuvs.cagra.count idx;
        if[cnt <> count p;
            '"cuVS: index count (",string[cnt],") != persisted map rows (",string[count p],") — inconsistent artifact, rebuild"];
        .hdb.cuvs.idx:idx;
        .hdb.cuvs.i.setMaps p;
        .hdb.cuvs.loaded:1b;
        .log.info[("cuVS: loaded CAGRA index onto GPU %d (%d distinct vectors, %d source rows)"; .hdb.cuvs.gpuid; cnt; sum p`dupCount)];
        1b
     };
    .hdb.cuvs.ensureLoaded:{[] if[not .hdb.cuvs.loaded; .hdb.cuvs.load[]]};

    // Startup: build-if-missing on the writer, then warm the GPU index. A non-writer can warm
    // only an artifact that already exists when it starts (the timer below retries).
    .hdb.cuvs.ensureBuilt:{[]
        if[not VECTOR_WRITER;
            if[not .hdb.cuvs.exists[];
                .log.info["cuVS: not writer; shared index absent at startup — ",string[.hdb.cuvs.name]," unavailable until it appears"]; :()];
            .log.info["cuVS: warming shared index at startup"];
            .hdb.cuvs.ensureLoaded[];
            :()];
        if[not .hdb.cuvs.exists[];
            .log.info["cuVS: no on-disk index; building (writer)"];
            .hdb.cuvs.build[]];
        if[not .hdb.cuvs.exists[];
            .log.info["cuVS: no indexable rows; ",string[.hdb.cuvs.name]," unavailable until the first build"]; :()];
        .log.info["cuVS: warming index at startup"];
        .hdb.cuvs.ensureLoaded[];
     };

    // Search backend: SAME `ps` dict as .aiu.search in, SAME `success`result`error envelope out
    // (result carries vectorID + date + __distance so .hdb.search's rename/filter/trim serves
    // both backends), plus dupCount and the vectorIDs/dates posting lists. .Q.trp so the HDB log
    // gets a backtrace while the caller gets the short envelope.
    .hdb.cuvs.search:{[ps]
        .Q.trp[.hdb.cuvs.i.search; ps;
            {[e;bt] .log.error["cuVS search failed: ",e,"\n",.Q.sbt bt];
                    `success`result`error!(0b; (); "cuVS search: ",e)}]
     };
    .hdb.cuvs.i.search:{[ps]
        if[not .hdb.cuvs.loaded; '"cuVS: index not resident (not built yet, or shared artifact absent)"];
        vec:"e"$first first value ps`vectors;      / vectors: (enlist name)!enlist enlist vec
        n  :ps`n;
        qv :.hdb.cuvs.normalize enlist vec;
        ov :$[`searchParams in key ps; ps`searchParams; ()!()];
        sp :.hdb.cuvs.i.searchParams[n; ov];
        // A multi-query call returns one (distances; neighbours) pair PER query; a single query
        // returns the bare pair. Discriminate on nesting.
        res :.cuvs.cagra.search[.hdb.cuvs.idx; qv; n; sp];
        pair:$[0h=type res 0; first res; res];
        dist:pair 0;
        rows:"j"$pair 1;
        if[not 7h=type rows; '"cuVS: unexpected search result shape (elem types ",.Q.s1[type each pair],")"];
        // CAGRA pads a short result set with sentinel neighbours (negative / past the end); q
        // indexing wraps on a negative index, so drop them and mask dist with the same positions
        keep:where (rows >= 0) and rows < count .hdb.cuvs.rowVids;
        rows:rows keep;
        dist:dist keep;
        tbl:flip (`vectorID`date`dupCount`vectorIDs`dates,enlist `$"__distance")!(
            .hdb.cuvs.rowVids rows; .hdb.cuvs.rowDates rows; .hdb.cuvs.rowDups rows;
            .hdb.cuvs.rowVidsAll rows; .hdb.cuvs.rowDatesAll rows; dist);
        `success`result`error!(1b; tbl; "")
     };

    // ── Registration through the dual-mode / core extension points ──────
    .hdb.searchBackends[.hdb.cuvs.name]:.hdb.cuvs.search;
    // After a reload/refresh: the writer rebuilds only when the artifact is absent (delete it to
    // force a rebuild — CAGRA has no incremental append); a reader loads it once it appears. The
    // writer ALSO loads an artifact it has not got resident (a startup load that failed, or an
    // artifact that appeared from elsewhere) — otherwise it would stay non-capable until restart.
    .hdb.hooks.afterLoad[`gpuCagra]:{[mode]
        if[VECTOR_WRITER and not .hdb.cuvs.exists[];
            .hdb.cuvs.loaded:0b;
            @[.hdb.cuvs.build; ::; {.log.error["cuVS: rebuild after reload failed, ",string[.hdb.cuvs.name]," unavailable: ",x]}]];
        if[(not .hdb.cuvs.loaded) and .hdb.cuvs.exists[];
            @[.hdb.cuvs.ensureLoaded; ::; {.log.warn["cuVS: index load after reload failed: ",x]}]];
     };
    if[not VECTOR_WRITER;
        .timer.funcs[`cuvsReaderRetry]:{[]
            if[(not .hdb.cuvs.loaded) and .hdb.cuvs.exists[];
                .log.info["cuVS: shared index appeared — loading"];
                @[.hdb.cuvs.ensureLoaded; ::; {.log.warn["cuVS: shared index load failed: ",x]}]]}];
    // Startup build/warm, trapped: a CAGRA failure must never take down the process, which is
    // also the HNSW/BM25 writer. A tool that loads this file read-only (tests/cuvs-diagnose.q)
    // sets .hdb.cuvs.autoStart:0b beforehand.
    if[$[`autoStart in key `.hdb.cuvs; .hdb.cuvs.autoStart; 1b];
        @[.hdb.cuvs.ensureBuilt; ::; {[e] .log.error["cuVS: build/load FAILED, ",string[.hdb.cuvs.name]," unavailable (hnsw0/bm25 unaffected): ",e]}]];
 ];

.metrics.collectors[`gpuCagra]:{[]
    raze (
        .metrics.g[`hdb_cuvs_enabled;  "1 when this HDB is a designated cuVS server with CUVS_ENABLE=1 and -buildIndex 1.";CUVS_ENABLED];
        .metrics.g[`hdb_cuvs_loaded;   "1 when the CAGRA graph is resident on the GPU (.hdb.capability`cuvsCapable).";.hdb.capability`cuvsCapable];
        .metrics.g[`hdb_cuvs_vectors;  "Distinct vectors in the resident CAGRA index; 0 when not loaded.";$[.hdb.cuvs.loaded; count .hdb.cuvs.rowVids; 0]]
    )
 };
.log.info["gpu: CAGRA extension — ",.hdb.cuvs.status[]];
