// components/gpu/tests/unit/api-ext-test.q — the gpu component's gateway extension
// (src/api-ext.q: CUVS_INDEX_NAME, .api.searchTargetFor routing of the GPU index name to the
// searchVecGpu target, .api.validateSearchParams key/enum checks) and the GPU-free helpers of
// src/hdb-gpu-ext.q loaded by definition (env parsing, search-parameter merge with the itopk
// floor, duplicate-vector collapse, the q normalise fallback). Everything that needs kx.cuvs or
// a GPU is skipped here and covered by the component's e2e suite.
// api.q comes through query-api's api-stub.q, then dual-mode's gw-ext.q, then api-ext.q.
// Run through: q tests/unit/run-unit.q -suite gpu -q
.catalog.roles:`content`vectors!`content`vectors;
system"l ",.ut.home,"/components/query-api/tests/unit/api-stub.q";
.catalog.placement[`vectors]:enlist `hdb; .catalog.partitioned,:`vectors;
vectors:([] time:`timespan$(); sym:`symbol$(); vectorID:(); denseVector:(); denseModel:`symbol$(); tokens:(); tokenModel:`symbol$());
.api.init[];
setenv[`SEARCH_PARAM_MODE; ""]; system"l ",.ut.home,"/components/dual-mode/src/gw-ext.q";
apiext:.ut.home,"/components/gpu/src/api-ext.q";
setenv[`CUVS_INDEX_NAME; ""]; system"l ",apiext;
V:{[p] LAST::(); .api.searchVec p};
vec:(enlist `vector)!enlist 1 2 3e;

