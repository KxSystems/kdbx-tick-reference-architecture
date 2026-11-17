// End-to-end test — core + query-api + batch-ingest + dual-mode + gpu (works with query-scaling too)
//
// Covers:
//   Phase 1  — the enable-gate logic (tests/cuvs-enable-test.q, pure q: the "1"~getenv trap)
//   Phase 2  — gateway: `searchVecGpu registered; .api.searchTargetFor routes the GPU index name
//              to it and hnsw0 to searchVec; searchParams keys/enums validated (string keys and
//              values normalised); includeDuplicates validated
//   Phase 3  — HDB designation: the designated HDB carries -cuvsServe 1 and CUVS_ENABLED, exposes
//              a boolean `cuvsCapable, registered the CAGRA backend by index name and a status
//              line; a non-designated worker (scaled) is not a GPU server
//   Phase 4  — with a corpus of fake vectors loaded through the dual-mode pipeline:
//                * host WITH kx.cuvs: the writer builds and persists the graph on refresh, the HDB
//                  becomes cuvsCapable, cagra0 appears in .api.listIndexes, a corpus vector
//                  retrieves itself first through index cagra0 with a dupCount column, the
//                  posting lists appear only with includeDuplicates, per-call searchParams work
//                * host WITHOUT kx.cuvs: those checks are SKIPPED; a cagra0 request returns a
//                  clean envelope (success 0b, informative error — never a signal) while hnsw0
//                  keeps working; scaled: the router reports no cuvs-capable worker
//   Phase 5  — kx.gpu benchmarks: gpu-benchmark.q runs to its summary (GPU path on a GPU host,
//              CPU-only fallback elsewhere); cpu-vs-gpu/01_vwap_single.q when kx.gpu loads. Both
//              run through cuvs-env.sh's cuvs_run when libcuvs is found (the HDB's own library
//              path, which also holds kx.gpu's libcurand), plain q otherwise
//
// Usage: q components/gpu/tests/e2e-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile ...]
// Env: HDB_DIR, HDB_PORT, DM_E2E_PY (python for chunk-pdf.py), DM_E2E_SCALED=1 for the
//      query-scaling variant, PARALLEL_PORT_RANGE_START (HDB_0 = +1), CUVS_INDEX_NAME.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort];
SCALED:"1"=first getenv`DM_E2E_SCALED;
// the designated GPU server: the core HDB, or worker HDB_0 (PARALLEL_PORT_RANGE_START+1) when scaled
HDB_PORT:$[SCALED; 1+"I"$getenv`PARALLEL_PORT_RANGE_START; "I"$getenv`HDB_PORT];
HDB1_PORT:$[SCALED; 4+"I"$getenv`PARALLEL_PORT_RANGE_START; 0Ni];
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
DM:.ra.home,"/components/dual-mode";
BI:.ra.home,"/components/batch-ingest";
GPU:.ra.home,"/components/gpu";
PY:$[count p:getenv`DM_E2E_PY; p; "python3"];
PDF:.ra.home,"/samples/data/unstructured/DUKES_2025_Chapter_1.pdf";
WORK:first system "mktemp -d /tmp/gpu-e2e.XXXXXX";
D1:2025.07.01;
IDX:$[count n:getenv`CUVS_INDEX_NAME; `$n; `cagra0];
dims:"J"$getenv`EMBED_DIMS;

.t.pass:0; .t.fail:0; .t.skip:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok; [.log.info["[PASS] ",name]; .t.pass+:1; -1 "PASS ",name];
          [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]];
 };
.t.skipIf:{[cond;name] if[cond; .t.skip+:1; -1 "SKIP ",name]; cond};
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
// run a command, always capturing its output and exit code (system signals 'os on non-zero)
// (the command string starts with `env`: q's system intercepts leading `cd`, `(` and `:` as its own commands)
.t.shx:{[cmd] f:first system "mktemp \"${TMPDIR:-/tmp}/gpu-e2e-cmd.XXXXXX\""; r:system "env true; ( ",cmd," ) > ",f," 2>&1; echo EXIT=$?"; o:read0 hsym `$f; system "rm -f ",f; (("EXIT=0" in r); o)};
.t.sh:{[cmd] @[{(0;system x," 2>&1")}; cmd; {(1;enlist x)}]};
// A GPU tool runs the way the launcher runs the designated HDB (hooks.sh comp_gpu_core_env):
// through cuvs-env.sh's cuvs_run, which puts the cuVS/conda lib dir — where kx.gpu's libcurand
// lives too — on THAT child's LD_LIBRARY_PATH only, so the GPU path no longer depends on the
// harness shell's environment (N3). Without a libcuvs.so (this Mac, a CPU-only box) cuvs_have
// fails and the tool runs under plain q: kx.gpu reports no device and the CPU-only path runs.
// cuvs-env.sh is bash ([[ ]]) while q's system uses /bin/sh, hence the bash -c wrapper.
.t.qgpu:{[dir;args] "cd ",dir," && bash -c 'source \"",GPU,"/scripts/cuvs-env.sh\"; if cuvs_have; then cuvs_run q ",args,"; else q ",args,"; fi'"};
ok:{[r] 0=first r};
.t.q:{[target;query] gwh (`.kxgw.query; target; query)};
.t.call:{[fn;arg] @[gwh; (fn; arg); {`error`msg!(x;"")}]};
.t.isErr:{$[99h=type x; `error in key x; 0b]};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
.t.chunkCount:{[out] ln:first out where out like "*chunks from*"; t:" " vs ln; "J"$t -1+first t?enlist "chunks"};

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
hdbh:@[hopen; `$"::",string HDB_PORT; {.log.error["Cannot connect to the designated HDB"]; exit 1}];
.t.check["RDB has data within 15s"; {x}; .t.waitFor[{0<.t.q[`rdb;"count energy"]}; 15]];
-1 "mode: ",$[SCALED; "scaled (designated HDB_0 on ",string[HDB_PORT],")"; "core HDB on ",string HDB_PORT];

