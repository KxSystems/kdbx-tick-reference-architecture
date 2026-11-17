// End-to-end test — core + query-api + mcp (and, with --with-dual-mode, + batch-ingest + dual-mode)
//
// Covers:
//   Phase 1  — lifecycle: the server the hooks started answers /health and /ready on MCP_PORT;
//              mcp.sh status agrees; the tool list from a real MCP client (test_client.py list)
//              contains the structured tools and — ONLY when the gateway exposes .api.searchVec —
//              the search tools (graceful degradation)
//   Phase 2  — (dual-mode runs) the DUKES corpus: chunk, load, embed with the real model so the
//              server's local embedding and the HDB's index agree
//   Phase 3  — the canned client suite (test_client.py suite): kdbx_query / kdbx_meta /
//              kdbx_run_q_sql_query against the sample schema, the search tools when registered
//              (cases whose tool or table is absent are SKIPPED by the client and counted here)
//   Phase 4  — the kdbx://schemas resource reads the live catalog (roles line present only with
//              the text contract); a restart through the lifecycle (mcp.sh restart) comes back
//   Phase 5  — two stacks from one checkout (B4): a second server on MCP_PORT_B with its own env
//              file and PROCESS_LOG_DIR; `restart.sh MCP -e A` returns with A's /health up and B
//              untouched; `mcp.sh stop -e B` leaves A serving and `mcp.sh status -e A` running;
//              without a pid file status/stop find the server through THIS stack's port only; a
//              foreign listener on the port is reported and left alone
//   Phase 1 also pins the capability gating (B13): kdbx_run_sql_query is listed exactly when the
//   gateway has .s.e (never, in this architecture) and the raw-table similarity tools never are.
//
// Usage: q components/mcp/tests/e2e-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile ...]
// Env: MCP_PORT, MCP_HOST, MCP_PORT_B (free port for Phase 5; skipped when unset), DM_E2E_DUAL=1
//      when dual-mode is attached, DM_E2E_PY (python with sentence-transformers + pypdf for the
//      corpus), PROCESS_LOG_DIR.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort];
MCP_PORT:"I"$getenv`MCP_PORT;
MCP_HOST:$[count h:getenv`MCP_HOST; h; "127.0.0.1"];
DUAL:"1"=first getenv`DM_E2E_DUAL;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
MCP:.ra.home,"/components/mcp";
SRV:MCP,"/kdb-x-mcp-server";
CPY:SRV,"/.venv/bin/python";
DM:.ra.home,"/components/dual-mode";
BI:.ra.home,"/components/batch-ingest";
PY:getenv`DM_E2E_PY;
PDF:.ra.home,"/samples/data/unstructured/DUKES_2025_Chapter_1.pdf";
WORK:first system "mktemp -d /tmp/mcp-e2e.XXXXXX";
D1:2025.07.01;
URL:"http://",MCP_HOST,":",string[MCP_PORT];
REAL:0<count PY;    / a Python with sentence-transformers + pypdf for the corpus phase

.t.pass:0; .t.fail:0; .t.skip:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok; [.log.info["[PASS] ",name]; .t.pass+:1; -1 "PASS ",name];
          [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]];
 };
