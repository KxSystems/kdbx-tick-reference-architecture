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
// a rejection comes back from .api.searchVec as the `error`msg dictionary (never a signal);
// the texts are plain ASCII (" - allowed:") so they survive the MCP server unchanged
SPE:{[sp] V vec,(enlist `searchParams)!enlist sp};
.ut.match["valid keys pass through"; {SP `itopk_size`max_iterations!(256;10)}; `itopk_size`max_iterations!(256;10)];
.ut.errDict["an unknown key names the allowed set"; {SPE (enlist `topk)!enlist 10}; "Unknown searchParams key(s): topk - allowed: max_queries itopk_size*"];
.ut.errDict["every unknown key is listed"; {SPE `topk`foo!(10;1)}; "Unknown searchParams key(s): topk foo - allowed: *"];
.ut.match["(and nothing was dispatched)"; {SPE `topk`foo!(10;1); LAST}; ()];
.ut.match["string keys (JSON clients) are normalised to symbols"; {key SP (enlist "itopk_size")!enlist 256}; enlist `itopk_size];
.ut.match["algo as a symbol"; {(SP (enlist `algo)!enlist `MULTI_CTA)`algo}; `MULTI_CTA];
.ut.match["algo as a string is normalised"; {(SP (enlist `algo)!enlist "MULTI_KERNEL")`algo}; `MULTI_KERNEL];
.ut.errDict["an invalid algo"; {SPE (enlist `algo)!enlist `FAST}; "Invalid searchParams`algo - allowed: SINGLE_CTA MULTI_CTA MULTI_KERNEL AUTO"];
.ut.match["hashmap_mode as a string is normalised"; {(SP (enlist `hashmap_mode)!enlist "SMALL")`hashmap_mode}; `SMALL];
.ut.errDict["an invalid hashmap_mode"; {SPE (enlist `hashmap_mode)!enlist `BIG}; "Invalid searchParams`hashmap_mode - allowed: HASH SMALL AUTO_HASH"];
.ut.err["the validator itself still signals when called directly (helpers signal; the entry point's guard returns it)"; {.api.validateSearchParams (enlist `searchParams)!enlist (enlist `algo)!enlist `FAST}; "Invalid searchParams`algo - allowed: *"];
.ut.match["the validator is also callable directly"; {(.api.validateSearchParams (enlist `searchParams)!enlist (enlist `algo)!enlist "AUTO")[`searchParams;`algo]}; `AUTO];

.ut.feature "hdb-gpu-ext.q env helpers";
.ut.loadDefs["components/gpu/src/hdb-gpu-ext.q"; `.hdb.cuvs.i.envJ`.hdb.cuvs.i.envS`.hdb.cuvs.i.envF`.hdb.cuvs.i.envB`.hdb.cuvs.i.fsize];
setenv[`UT_GPU_J; ""]; setenv[`UT_GPU_S; ""]; setenv[`UT_GPU_F; ""]; setenv[`UT_GPU_B; ""];
.ut.match["envJ unset -> default; set -> long"; {r:.hdb.cuvs.i.envJ[`UT_GPU_J; 7]; setenv[`UT_GPU_J; "42"]; (r; .hdb.cuvs.i.envJ[`UT_GPU_J; 7])}; 7 42];
.ut.match["envS unset -> default; set -> symbol"; {r:.hdb.cuvs.i.envS[`UT_GPU_S; `cagra0]; setenv[`UT_GPU_S; "gpu0"]; (r; .hdb.cuvs.i.envS[`UT_GPU_S; `cagra0])}; `cagra0`gpu0];
.ut.match["envF unset -> default; set -> float"; {r:.hdb.cuvs.i.envF[`UT_GPU_F; 0.5]; setenv[`UT_GPU_F; "0.25"]; (r; .hdb.cuvs.i.envF[`UT_GPU_F; 0.5])}; 0.5 0.25];
.ut.match["envB unset -> default (1b)"; {.hdb.cuvs.i.envB[`UT_GPU_B; 1b]}; 1b];
.ut.match["envB unset -> default (0b)"; {.hdb.cuvs.i.envB[`UT_GPU_B; 0b]}; 0b];
.ut.match["envB never-set variable -> default"; {.hdb.cuvs.i.envB[`UT_GPU_B_NEVER_SET; 1b]}; 1b];
// G2 (fixed): envB used to compare the char ATOM "1" to getenv's char VECTOR with ~ (always 0b for
// a set value), so CUVS_SEARCH_PERSISTENT=1 could never be switched on; it now parses like the
// CUVS_ENABLE gate. The value is set with enlist: setenv takes a char vector.
.ut.match["envB: CUVS_SEARCH_PERSISTENT=1 -> 1b (G2)"; {setenv[`UT_GPU_B; enlist "1"]; .hdb.cuvs.i.envB[`UT_GPU_B; 0b]}; 1b];
.ut.match["envB: the value 1 is 1b whatever the default"; {setenv[`UT_GPU_B; enlist "1"]; .hdb.cuvs.i.envB[`UT_GPU_B; 1b]}; 1b];
.ut.match["envB: the value 0 -> 0b (default 1b)"; {setenv[`UT_GPU_B; enlist "0"]; .hdb.cuvs.i.envB[`UT_GPU_B; 1b]}; 0b];
.ut.match["envB: the value 0 -> 0b (default 0b)"; {setenv[`UT_GPU_B; enlist "0"]; .hdb.cuvs.i.envB[`UT_GPU_B; 0b]}; 0b];
.ut.match["envB: empty -> default, either way"; {setenv[`UT_GPU_B; ""]; (.hdb.cuvs.i.envB[`UT_GPU_B; 1b]; .hdb.cuvs.i.envB[`UT_GPU_B; 0b])}; 10b];
.ut.match["envB: a CRLF value (WSL .env) still enables, as the CUVS_ENABLE gate does"; {setenv[`UT_GPU_B; "1\r"]; .hdb.cuvs.i.envB[`UT_GPU_B; 0b]}; 1b];
.ut.match["envB: true/yes/2 do not enable (exactly 1, as documented for CUVS_ENABLE)"; {{setenv[`UT_GPU_B; x]; .hdb.cuvs.i.envB[`UT_GPU_B; 1b]} each ("true"; "yes"; enlist "2")}; 000b];
.ut.match["the old \"1\"~getenv idiom is provably 0b for a set value (the trap, documented)"; {setenv[`UT_GPU_B; enlist "1"]; "1"~getenv`UT_GPU_B}; 0b];
// (`like` with text between two `*` is nyi over a list of strings, so locate the row with ss)
.ut.true["the search-spec row for CUVS_SEARCH_PERSISTENT reads through envB with default 0b"; {ls:read0 hsym `$.ut.home,"/components/gpu/src/hdb-gpu-ext.q"; l:first ls where 0<count each ls ss\: "`CUVS_SEARCH_PERSISTENT;"; (0<count l ss "(`persistent;") and (0<count l ss ".hdb.cuvs.i.envB;") and 0<count l ss "0b);"}];
setenv[`UT_GPU_B; ""];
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
.ut.loadDefs["components/gpu/src/hdb-gpu-ext.q"; `.hdb.cuvs.i.collapse`.hdb.cuvs.normalize`.hdb.cuvs.i.normalizeQ];
corpus:([] vector:(1 0e;0 1e;1 0e;1 1e;0 1e); vectorID:("a";"b";"c";"d";"e"); date:2026.01.01 2026.01.01 2026.01.02 2026.01.02 2026.01.03);
.ut.match["collapse: one row per distinct vector, in first-seen order"; {(.hdb.cuvs.i.collapse corpus)`vectorID}; ("a";"b";"d")];
.ut.match["collapse: canonical date is the first occurrence's"; {(.hdb.cuvs.i.collapse corpus)`date}; 2026.01.01 2026.01.01 2026.01.02];
.ut.match["collapse: posting lists carry every duplicate"; {(.hdb.cuvs.i.collapse corpus)`vectorIDs}; (("a";"c");("b";"e");enlist "d")];
.ut.match["collapse: dates per posting"; {(.hdb.cuvs.i.collapse corpus)`dates}; (2026.01.01 2026.01.02;2026.01.01 2026.01.03;enlist 2026.01.02)];
.ut.match["collapse: dupCount"; {(.hdb.cuvs.i.collapse corpus)`dupCount}; 2 2 1];
.ut.match["collapse: the vectors are kept as given"; {(.hdb.cuvs.i.collapse corpus)`vector}; (1 0e;0 1e;1 1e)];
.ut.match["collapse: an empty corpus is returned as is"; {.hdb.cuvs.i.collapse 0#corpus}; 0#corpus];
.ut.match["collapse: no duplicates -> same rows"; {count .hdb.cuvs.i.collapse select from corpus where vectorID in ("a";"b";"d")}; 3];
// G3 (fixed): .hdb.cuvs.normalize used to trap the module call with the q fallback as the handler,
// so the fallback received the ERROR TEXT, not m, and signalled 'type. It now resolves
// .cuvs.cagra.normalize under a trap and calls it only when that is a function; otherwise the q
// fallback .hdb.cuvs.i.normalizeQ computes the normalisation. kx.cuvs is absent in this child.
.ut.true["no kx.cuvs in this process (the fallback path is what runs below)"; {(::)~@[{.cuvs.cagra.normalize}; ::; {[e] (::)}]}];
.ut.match["normalize (q fallback): known rows become unit vectors and stay real (G3)"; {r:.hdb.cuvs.normalize (3 4e;0 2e); (r; type each r)}; ((0.6 0.8e; 0 1e); 8 8h)];
.ut.match["normalize (q fallback): row norms are 1"; {sum each r*r:.hdb.cuvs.normalize (3 4e;0 2e)}; 1 1e];
.ut.match["normalize (q fallback): one row (the search path's enlist vec)"; {.hdb.cuvs.normalize enlist 3 4e}; enlist 0.6 0.8e];
.ut.match["normalize (q fallback): no rows -> an empty real list, no signal"; {r:.hdb.cuvs.normalize (); (count r; type r)}; (0; 8h)];
.ut.match["normalize (q fallback): a zero row is defined (null components, as .cuvs.cagra.normalize returns), no divide-by-zero signal"; {r:.hdb.cuvs.normalize (0 0e; 3 4e); (all null r 0; r 1; type each r)}; (1b; 0.6 0.8e; 8 8h)];
.ut.match["normalize (q fallback): float and long input come back real and unit"; {(.hdb.cuvs.normalize (3 4f; 0 2f); .hdb.cuvs.normalize (3 4; 0 2))}; ((0.6 0.8e; 0 1e); (0.6 0.8e; 0 1e))];
.ut.match["normalize (q fallback): an already-unit row is unchanged"; {.hdb.cuvs.normalize enlist 0 1e}; enlist 0 1e];
.ut.match["the fallback formula on its own agrees"; {.hdb.cuvs.i.normalizeQ (3 4e;0 2e)}; (0.6 0.8e; 0 1e)];
// With the module present (stubbed here) the module function receives m itself and its result is
// returned unchanged — the real cuVS path is the same call as before the fix
.ut.match["normalize with a resident .cuvs.cagra.normalize: it receives m and its result is returned as is"; {.cuvs.cagra.normalize:{[m] NORM_ARG::m; `stubbed}; r:.hdb.cuvs.normalize (3 4e;0 2e); (r; NORM_ARG)}; (`stubbed; (3 4e;0 2e))];
.ut.err["normalize with a resident module that fails: the module's own error surfaces (not hidden by the fallback)"; {.cuvs.cagra.normalize:{[m] '"cuvs boom"}; .hdb.cuvs.normalize (3 4e;0 2e)}; "cuvs boom"];
.ut.match["after the stub is removed the q fallback is back"; {delete normalize from `.cuvs.cagra; .hdb.cuvs.normalize (3 4e;0 2e)}; (0.6 0.8e; 0 1e)];
.ut.skip["CAGRA build / load / search, GPU status, persistence"; "needs kx.cuvs + kx.gpu and a GPU: covered by the gpu component's e2e suite and scripts/hooks.sh verify"];