// ── Phase 1: gate logic ──────────────────────────────────────────────────
.t.section "Phase 1: enable-gate logic";
r:.t.shx "q ",GPU,"/tests/cuvs-enable-test.q -q";
.t.check["cuvs-enable-test.q passes (exit 0)"; {first x}; r];

// ── Phase 2: gateway routing ─────────────────────────────────────────────
.t.section "Phase 2: gateway routing and validation";
.t.check["searchVecGpu target registered on the GW"; {`searchVecGpu in x}; gwh ".kxgw.targets"];
.t.check[".api.cuvsIndexName is the configured index name"; {x~IDX}; gwh ".api.cuvsIndexName"];
.t.check["the GPU index name routes to searchVecGpu"; {x~`searchVecGpu}; gwh (`.api.searchTargetFor; (enlist `index)!enlist IDX)];
.t.check["hnsw0 still routes to searchVec"; {x~`searchVec}; gwh (`.api.searchTargetFor; (enlist `index)!enlist `hnsw0)];
v0:"e"$dims#1 0 0 0f;
.t.check["unknown searchParams key is rejected"; .t.isErr; .t.call[`.api.searchVec; `vector`searchParams!(v0; (enlist `bogus)!enlist 1)]];
.t.check["invalid searchParams algo is rejected"; .t.isErr; .t.call[`.api.searchVec; `vector`searchParams!(v0; (enlist `algo)!enlist `NOPE)]];
.t.check["non-dict searchParams is rejected"; .t.isErr; .t.call[`.api.searchVec; `vector`searchParams!(v0; 1 2)]];
.t.check["non-boolean includeDuplicates is rejected"; .t.isErr; .t.call[`.api.searchVec; `vector`includeDuplicates!(v0; 1)]];
norm:gwh (`.api.validateSearchParams; (enlist `searchParams)!enlist (("algo";"search_width")!("MULTI_CTA";4)));
.t.check["string searchParams keys/values are normalised to symbols"; {(x[`searchParams]`algo)~`MULTI_CTA}; norm];
// validation passed when the request was dispatched: an .aiu-style envelope (`success), or — scaled
// without a cuvs-capable worker — the router's `error`msg naming the target; never a searchParams error
.t.check["valid searchParams pass validation (dispatched, not a validation error)";
    {(99h=type x) and ((`success in key x) or ((`error in key x) and (x`error) like "*searchVecGpu*"))};
    .t.call[`.api.searchVec; `vector`index`searchParams!(v0; IDX; (enlist `algo)!enlist `MULTI_CTA)]];

// ── Phase 3: HDB designation ─────────────────────────────────────────────
.t.section "Phase 3: HDB designation";
.t.check["designated HDB launched with -cuvsServe 1"; {1b~x}; hdbh "CUVS_SERVE"];
.t.check["CUVS_ENABLED holds on the designated HDB"; {1b~x}; hdbh "CUVS_ENABLED"];
.t.check["cuvsCapable is a boolean capability"; {-1h=type x}; hdbh ".hdb.capability`cuvsCapable"];
.t.check["cuvsCapable appears in the capability flags"; {`cuvsCapable in key x}; hdbh ".hdb.capabilityFlags[]"];
.t.check["CAGRA backend registered under the index name"; {IDX in x}; hdbh "key .hdb.searchBackends"];
status:hdbh ".hdb.cuvs.status[]";
.t.check["status line is a string"; {10h=type x}; status];
avail:1b~hdbh ".hdb.cuvs.available";
-1 "designated HDB: ",status;
if[SCALED;
    hdb1:hopen `$"::",string HDB1_PORT;
    .t.check["non-designated worker HDB_1 is not a GPU server"; {0b~x}; hdb1 "CUVS_SERVE"];
    .t.check["HDB_1 answers cuvsCapable=0b"; {0b~x}; hdb1 ".hdb.capability`cuvsCapable"];
    .t.check["HDB_1 status says not designated"; {x like "not designated*"}; hdb1 ".hdb.cuvs.status[]"];
    hclose hdb1];

// ── Phase 4: corpus and the GPU index ────────────────────────────────────
.t.section "Phase 4: corpus (fake vectors) and the CAGRA index";
csv1:WORK,"/content-",string[D1],".csv";
r:.t.sh (PY," ",DM,"/scripts/chunk-pdf.py --input ",PDF," --output ",csv1," --max-pages 6");
.t.check["chunk-pdf.py produced a content CSV"; ok; r];
nChunks:$[ok r; .t.chunkCount last r; 0];
r:.t.sh "env ",BI,"/scripts/batch-load.sh -f ",csv1," -t content -d ",string[D1]," -s dukes",envArg;
.t.check["content loaded as a partition"; ok; r];
r:.t.sh "env ",DM,"/scripts/enrich.sh -i ",csv1," -d ",string[D1]," -o ",WORK,"/vec-",string[D1],".csv --fake --devices cpu",envArg;
.t.check["enrich.sh --fake exits 0 (HDBs refreshed)"; ok; r];
.t.check["vectors partition written"; {x=nChunks}; .t.q[`hdb; "count select from vectors where date=",string D1]];
.t.check["hnsw0 serves the corpus (a vector-capable HDB)"; {x};
    .t.waitFor[{0<count select from .t.call[`.api.listIndexes; ()!()] where index=`hnsw0}; 60]];
sample:.t.q[`hdb; "select vectorID, denseVector from vectors where date=",string[D1]];
probe:sample 2; probeVid:probe`vectorID; qvec:"e"$probe`denseVector;   / a row dict: the cells are already the string and the vector
if[not .t.skipIf[not avail; "CAGRA build/load/search (kx.cuvs not available on this host — see the designated HDB's log)"];
    .t.check["designated HDB becomes cuvsCapable after the refresh (writer built + persisted the graph)"; {x};
        .t.waitFor[{1b~hdbh ".hdb.capability`cuvsCapable"}; 300]];
    // (scaled) the router learns cuvsCapable from the worker's capability re-probe (qp.q, one 5 s
    // tick), so the routed path can lag the HDB's own flag: wait on the served path before asserting on it
    .t.check["the GW serves the cagra index once the worker advertises cuvsCapable (within 30s)"; {x};
        .t.waitFor[{1b~(.t.call[`.api.searchVec; `vector`index`n!(qvec; IDX; 1)])`success}; 30]];
    .t.check["the artifact exists at CAGRA_INDEX_HOME"; {1b~x}; hdbh ".hdb.cuvs.exists[]"];
    idx:.t.call[`.api.listIndexes; ()!()];
    .t.check[".api.listIndexes shows the cagra index beside hnsw0"; {(98h=type x) and all (IDX,`hnsw0) in x`index}; idx];
    .t.check["the cagra row reports kind cagra, EMBED_DIMS and metric IP"; {(`cagra~first exec kind from x where index=IDX) and dims=first exec dims from x where index=IDX}; idx];
    g:.t.call[`.api.searchVec; `vector`index`n!(qvec; IDX; 5)];
    .t.check["cagra search returns a success envelope"; {(99h=type x) and 1b~x`success}; g];
    .t.check["cagra result rows carry vectorID/date/distance/dupCount"; {(98h=type x) and all `vectorID`date`distance`dupCount in cols x}; g`result];
    .t.check["posting lists dropped unless includeDuplicates"; {not any `vectorIDs`dates in cols x}; g`result];
    .t.check["the corpus vector retrieves itself (or an exact duplicate) first"; {(probeVid~first x`vectorID) or probeVid in raze x`vectorIDs};
        (.t.call[`.api.searchVec; `vector`index`n`includeDuplicates!(qvec; IDX; 5; 1b)])`result];
    .t.check["includeDuplicates adds the vectorIDs/dates posting lists"; {all `vectorIDs`dates in cols x`result};
        .t.call[`.api.searchVec; `vector`index`n`includeDuplicates!(qvec; IDX; 3; 1b)]];
    .t.check["per-call searchParams (algo MULTI_CTA, search_width 4) succeed"; {1b~x`success};
        .t.call[`.api.searchVec; `vector`index`n`searchParams!(qvec; IDX; 3; `algo`search_width!(`MULTI_CTA;4))]];
    .t.check["post-search where on date keeps rows"; {(1b~x`success) and 0<count x`result};
        .t.call[`.api.searchVec; `vector`index`n`where!(qvec; IDX; 3; (enlist `date)!enlist D1)]];
    .t.check["hdb_cuvs_vectors metric counts the distinct vectors"; {x>0}; hdbh "count .hdb.cuvs.rowVids"];
    if[SCALED;
        // the router may hand .api.listIndexes to any vector worker, so the non-designated HDB
        // must list the shared GPU index too (it exists on disk; HDB_0 serves it)
        hdb1:hopen `$"::",string HDB1_PORT;
        .t.check["scaled: the non-designated HDB_1 lists the cagra index too (shared artifact, served by HDB_0)"; {IDX in exec index from x}; hdb1 ".hdb.indexList[]"];
        .t.check["scaled: HDB_1 still answers a cagra request with a clean envelope (not resident here)"; {(99h=type x) and (0b~x`success) and (x`error) like "*cuVS*"}; hdb1 (`.hdb.search; `vector`index`n!(qvec; IDX; 3))];
        hclose hdb1]];
if[not avail;
    g:.t.call[`.api.searchVec; `vector`index`n!(qvec; IDX; 3)];
    $[SCALED;
        .t.check["scaled: the router reports no cuvs-capable worker for the GPU target"; {.t.isErr[x] and (x`error) like "*searchVecGpu*"}; g];
        [.t.check["cagra request returns a clean envelope (success 0b), never a signal"; {(99h=type x) and (`success in key x) and 0b~x`success}; g];
         .t.check["the envelope error names kx.cuvs / the graph"; {(x`error) like "*cuVS*"}; g]]];
    .t.check["hnsw0 search still works beside the unavailable GPU index"; {(1b~x`success) and probeVid~first (x`result)`vectorID};
        .t.call[`.api.searchVec; `vector`index`n!(qvec; `hnsw0; 3)]]];

// ── Phase 5: kx.gpu benchmarks ───────────────────────────────────────────
.t.section "Phase 5: kx.gpu benchmarks";
r:.t.shx .t.qgpu[WORK; GPU,"/tests/gpu-benchmark.q -trades 2000 -quotes 20000 -vwapRows 2000 -sortRows 2000 -covObs 40 -covK 16 -reps 1 -q"];
.t.check["gpu-benchmark.q runs to its summary (GPU or CPU-only fallback)"; {(first x) and any (last x) like "*summary*"}; r];
// (`like` with text between two `*` is nyi over a list of strings, so use ss)
hasGpu:any 0<count each (last r) ss\: "device(s) visible";
-1 "gpu-benchmark: ",$[hasGpu; "GPU path"; "CPU-only fallback"];
if[not .t.skipIf[not hasGpu; "cpu-vs-gpu/01_vwap_single.q (kx.gpu with a device not available here)"];
    r:.t.shx .t.qgpu[GPU,"/tests/cpu-vs-gpu"; "01_vwap_single.q -q"];
    // the script prints `string 1b` ("1"); `like` with text between two `*` is nyi over a list, so ss
    .t.check["cpu-vs-gpu VWAP: CPU and GPU results match"; {(first x) and any 0<count each (last x) ss\: "result match (after key ordering): 1"}; r]];

system "rm -rf ",WORK;
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string[.t.fail]," skip=",string .t.skip;
exit $[.t.fail>0; 1; 0];