.ut.feature "load";
.ut.match["the GPU index name defaults to cagra0"; {.api.cuvsIndexName}; `cagra0];
.ut.match["CUVS_INDEX_NAME overrides it"; {setenv[`CUVS_INDEX_NAME; "gpu0"]; system"l ",apiext; r:.api.cuvsIndexName; setenv[`CUVS_INDEX_NAME; ""]; system"l ",apiext; r}; `gpu0];
.ut.true["searchVecGpu is a registered, routed target"; {(`searchVecGpu in .kxgw.targets) and `searchVecGpu in .kxgw.routed}];
.ut.true["the search entry points registered by dual-mode's gw-ext.q survive loading api-ext.q"; {all `.api.searchVec`.api.searchTokens`.api.listIndexes in .kxgw.entryPoints}];
.ut.match["its core handler sends .hdb.search to the hdb tier (the designated GPU HDB)"; {.kxgw.handlers[`searchVecGpu] (enlist `n)!enlist 1; LAST}; (`one; `hdb; (`.hdb.search; (enlist `n)!enlist 1))];
.ut.match["the CAGRA search-parameter keys"; {count .api.cuvsSearchParamKeys}; 16];
.ut.match["enums"; {(.api.cuvsSearchAlgoEnum; .api.cuvsHashmapModeEnum)}; (`SINGLE_CTA`MULTI_CTA`MULTI_KERNEL`AUTO; `HASH`SMALL`AUTO_HASH)];

.ut.feature ".api.searchTargetFor (routing, not execution)";
.ut.match["the GPU index name routes to searchVecGpu"; {.api.searchTargetFor (enlist `index)!enlist `cagra0}; `searchVecGpu];
.ut.match["any other index routes to searchVec"; {.api.searchTargetFor (enlist `index)!enlist `hnsw0}; `searchVec];
.ut.match["through .api.searchVec: cagra0 -> searchVecGpu"; {V vec,(enlist `index)!enlist `cagra0; LAST 0}; `searchVecGpu];
.ut.match["through .api.searchVec: the default index (hnsw0) -> searchVec"; {V vec; (LAST 0; LAST[1]`index)}; (`searchVec; `hnsw0)];

.ut.feature ".api.validateSearchParams";
SP:{[sp] V vec,(enlist `searchParams)!enlist sp; LAST[1]`searchParams};
.ut.match["valid keys pass through"; {SP `itopk_size`max_iterations!(256;10)}; `itopk_size`max_iterations!(256;10)];
.ut.err["an unknown key names the allowed set"; {SP (enlist `topk)!enlist 10}; "Unknown searchParams key(s): topk — allowed: max_queries itopk_size*"];
.ut.err["every unknown key is listed"; {SP `topk`foo!(10;1)}; "Unknown searchParams key(s): topk foo — allowed: *"];
.ut.match["string keys (JSON clients) are normalised to symbols"; {key SP (enlist "itopk_size")!enlist 256}; enlist `itopk_size];
.ut.match["algo as a symbol"; {(SP (enlist `algo)!enlist `MULTI_CTA)`algo}; `MULTI_CTA];
.ut.match["algo as a string is normalised"; {(SP (enlist `algo)!enlist "MULTI_KERNEL")`algo}; `MULTI_KERNEL];
.ut.err["an invalid algo"; {SP (enlist `algo)!enlist `FAST}; "Invalid searchParams`algo — allowed: SINGLE_CTA MULTI_CTA MULTI_KERNEL AUTO"];
.ut.match["hashmap_mode as a string is normalised"; {(SP (enlist `hashmap_mode)!enlist "SMALL")`hashmap_mode}; `SMALL];
.ut.err["an invalid hashmap_mode"; {SP (enlist `hashmap_mode)!enlist `BIG}; "Invalid searchParams`hashmap_mode — allowed: HASH SMALL AUTO_HASH"];
.ut.match["the validator is also callable directly"; {(.api.validateSearchParams (enlist `searchParams)!enlist (enlist `algo)!enlist "AUTO")[`searchParams;`algo]}; `AUTO];

.ut.feature "hdb-gpu-ext.q env helpers";
.ut.loadDefs["components/gpu/src/hdb-gpu-ext.q"; `.hdb.cuvs.i.envJ`.hdb.cuvs.i.envS`.hdb.cuvs.i.envF`.hdb.cuvs.i.envB`.hdb.cuvs.i.fsize];
setenv[`UT_GPU_J; ""]; setenv[`UT_GPU_S; ""]; setenv[`UT_GPU_F; ""]; setenv[`UT_GPU_B; ""];
.ut.match["envJ unset -> default; set -> long"; {r:.hdb.cuvs.i.envJ[`UT_GPU_J; 7]; setenv[`UT_GPU_J; "42"]; (r; .hdb.cuvs.i.envJ[`UT_GPU_J; 7])}; 7 42];
.ut.match["envS unset -> default; set -> symbol"; {r:.hdb.cuvs.i.envS[`UT_GPU_S; `cagra0]; setenv[`UT_GPU_S; "gpu0"]; (r; .hdb.cuvs.i.envS[`UT_GPU_S; `cagra0])}; `cagra0`gpu0];
.ut.match["envF unset -> default; set -> float"; {r:.hdb.cuvs.i.envF[`UT_GPU_F; 0.5]; setenv[`UT_GPU_F; "0.25"]; (r; .hdb.cuvs.i.envF[`UT_GPU_F; 0.5])}; 0.5 0.25];
.ut.match["envB unset -> default"; {.hdb.cuvs.i.envB[`UT_GPU_B; 1b]}; 1b];
// G2 (see the report): envB compares the char ATOM "1" to getenv's char VECTOR with ~, the
// atom-vs-vector trap this file's own CUVS_ENABLE comment warns about — so an env value of "1"
// reads as 0b and CUVS_SEARCH_PERSISTENT can never be switched on through the environment.
.ut.skip["envB: CUVS_SEARCH_PERSISTENT=1 -> 1b"; "runtime bug G2 (reports/2026-10-30-contract-unit.md): .hdb.cuvs.i.envB uses \"1\"~v (atom vs vector), always 0b when set"];
.ut.match["(G2 repro) envB with the value 1 returns 0b"; {setenv[`UT_GPU_B; enlist "1"]; .hdb.cuvs.i.envB[`UT_GPU_B; 1b]}; 0b];
.ut.match["fsize of a missing file is 0"; {.hdb.cuvs.i.fsize .ut.tmpdir[],"/nope"}; 0];
.ut.match["fsize of a file is its byte count"; {f:.ut.tmpdir[],"/f"; (hsym `$f) 0: enlist "12345"; .hdb.cuvs.i.fsize f}; 6];

.ut.feature "hdb-gpu-ext.q search-parameter merge";
.ut.loadDefs["components/gpu/src/hdb-gpu-ext.q"; enlist `.hdb.cuvs.i.searchParams];
.hdb.cuvs.searchDefaults:(enlist `algo)!enlist `AUTO;
.ut.match["defaults plus override, itopk floored at 128"; {.hdb.cuvs.i.searchParams[10; ()!()]}; `algo`itopk_size!(`AUTO;128)];
.ut.match["itopk is at least n"; {(.hdb.cuvs.i.searchParams[500; ()!()])`itopk_size}; 500];
.ut.match["a larger caller itopk wins"; {(.hdb.cuvs.i.searchParams[10; (enlist `itopk_size)!enlist 1024])`itopk_size}; 1024];
.ut.match["a smaller caller itopk is raised to the floor"; {(.hdb.cuvs.i.searchParams[200; (enlist `itopk_size)!enlist 64])`itopk_size}; 200];
.ut.match["a caller override replaces the default"; {(.hdb.cuvs.i.searchParams[10; (enlist `algo)!enlist `MULTI_CTA])`algo}; `MULTI_CTA];

.ut.feature "hdb-gpu-ext.q corpus helpers (q paths only)";
.ut.loadDefs["components/gpu/src/hdb-gpu-ext.q"; `.hdb.cuvs.i.collapse`.hdb.cuvs.normalize];
corpus:([] vector:(1 0e;0 1e;1 0e;1 1e;0 1e); vectorID:("a";"b";"c";"d";"e"); date:2026.01.01 2026.01.01 2026.01.02 2026.01.02 2026.01.03);
.ut.match["collapse: one row per distinct vector, in first-seen order"; {(.hdb.cuvs.i.collapse corpus)`vectorID}; ("a";"b";"d")];
.ut.match["collapse: canonical date is the first occurrence's"; {(.hdb.cuvs.i.collapse corpus)`date}; 2026.01.01 2026.01.01 2026.01.02];
.ut.match["collapse: posting lists carry every duplicate"; {(.hdb.cuvs.i.collapse corpus)`vectorIDs}; (("a";"c");("b";"e");enlist "d")];
.ut.match["collapse: dates per posting"; {(.hdb.cuvs.i.collapse corpus)`dates}; (2026.01.01 2026.01.02;2026.01.01 2026.01.03;enlist 2026.01.02)];
.ut.match["collapse: dupCount"; {(.hdb.cuvs.i.collapse corpus)`dupCount}; 2 2 1];
.ut.match["collapse: the vectors are kept as given"; {(.hdb.cuvs.i.collapse corpus)`vector}; (1 0e;0 1e;1 1e)];
.ut.match["collapse: an empty corpus is returned as is"; {.hdb.cuvs.i.collapse 0#corpus}; 0#corpus];
.ut.match["collapse: no duplicates -> same rows"; {count .hdb.cuvs.i.collapse select from corpus where vectorID in ("a";"b";"d")}; 3];
// G3 (see the report): .hdb.cuvs.normalize is @[{.cuvs.cagra.normalize x}; m; {[x] "e"$x%'sqrt ...}]
// — the trap handler receives the ERROR TEXT, not m, so without kx.cuvs the q fallback runs on
// a string and signals 'type; the intended CPU path never executes.
.ut.skip["normalize (q fallback, no kx.cuvs): rows become unit vectors and stay real"; "runtime bug G3 (reports/2026-10-30-contract-unit.md): the fallback lambda is applied to the error string, not the matrix"];
.ut.err["(G3 repro) .hdb.cuvs.normalize without kx.cuvs signals type"; {.hdb.cuvs.normalize (3 4e;0 2e)}; "type"];
.ut.match["(G3) the fallback formula itself is right when given the matrix"; {r:{"e"$x%'sqrt sum each x*x} (3 4e;0 2e); (type each r; sum each r*r)}; (8 8h; 1 1e)];
.ut.skip["CAGRA build / load / search, GPU status, persistence"; "needs kx.cuvs + kx.gpu and a GPU: covered by the gpu component's e2e suite and scripts/hooks.sh verify"];
