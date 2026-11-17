// components/dual-mode/tests/unit/search-params-test.q — the search API in gw-ext.q under
// both SEARCH_PARAM_MODE values: .api.searchConfig, the permissive defaults / strict rejections
// for `table and `index, every parameter type and range check in .api.searchVec /
// .api.searchTokens / .api.i.searchCommon, the post-search `where validation against the
// result-row schemas, .api.listIndexes, and the core-dispatch targets it registers. Every
// rejection follows the entry-point error contract: RETURNED as `error`msg!(text;""), never
// signalled (.ut.errDict from api-stub.q).
// api.q comes through query-api's api-stub.q; the vectors role table is added to the stub's
// catalog and loaded as an in-memory table so .api.init knows it.
// Run through: q tests/unit/run-unit.q -suite search-params -q
.catalog.roles:`content`vectors!`content`vectors;
system"l ",.ut.home,"/components/query-api/tests/unit/api-stub.q";
// the vectors role table, registered after the stub so .api.init sees it
.catalog.placement[`vectors]:enlist `hdb; .catalog.partitioned,:`vectors;
vectors:([] time:`timespan$(); sym:`symbol$(); vectorID:(); denseVector:(); denseModel:`symbol$(); tokens:(); tokenModel:`symbol$());
.api.init[];
gwext:.ut.home,"/components/dual-mode/src/gw-ext.q";
loadMode:{[m] setenv[`SEARCH_PARAM_MODE; m]; system"l ",gwext; .api.searchParamMode};
V:{[p] LAST::(); .api.searchVec p};
T:{[p] LAST::(); .api.searchTokens p};
vec:`vector`query!(1 2 3e;"qq");

