// components/mcp/tests/unit/gating-test.q — capability gating of the MCP tools (B13) and the
// per-stack scoping of scripts/mcp.sh (B4). The server is Python, so this suite pins the
// contract in its source: every tool module names the capability it needs with a
// REQUIRES_<CAP> flag, the registry knows exactly the capabilities the server probes, the SQL
// tool is gated on .s.e and the raw-table similarity module on .ai, kdbx_query/kdbx_search
// dispatch the entry point directly (query-scaling defers only direct calls), mcp.sh never
// pattern-kills (pid file, then the listener on THIS stack's MCP_PORT, verified to be this
// checkout's server binary) and restart.sh MCP waits for /health. When the server venv exists
// the Python unit tests (kdb-x-mcp-server/mcp-tests/test_gating.py: fake FastMCP, injected
// probes) are run as well; otherwise that assertion is skipped.
// Run through: q tests/unit/run-unit.q -suite mcp -q
root:.ut.home,"/components/mcp";
srv:root,"/kdb-x-mcp-server";
rd:{[f] read0 hsym `$f};
tool:{[m] rd srv,"/src/mcp_server/tools/",m,".py"};
has:{[lines;pat] any .ut.like[;pat] each lines};
// REQUIRES_<CAP> = True flags declared in a module (distinct caps). .ut.like, not like: a
// pattern with a second `*` after a non-leading first one is 'nyi for like.
declared:{[lines] l:lines where .ut.like[;"REQUIRES_* = True*"] each lines; distinct `$ {(x?" ")#x} each 9_/:l};   / `$ () is `symbol$()
code:{[lines] lines where not (trim each lines) like "#*"};   / source lines without the comments
registry:rd srv,"/src/mcp_server/tools/__init__.py";
mcpsh:rd root,"/scripts/mcp.sh";
hooks:rd root,"/scripts/hooks.sh";
modules:{-3_x} each f where (f:string key hsym `$srv,"/src/mcp_server/tools") like "kdbx_*.py";   / the tool modules (_template.py, __init__.py aside)
searchMods:("kdbx_search";"kdbx_search_tokens";"kdbx_hybrid_search";"kdbx_search_content";"kdbx_list_indexes");

.ut.feature "capability declarations (B13)";
.ut.match["kdbx_run_sql_query requires SQL and nothing else"; {declared tool "kdbx_run_sql_query"}; enlist `SQL];
.ut.match["kdbx_sim_search (raw-table .ai search) requires AI_LIBS, not the search API"; {declared tool "kdbx_sim_search"}; enlist `AI_LIBS];
.ut.match["the five search tools require SEARCH"; {declared each tool each searchMods}; 5#enlist enlist `SEARCH];
.ut.match["kdbx_query, kdbx_meta, kdbx_run_q_sql_query declare no capability"; {declared each tool each ("kdbx_query";"kdbx_meta";"kdbx_run_q_sql_query")}; 3#enlist `symbol$()];
.ut.true["the registry probes exactly SEARCH, SQL and AI_LIBS"; {all has[registry] each ("*'SEARCH': server.is_search_available*";"*'SQL': server.is_sql_available*";"*'AI_LIBS': server.is_ai_libs_available*")}];
.ut.match["every flag a tool module declares is a capability the registry probes"; {(distinct raze declared each tool each modules) except `SEARCH`SQL`AI_LIBS}; `symbol$()];
.ut.true["an unknown capability is refused (fail loud), not treated as present"; {has[registry; "*unknown capability*"] and has[registry; "*NOT registered*"]}];
toolFns:{[m] l:tool m; l:l where .ut.like[;"    async def kdbx_*"] each l; {(x?"(")#x} each 14_/:l};   / names of the tool functions a module defines
.ut.true["every tool function name is unique across the modules (FastMCP silently keeps only the first of a clash)"; {n:raze toolFns each modules; (count n)=count distinct n}];
.ut.true["the tool-name uniqueness check sees the tools (not vacuous)"; {(count raze toolFns each modules)>=10}];
.ut.true["the gate is generic: the registry has no per-module special case"; {not has[registry; "*REQUIRES_SEARCH*"]}];
.ut.true["kdbx_sim_search no longer checks AI libs itself (the registry does)"; {not has[tool "kdbx_sim_search"; "*is_ai_libs_available()*"]}];

.ut.feature "server probes";
server:rd srv,"/src/mcp_server/server.py";
.ut.true["the SQL probe asks the connected process for .s.e (the function the tool calls)"; {has[server; "*100h=type get `.s.e*"]}];
.ut.true["the probe result is recorded for the gate (set_sql_available)"; {has[server; "*set_sql_available(sql_available)*"] and has[server; "*def is_sql_available*"]}];
.ut.true["the startup log says the SQL tool is NOT registered without .s.e"; {has[server; "*kdbx_run_sql_query will NOT be registered*"]}];
.ut.true["the search-API warning no longer names a kdbx_sim_search tool"; {not has[server; "*kdbx_sim_search*"]}];

.ut.feature "direct entry-point dispatch (query-scaling defers direct calls only)";
.ut.true["kdbx_query dispatches .api.query directly"; {has[tool "kdbx_query"; "*_DISPATCH = \".api.query\"*"]}];
.ut.true["kdbx_search dispatches .api.searchVec directly"; {has[tool "kdbx_search"; "*_DISPATCH = \".api.searchVec\"*"]}];
.ut.true["no tool wraps an entry point in a lambda with -9! (comments aside)"; {not any has[; "*{.api.* -9!x}*"] each code each tool each modules}];
.ut.true["no tool builder hands back -8!-serialised params"; {not any has[; "* -8!p}*"] each code each tool each modules}];

.ut.feature "mcp.sh is scoped to one stack (B4)";
.ut.true["no pgrep / pkill pattern match anywhere in mcp.sh (comments aside)"; {not any {(x like "*pgrep*") or x like "*pkill*"} each mcpsh where not (trim each mcpsh) like "#*"}];
.ut.true["the pid file lives in the stack's PROCESS_LOG_DIR"; {has[mcpsh; "*PIDFILE=\"$LOG_DIR/MCP.pid\"*"] and has[mcpsh; "*LOG_DIR=\"${PROCESS_LOG_DIR:-*"]}];
.ut.true["the fallback is the listener on THIS stack's MCP_PORT (lsof, ss when lsof is absent)"; {has[mcpsh; "*lsof -nP -iTCP:\"$MCP_PORT\" -sTCP:LISTEN -t*"] and has[mcpsh; "*ss -ltnpH \"sport = :$MCP_PORT\"*"]}];
.ut.true["a pid counts only when it is this user's and runs this checkout's server binary"; {has[mcpsh; "*ps -o uid= -p*id -u*"] and has[mcpsh; "*ps -o args= -p \"$pid\"*$SERVER_BIN*"]}];
.ut.true["stdio transport has no listener: the port fallback is HTTP-only"; {has[mcpsh; "*MCP_TRANSPORT*streamable-http*return 1*"]}];
.ut.true["a foreign listener on the port is reported and left alone"; {has[mcpsh; "*left alone*"] and has[mcpsh; "*not this checkout's MCP server*"]}];
.ut.true["stop kills only the pid find_server resolved"; {has[mcpsh; "*kill \"$pid\"*"] and not has[mcpsh; "*kill *$(pgrep*"]}];

.ut.feature "hooks.sh: restart.sh MCP waits for /health";
restartBody:{[ls] s:first where ls like "comp_mcp_restart() {*"; e:s+first where (s _ ls) like "}*"; (s+1)_(e#ls)} hooks;
.ut.true["comp_mcp_restart calls mcp.sh restart then comp_mcp_verify"; {(any restartBody like "*mcp.sh\" restart*") and any restartBody like "*comp_mcp_verify*"}];
.ut.true["a failed mcp.sh restart returns before the wait"; {any restartBody like "*|| return 1*"}];
.ut.true["comp_mcp_verify returns 1 when /health never answers"; {b:{[ls] s:first where ls like "comp_mcp_verify() {*"; e:s+first where (s _ ls) like "}*"; (s+1)_(e#ls)} hooks; any b like "*NOT READY*"; any b like "*return 1*"}];

.ut.feature "settings.py: the server reads its own .env, and only its prefixed names";
settings:rd srv,"/src/mcp_server/settings.py";
.ut.true["env_file is resolved from the server directory, never the working directory"; {has[settings; "*ENV_FILE = SERVER_DIR / \".env\"*"] and not has[settings; "*env_file='.env'*"]}];
.ut.true["both settings models read ENV_FILE"; {2=sum settings like "*env_file=ENV_FILE*"}];
.ut.true["the dotenv source is filtered to the model's env_prefix (pydantic-settings copies unprefixed extras onto same-named fields)"; {has[settings; "*k.startswith(prefix)*"] and has[settings; "*def settings_customise_sources*"]}];
.ut.true["log_level is upper-cased before validation (a lowercase level is accepted)"; {has[settings; "*field_validator(\"log_level\", mode=\"before\")*"]}];

.ut.feature "python unit tests of the gate (mcp-tests/test_gating.py)";
pyv:srv,"/.venv/bin/python";
// PYTHONPATH=<srv>/src: the venv's editable .pth points at the checkout it was built in; a private copy
// symlinking that venv must still test ITS source (see AGENT.md section 5)
$[()~key hsym `$pyv;
    .ut.skip["test_gating.py passes under the server venv"; "server venv not built (uv sync on first mcp.sh start)"];
    // the command's output goes through a file: q's system does not hand back what a child
    // writes to an inherited stderr, and unittest reports on stderr
    [outf:first system "mktemp ",.ut.tmpdir[],"/gating.XXXXXX";
     rc:system "env true; PYTHONPATH=",srv,"/src ",pyv," -m unittest discover -s ",srv,"/mcp-tests -p test_gating.py > ",outf," 2>&1; echo EXIT=$?";
     out:read0 hsym `$outf;
     .ut.match["test_gating.py passes under the server venv (last two lines: OK, EXIT=0)"; {(last out; first rc)}; ("OK";"EXIT=0")];
     .ut.true["it ran the registration, declaration, default-probe and dispatch cases (>= 18 tests)"; {l:first out where .ut.like[;"Ran * test*"] each out; t:4_l; 18<="J"$(t?" ")#t}]]];

.ut.feature "python unit tests of the settings sources (mcp-tests/test_settings.py)";
$[()~key hsym `$pyv;
    .ut.skip["test_settings.py passes under the server venv"; "server venv not built (uv sync on first mcp.sh start)"];
    [outf:first system "mktemp ",.ut.tmpdir[],"/settings.XXXXXX";
     rc:system "env true; PYTHONPATH=",srv,"/src ",pyv," -m unittest discover -s ",srv,"/mcp-tests -p test_settings.py > ",outf," 2>&1; echo EXIT=$?";
     out:read0 hsym `$outf;
     .ut.match["test_settings.py passes under the server venv (last two lines: OK, EXIT=0)"; {(last out; first rc)}; ("OK";"EXIT=0")];
     .ut.true["it ran the env-file location, prefix filter, log-level case and hostile-cwd import cases (>= 9 tests)"; {l:first out where .ut.like[;"Ran * test*"] each out; t:4_l; 9<="J"$(t?" ")#t}]]];