.t.skipIf:{[cond;name] if[cond; .t.skip+:1; -1 "SKIP ",name]; cond};
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
// run a command capturing output and exit code (q's system signals 'os on non-zero and
// intercepts a leading cd/( /: as its own command, hence the env prefix and the file)
.t.shx:{[cmd] f:first system "mktemp /tmp/mcp-e2e-cmd.XXXXXX"; r:system "env true; ( ",cmd," ) > ",f," 2>&1; echo EXIT=$?"; o:read0 hsym `$f; system "rm -f ",f; (("EXIT=0" in r); o)};
.t.sh:{[cmd] @[{(0;system x," 2>&1")}; cmd; {(1;enlist x)}]};
ok:{[r] 0=first r};
.t.q:{[target;query] gwh (`.kxgw.query; target; query)};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
.t.curl:{[path] .t.shx "curl -sf --max-time 5 ",URL,path};   / bounded: a hung server must not stall the suite
.t.client:{[args] .t.shx "env MCP_TEST_URL=",URL,"/mcp PYTHONPATH=",SRV,"/src ",CPY," ",SRV,"/mcp-tests/test_client.py ",args};
.t.chunkCount:{[out] ln:first out where out like "*chunks from*"; t:" " vs ln; "J"$t -1+first t?enlist "chunks"};
.t.has:{[lines;s] any 0<count each lines ss\: s};

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
.t.check["RDB has data within 15s"; {x}; .t.waitFor[{0<.t.q[`rdb;"count energy"]}; 15]];
-1 "mode: ",$[DUAL; "with dual-mode (search tools expected)"; "query-api only (search tools must be absent)"];

// ── Phase 1: lifecycle and tool registration ─────────────────────────────
.t.section "Phase 1: lifecycle and tool registration";
.t.check["server venv present (uv sync ran)"; {not ()~key hsym `$x}; CPY];
.t.check["/health answers on MCP_PORT within 180s"; {x}; .t.waitFor[{first .t.curl "/health"}; 180]];
ready:.t.curl "/ready";
.t.check["/ready is 200 with kdb_connected true (embedder required only with the search API)"; {(first x) and .t.has[last x; "\"kdb_connected\":true"] and .t.has[last x; "\"ready\":true"]}; ready];
.t.check["mcp.sh status reports running"; {(first x) and .t.has[last x; "running"]}; .t.shx MCP,"/scripts/mcp.sh status",envArg];
lst:.t.client "list";
.t.check["test_client.py list succeeds"; {first x}; lst];
tools:last lst;
.t.check["structured tools registered (kdbx_query, kdbx_meta, kdbx_run_q_sql_query)"; {all .t.has[x] each ("- kdbx_query";"- kdbx_meta";"- kdbx_run_q_sql_query")}; tools];
.t.check["kdbx://schemas resource registered"; {.t.has[x; "kdbx://schemas"]}; tools];
searchTools:("- kdbx_search";"- kdbx_search_tokens";"- kdbx_hybrid_search";"- kdbx_search_content";"- kdbx_list_indexes");
$[DUAL;
    .t.check["search tools registered (gateway exposes .api.searchVec)"; {all .t.has[x] each searchTools}; tools];
    .t.check["search tools NOT registered (no .api.searchVec on the gateway)"; {not any .t.has[x] each searchTools}; tools]];
.t.check["gateway has .api.searchVec exactly when dual-mode is attached"; {x~DUAL}; gwh "`searchVec in key `.api"];
// B13: capability gating. The same probes the server runs at startup, asked of the gateway here.
hasSql:gwh "@[{100h=type get `.s.e};(::);{0b}]";
hasAi:gwh "@[{2<count .ai};(::);{0b}]";
.t.check["the gateway has no SQL interface and no .ai (it holds no data)"; {x~00b}; (hasSql;hasAi)];
.t.check["kdbx_run_sql_query is listed exactly when the gateway has .s.e (so: absent)"; {x~hasSql}; .t.has[tools; "- kdbx_run_sql_query"]];
.t.check["raw-table similarity tools (kdbx_sim_search module) are listed exactly when the gateway has .ai (so: absent)"; {x~hasAi}; .t.has[tools; "- kdbx_similarity_search"]];
if[hasSql;   / not this architecture's gateway; kept so a SQL-enabled process is exercised when met
    r:.t.client "call kdbx_run_sql_query --args '{\"query\":\"select count(*) from energy\"}'";
    .t.check["kdbx_run_sql_query works where .s.e exists"; {(first x) and .t.has[last x; "success"]}; r]];
mcpLogs:{[d] (d,"/"),/:f where (f:string key hsym `$d) like "MCP_*.log"};   / match the basename: like takes one non-leading *
.t.check["the server log records the SQL gate decision"; {any x like "*kdbx_run_sql_query will*"}; raze read0 each hsym each `$mcpLogs getenv`PROCESS_LOG_DIR];

// ── Phase 2: corpus (dual-mode only) ─────────────────────────────────────
if[DUAL;
    .t.section "Phase 2: DUKES corpus with real embeddings";
    if[not .t.skipIf[not REAL; "corpus with the real model (no Python with sentence-transformers + pypdf: DM_PYTHON)"];
        csv1:WORK,"/content-",string[D1],".csv";
        r:.t.sh (PY," ",DM,"/scripts/chunk-pdf.py --input ",PDF," --output ",csv1," --max-pages 6");
        .t.check["chunk-pdf.py produced a content CSV"; ok; r];
        nChunks:$[ok r; .t.chunkCount last r; 0];
        r:.t.sh "env ",BI,"/scripts/batch-load.sh -f ",csv1," -t content -d ",string[D1]," -s dukes",envArg;
        .t.check["content loaded as a partition"; ok; r];
        r:.t.sh "env ",DM,"/scripts/enrich.sh -i ",csv1," -d ",string[D1]," -o ",WORK,"/vec-",string[D1],".csv --devices cpu",envArg;
        .t.check["enrich.sh exits 0 (real embeddings, HDB refreshed)"; ok; r];
        .t.check["vectors partition written"; {x=nChunks}; .t.q[`hdb; "count select from vectors where date=",string D1]];
        .t.check["hnsw0 serves the corpus"; {x}; .t.waitFor[{`hnsw0 in (gwh (`.api.listIndexes; ()!()))`index}; 60]]]];

// ── Phase 3: the client suite ────────────────────────────────────────────
.t.section "Phase 3: canned client suite";
suite:.t.client "suite";
lines:last suite;
.t.check["test_client.py suite exits 0 (no FAIL)"; {first x}; suite];
nPass:count lines where lines like "  PASS *";
nFail:count lines where lines like "  FAIL *";
nSkip:count lines where lines like "  SKIP *";
-1 "client suite: ",string[nPass]," passed, ",string[nFail]," failed, ",string[nSkip]," skipped";
{[l] -1 "  client> ",l} each lines where lines like "  FAIL *";
.t.check["client suite ran the structured cases (>= 20 passed)"; {x>=20}; nPass];
.t.check["no client case failed"; {0=x}; nFail];
$[DUAL and REAL;
    // every search case ran; the only skip is the SQL case (kdbx_run_sql_query is not registered
    // against a gateway, which has no .s.e — B13)
    .t.check["dual-mode: search cases ran (the SQL case is the only skip)"; {s:x where x like "  SKIP *"; (0<count s) and all s like "*kdbx_run_sql_query*"}; lines];
    .t.check["search cases skipped (tool not registered or table absent)"; {x>0}; nSkip]];
// a few direct calls with exact expectations
r:.t.client "call kdbx_query --args '{\"table\":\"energy\",\"target\":\"rdb\",\"aggs\":{\"n\":[\"count\",\"i\"]}}'";
.t.check["kdbx_query aggregate call returns success"; {(first x) and .t.has[last x; "success"]}; r];
r:.t.client "call kdbx_run_q_sql_query --args '{\"query\":\"exec sym from energy\",\"target\":\"rdb\"}'";
.t.check["kdbx_run_q_sql_query exec of a bare column is allowed (D2)"; {(first x) and .t.has[last x; "success"]}; r];
r:.t.client "call kdbx_query --args '{\"table\":\"energy\",\"target\":\"hdb\"}'";
.t.check["kdbx_query on hdb without a date is rejected client-side"; {.t.has[last x; "date"] and .t.has[last x; "error"]}; r];
if[DUAL and REAL;
    r:.t.client "call kdbx_search_content --args '{\"query\":\"electricity generated from renewable sources\",\"n\":3}'";
    .t.check["kdbx_search_content joins hits to DUKES text"; {(first x) and .t.has[last x; "success"] and .t.has[last x; "content"]}; r]];

// ── Phase 4: schemas resource and restart ────────────────────────────────
.t.section "Phase 4: live schema resource and restart";
// read the kdbx://schemas resource with a real MCP client (a short script in WORK: a heredoc cannot
// sit inside the subshell .t.shx wraps the command in)
(hsym `$WORK,"/schemas.py") 0: (
    "import asyncio, os"; "from mcp import ClientSession"; "from mcp.client.streamable_http import streamablehttp_client";
    "async def main():"; "    async with streamablehttp_client(os.environ['MCP_TEST_URL']) as (r, w, _):";
    "        async with ClientSession(r, w) as s:"; "            await s.initialize()";
    "            res = await s.read_resource('kdbx://schemas')"; "            print(res.contents[0].text)"; "asyncio.run(main())");
sch:.t.shx "env MCP_TEST_URL=",URL,"/mcp ",CPY," ",WORK,"/schemas.py";
.t.check["kdbx://schemas lists the sample tables"; {(first x) and all .t.has[last x] each ("energy";"weather")}; sch];
$[DUAL;
    .t.check["kdbx://schemas names the content/vectors roles"; {.t.has[last x; "roles"] and .t.has[last x; "content"]}; sch];
    .t.check["kdbx://schemas says there is no text contract"; {.t.has[last x; "No text contract"]}; sch]];
r:.t.shx MCP,"/scripts/mcp.sh restart",envArg;
.t.check["mcp.sh restart exits 0"; {first x}; r];
.t.check["/health answers again within 180s"; {x}; .t.waitFor[{first .t.curl "/health"}; 180]];
.t.check["tools still listed after the restart"; {(first x) and .t.has[last x; "- kdbx_query"]}; .t.client "list"];

// ── Phase 5: two stacks from one checkout (B4 scoping) ───────────────────
.t.section "Phase 5: two stacks from one checkout (B4 scoping of stop/status/restart)";
PORT_B:"I"$getenv`MCP_PORT_B;
PLOG:getenv`PROCESS_LOG_DIR;
if[not .t.skipIf[(null PORT_B) or not `envFile in key CLI_ARGS; "two-stack scoping (MCP_PORT_B / -envFile not provided by the harness)"];
    envA:first CLI_ARGS`envFile;
    envB:WORK,"/envB";
    // stack B = the same env file with its own MCP_PORT and PROCESS_LOG_DIR (same GW: enough to
    // prove that stop/status/restart act on one stack's server only)
    lb:{[l] $[l like "export MCP_PORT=*"; "export MCP_PORT=",string PORT_B;
              l like "export PROCESS_LOG_DIR=*"; "export PROCESS_LOG_DIR=",WORK,"/proclogsB"; l]} each read0 hsym `$envA;
    (hsym `$envB) 0: lb;
    URLB:"http://",MCP_HOST,":",string PORT_B;
    curlB:{[path] .t.shx "curl -sf --max-time 5 ",URLB,path};
    mcpsh:{[action;envf] .t.shx MCP,"/scripts/mcp.sh ",action," -e ",envf};
    r:mcpsh["start"; envB];
    .t.check["mcp.sh start -e B starts a second server on MCP_PORT_B"; {(first x) and .t.has[last x; "Started MCP"]}; r];
    .t.check["B /health answers within 180s"; {x}; .t.waitFor[{first curlB "/health"}; 180]];
    .t.check["B has its own pid file"; {not ()~key hsym `$x}; WORK,"/proclogsB/MCP.pid"];
    .t.check["A /health still answers with B up"; {first x}; .t.curl "/health"];
    // restart.sh MCP on A: scoped to A, and returns only once A's /health answers
    r:.t.shx .ra.home,"/core/scripts/restart.sh MCP -e ",envA;
    .t.check["restart.sh MCP -e A exits 0 and waited for /health (\"ready.\")"; {(first x) and .t.has[last x; "ready."]}; r];
    .t.check["A /health answers on the first try after restart.sh returns"; {first x}; .t.curl "/health"];
    .t.check["A's tools are listed after restart.sh"; {(first x) and .t.has[last x; "- kdbx_query"]}; .t.client "list"];
    .t.check["B /health still answers after A's restart"; {first x}; curlB "/health"];
    // stop B: A untouched
    r:mcpsh["stop"; envB];
    .t.check["mcp.sh stop -e B reports stopped"; {(first x) and .t.has[last x; "MCP stopped"]}; r];
    .t.check["B's port closes within 10s"; {x}; .t.waitFor[{not first curlB "/health"}; 10]];
    .t.check["A /health still answers after stopping B"; {first x}; .t.curl "/health"];
    .t.check["mcp.sh status -e A reports running"; {(first x) and .t.has[last x; "running"] and not .t.has[last x; "not running"]}; mcpsh["status"; envA]];
    .t.check["mcp.sh status -e B reports not running (exit 1)"; {(not first x) and .t.has[last x; "not running"]}; mcpsh["status"; envB]];
    .t.check["stopping B again is a no-op"; {(first x) and .t.has[last x; "MCP not running"]}; mcpsh["stop"; envB]];
    // no pid file: status finds this stack's server through MCP_PORT (never a pattern match)
    pidA:PLOG,"/MCP.pid";
    system "mv ",pidA," ",pidA,".bak";
    .t.check["status -e A without a pid file finds the server on MCP_PORT"; {(first x) and .t.has[last x; "no pid file"]}; mcpsh["status"; envA]];
    .t.check["start -e A without a pid file adopts the running server (no second start)"; {(first x) and .t.has[last x; "already running"]}; mcpsh["start"; envA]];
    .t.check["the pid file is restored by start"; {not ()~key hsym `$x}; pidA];
    .t.check["the restored pid is the one the pid file held before"; {(x 0)~x 1}; (first read0 hsym `$pidA; first read0 hsym `$pidA,".bak")];
    system "rm -f ",pidA,".bak";
    // a foreign listener on B's port (a plain q started here, stopped here by its pid) is
    // reported and left alone ("env" prefix: q's system intercepts a leading one-letter token)
    decoyPid:first system "env q -p ",string[PORT_B]," -q < /dev/null > /dev/null 2>&1 & echo $!";
    .t.check["decoy q listens on MCP_PORT_B"; {x}; .t.waitFor[{not ()~@[hopen; (`$"::",string PORT_B; 500); {()}]}; 10]];
    r:mcpsh["stop"; envB];
    .t.check["mcp.sh stop -e B leaves a foreign process on the port alone"; {(first x) and .t.has[last x; "left alone"]}; r];
    .t.check["the foreign process is still alive"; {x}; ok .t.sh "kill -0 ",decoyPid];
    .t.check["mcp.sh status -e B names the foreign holder and is not running"; {(not first x) and .t.has[last x; "not this checkout's MCP server"]}; mcpsh["status"; envB]];
    .t.sh "kill ",decoyPid;   / this test's own process, by the pid it captured
    .t.check["decoy q stopped"; {x}; .t.waitFor[{not ok .t.sh "kill -0 ",decoyPid}; 10]];
    .t.check["A /health still answers at the end of Phase 5"; {first x}; .t.curl "/health"]];

system "rm -rf ",WORK;
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string[.t.fail]," skip=",string .t.skip;
exit $[.t.fail>0; 1; 0];