.ut.feature "load-time mode";
.ut.match["unset -> permissive"; {loadMode ""}; `permissive];
.ut.match["SEARCH_PARAM_MODE=strict"; {loadMode "strict"}; `strict];
.ut.err["an unknown mode is fatal"; {loadMode "lenient"}; "SEARCH_PARAM_MODE must be permissive or strict, got: lenient"];
.ut.match["the vectors role is read from the catalog"; {loadMode ""; .dm.vectors}; `vectors];
.ut.match["the heavy columns of the vectors table are registered"; {.api.heavyCols`vectors}; `denseVector`tokens];
.ut.match["search targets are added to the gateway"; {`searchVec`searchTokens in .kxgw.targets}; 11b];
.ut.match["and registered as ROUTED targets (query-scaling may take them over)"; {`searchVec`searchTokens in .kxgw.routed}; 11b];
.ut.match["the search API functions are registered as GW entry points (core 1.2.0 deferred-sync)"; {`.api.searchVec`.api.searchTokens`.api.listIndexes in .kxgw.entryPoints}; 111b];
.ut.match["... once each, although gw-ext.q has been loaded several times"; {count where .kxgw.entryPoints in `.api.searchVec`.api.searchTokens`.api.listIndexes}; 3];
.ut.match["core dispatch sends searchVec to the hdb tier as an .hdb.search call"; {.kxgw.handlers[`searchVec] (enlist `n)!enlist 1; LAST}; (`one; `hdb; (`.hdb.search; (enlist `n)!enlist 1))];
.ut.match["and searchTokens as .hdb.searchTokens"; {.kxgw.handlers[`searchTokens] (enlist `n)!enlist 1; LAST}; (`one; `hdb; (`.hdb.searchTokens; (enlist `n)!enlist 1))];
.ut.match["result-row schemas"; {(.api.searchVecResultSchema; .api.searchTokensResultSchema)}; (`vectorID`date`distance!" df"; `vectorID`date`score!" df")];
.ut.match["the default target selector is searchVec"; {.api.searchTargetFor (enlist `index)!enlist `cagra0}; `searchVec];
.ut.match["the default searchParams validator passes params through"; {.api.validateSearchParams (enlist `searchParams)!enlist (enlist `k)!enlist 1}; (enlist `searchParams)!enlist (enlist `k)!enlist 1];

.ut.feature "permissive: .api.searchConfig and defaults";
.ut.match["searchConfig"; {.api.searchConfig (::)}; `mode`defaultTable`defaultIndex`requiredVec`requiredTokens!(`permissive;`vectors;`hnsw0;enlist `vector;enlist `tokens)];
.ut.match["searchVec: table and index are defaulted"; {V vec; (LAST 0; LAST[1]`table`index)}; (`searchVec; `vectors`hnsw0)];
.ut.match["the query text is logged (format list: table, index, query)"; {LOGS::(); V vec; any {(0h=type x) and (4=count x) and (x[1]~"vectors") and (x[2]~"hnsw0") and x[3]~"qq"} each LOGS}; 1b];
.ut.match["a supplied table and index are kept"; {V vec,`table`index!(`vectors;`hnsw1); LAST[1]`table`index}; `vectors`hnsw1];
.ut.match["searchTokens: table is defaulted"; {T `tokens`query!(1 2!3 4;"qq"); (LAST 0; LAST[1]`table)}; (`searchTokens; `vectors)];
.ut.match["a float vector is accepted"; {V (enlist `vector)!enlist 1 2 3f; LAST 0}; `searchVec];

.ut.feature "strict: .api.searchConfig and required params";
loadMode "strict";
.ut.match["searchConfig"; {.api.searchConfig (::)}; `mode`defaultTable`defaultIndex`requiredVec`requiredTokens!(`strict;`;`;`vector`table`index;`tokens`table)];
.ut.errDict["searchVec without table"; {V vec,(enlist `index)!enlist `hnsw0}; "Missing required param: table"];
.ut.errDict["searchVec without index"; {V vec,(enlist `table)!enlist `vectors}; "Missing required param: index"];
.ut.match["searchVec with both"; {V vec,`table`index!(`vectors;`hnsw0); LAST 0}; `searchVec];
.ut.errDict["searchTokens without table"; {T (enlist `tokens)!enlist 1 2!3 4}; "Missing required param: table"];
.ut.match["searchTokens with table"; {T `tokens`table!(1 2!3 4;`vectors); LAST 0}; `searchTokens];
loadMode "";

.ut.feature "searchVec parameter checks";
.ut.errDict["params must be a dict"; {V 1 2 3e}; "params must be a dict"];
.ut.errDict["vector is required"; {V (enlist `n)!enlist 5}; "Missing required param: vector"];
.ut.errDict["vector must be real or float"; {V (enlist `vector)!enlist 1 2 3}; "vector must be a real or float list"];
.ut.errDict["vector cannot be empty"; {V (enlist `vector)!enlist `real$()}; "vector cannot be empty"];
.ut.errDict["table must be a symbol"; {V vec,(enlist `table)!enlist "vectors"}; "table must be a symbol"];
.ut.errDict["table must be known"; {V vec,(enlist `table)!enlist `nosuch}; "Unknown table: nosuch"];
.ut.errDict["index must be a symbol"; {V vec,(enlist `index)!enlist "hnsw0"}; "index must be a symbol"];
.ut.errDict["database must be a symbol"; {V vec,(enlist `database)!enlist "default"}; "database must be a symbol"];
.ut.errDict["n must be a long"; {V vec,(enlist `n)!enlist 5f}; "n must be a long"];
.ut.errDict["n must be >= 1"; {V vec,(enlist `n)!enlist 0}; "n must be >= 1"];
.ut.errDict["n_overfetch must be a long"; {V vec,(enlist `n_overfetch)!enlist 2f}; "n_overfetch must be a long"];
.ut.errDict["n_overfetch must be >= 1"; {V vec,(enlist `n_overfetch)!enlist 0}; "n_overfetch must be >= 1"];
.ut.errDict["n_overfetch must be <= 32"; {V vec,(enlist `n_overfetch)!enlist 33}; "n_overfetch must be <= 32"];
.ut.match["n_overfetch 32 is the ceiling"; {V vec,(enlist `n_overfetch)!enlist 32; LAST[1]`n_overfetch}; 32];
.ut.errDict["query must be a string"; {V `vector`query!(1 2e;`q)}; "query must be a string"];
.ut.errDict["includeVector must be a boolean"; {V vec,(enlist `includeVector)!enlist 1}; "includeVector must be a boolean"];
.ut.errDict["includeDuplicates must be a boolean"; {V vec,(enlist `includeDuplicates)!enlist 1}; "includeDuplicates must be a boolean"];
.ut.errDict["searchParams must be a dict"; {V vec,(enlist `searchParams)!enlist 1 2}; "searchParams must be a dict"];
.ut.match["searchParams go through the backend validator"; {.api.validateSearchParams:{[p] p[`searchParams]:(p`searchParams),(enlist `seen)!enlist 1b; p}; V vec,(enlist `searchParams)!enlist (enlist `k)!enlist 1; r:LAST[1]`searchParams; .api.validateSearchParams:{[p] p}; r}; `k`seen!(1;1b)];
.ut.match["the target comes from .api.searchTargetFor"; {.api.searchTargetFor:{[p] `searchVecGpu}; .kxgw.targets,:`searchVecGpu; V vec; r:LAST 0; .api.searchTargetFor:{[p] `searchVec}; r}; `searchVecGpu];
.ut.match["all optional params survive to the dispatch"; {V vec,`n`n_overfetch`includeVector`includeDuplicates`database!(5;4;1b;0b;`default); LAST[1]`n`n_overfetch`includeVector`includeDuplicates`database}; (5;4;1b;0b;`default)];

.ut.feature "searchTokens parameter checks";
.ut.errDict["params must be a dict"; {T 1 2 3}; "params must be a dict"];
.ut.errDict["tokens are required"; {T (enlist `n)!enlist 5}; "Missing required param: tokens"];
.ut.errDict["tokens must be a dict"; {T (enlist `tokens)!enlist 1 2 3}; "tokens must be a dict (`long$tokenID->`long$count)"];
.ut.errDict["tokens cannot be empty"; {T (enlist `tokens)!enlist (`long$())!`long$()}; "tokens cannot be empty"];
.ut.errDict["only the vectors role has a BM25 index"; {T `tokens`table!(1 2!3 4;`trade)}; "No BM25 index for requested table"];
.ut.errDict["n checks apply too"; {T `tokens`n!(1 2!3 4;0)}; "n must be >= 1"];
.ut.match["the query text is logged with the token count (format list)"; {LOGS::(); T `tokens`query!(1 2!3 4;"hello"); any {(0h=type x) and (3=count x) and (x[1]~2) and x[2]~"hello"} each LOGS}; 1b];

.ut.feature "post-search where (result-row schema)";
.ut.match["no where: params untouched"; {V vec; `where in key LAST 1}; 0b];
.ut.errDict["where must be a dict"; {V vec,(enlist `where)!enlist 1 2}; "where must be a dict"];
.ut.errDict["unknown result column"; {V vec,(enlist `where)!enlist (enlist `price)!enlist 1f}; "Unknown where col(s) for searchVec: price - allowed: vectorID date distance"];
.ut.errDict["searchTokens has its own result schema (score)"; {T `tokens`where!(1 2!3 4;(enlist `distance)!enlist 1f)}; "Unknown where col(s) for searchTokens: distance - allowed: vectorID date score"];
.ut.errDict["unknown filter operator"; {V vec,(enlist `where)!enlist (enlist `distance)!enlist (enlist `near)!enlist 1f}; "Unknown filter operator(s): near"];
.ut.match["a valid where is cast and compiled to parse-tree triples"; {V vec,(enlist `where)!enlist `date`distance!("2026.01.01";(enlist `lt)!enlist 0.5); LAST[1]`where}; ((=;`date;2026.01.01);(<;`distance;0.5))];
.ut.match["string column keys (pykx) are accepted"; {V vec,(enlist `where)!enlist (enlist "date")!enlist 2026.01.01; LAST[1]`where}; enlist (=;`date;2026.01.01)];
.ut.match["vectorID is a nested column: cell-match projection"; {V vec,(enlist `where)!enlist (enlist `vectorID)!enlist "v1"; w:first LAST[1]`where; (type w 0; w 1)}; (104h; `vectorID)];
.ut.match["a date range"; {V vec,(enlist `where)!enlist (enlist `date)!enlist `gte`lte!("2026.01.01";"2026.01.31"); LAST[1]`where}; ((>=;`date;2026.01.01);(<=;`date;2026.01.31))];
.ut.match["the compiled where filters a result table as intended"; {V vec,(enlist `where)!enlist (enlist `distance)!enlist (enlist `lt)!enlist 0.5; r:([] vectorID:("a";"b");date:2#2026.01.01;distance:0.2 0.7); exec vectorID from ?[r; LAST[1]`where; 0b; ()]}; enlist "a"];

.ut.feature ".api.listIndexes";
.ut.match["(::) -> an .hdb.indexList call on the hdb tier"; {LAST::(); .api.listIndexes (::); (LAST 0; type LAST[1] 0; LAST[1] 1)}; (`hdb; 100h; (::))];
.ut.match["a dict is accepted"; {.api.listIndexes ()!(); LAST 0}; `hdb];
.ut.errDict["anything else is rejected"; {.api.listIndexes `all}; "params must be a dict or (::)"];
