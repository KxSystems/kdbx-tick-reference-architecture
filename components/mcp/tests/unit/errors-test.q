// components/mcp/tests/unit/errors-test.q — the tools' error contract in the sources: every
// gateway-facing tool module reports a failure through the shared helper
// (src/mcp_server/utils/errors.py) — the `error`msg dictionary an entry point RETURNS and the
// signal an older gateway raises get the same status/error_type/message/hint — and no module
// keeps a hand-rolled {"status": "error", "message"} dictionary that would skip the
// classification. The helper's class table covers the gateway's validation texts (including
// "Table is not available on requested target"), the unavailability texts and the tier failure
// texts, and its q envelope guards every `key r` behind a type test. When the server venv
// exists the Python unit tests (kdb-x-mcp-server/mcp-tests/test_errors.py: fake connection,
// local pykx evaluation of the q envelope) are run as well; otherwise that assertion is skipped.
// Run through: q tests/unit/run-unit.q -suite mcp -q
root:.ut.home,"/components/mcp";
srv:root,"/kdb-x-mcp-server";
rd:{[f] read0 hsym `$f};
tool:{[m] rd srv,"/src/mcp_server/tools/",m,".py"};
has:{[lines;pat] any .ut.like[;pat] each lines};
code:{[lines] lines where not (trim each lines) like "#*"};   / source lines without the comments
helper:rd srv,"/src/mcp_server/utils/errors.py";
gwTools:("kdbx_query";"kdbx_run_q_sql_query";"kdbx_meta";"kdbx_list_indexes";"kdbx_search";"kdbx_search_tokens";"kdbx_hybrid_search";"kdbx_search_content");

.ut.feature "the shared helper (utils/errors.py)";
.ut.true["defines the four gateway error classes and config"; {all has[helper] each ("VALIDATION = \"validation\"";"UNAVAILABLE = \"unavailable\"";"TIMEOUT = \"timeout\"";"RUNTIME = \"runtime\"";"CONFIG = \"config\"")}];
.ut.true["classifies the placement rejection that had no error_type before"; {has[helper; "*\"Table is not available on requested target\"*"]}];
.ut.true["classifies the other validation texts"; {all has[helper] each ("*\"Missing required param\"*";"*\"Unknown table\"*";"*\"Invalid target\"*";"*\"Unknown filter\"*";"*\"Only select/exec\"*";"*\"Forbidden\"*";"*\"Parse error\"*")}];
.ut.true["classifies the unavailability texts"; {all has[helper] each ("*\"No available\"*";"*\"Server busy\"*";"*\"not connected\"*";"*\"No QP workers\"*")}];
.ut.true["the q envelope's error test guards key x behind 99h=type x (no non-short-circuit and)"; {has[helper; "*99h=type x; ??11h=type key x; `error in key x; 0b*"]}];
.ut.true["the q envelope tells a keyed table from a tier dictionary (11h=type key r)"; {has[helper; "*11h=type key r*"]}];
.ut.true["every tier failed -> error, some failed -> partial success"; {has[helper; "*len(errors) == len(tiers)*"] and has[helper; "*out?\"partial\"? = True*"]}];
.ut.true["the reason text is error[: msg], in q and in Python"; {has[helper; "*r,\": \",m*"] and has[helper; "*f\"{e}: {m}\" if m else e*"]}];

.ut.feature "every gateway-facing tool uses it";
.ut.true["every gateway tool imports the helper"; {all {has[tool x; "*from mcp_server.utils.errors import*"]} each gwTools}];
.ut.true["no gateway tool keeps a bare status/message error dictionary (comments aside)"; {not any {has[code tool x; "*\"status\": \"error\", \"message\"*"]} each gwTools}];
.ut.true["no gateway tool hard-codes error_type validation outside the helper"; {not any {has[code tool x; "*\"error_type\": \"validation\"*"]} each gwTools}];
.ut.true["kdbx_query and kdbx_run_q_sql_query encode through the shared envelope"; {all {has[tool x; "*_ENCODE = ENCODE*"]} each ("kdbx_query";"kdbx_run_q_sql_query")}];
.ut.true["kdbx_query applies the all-tiers rule"; {has[tool "kdbx_query"; "*tiers_response(decoded*"]}];
.ut.true["the search tools' q encoders render the reason with the shared q fragment (no 'GW error:' prefix)"; {all {(has[tool x; "*__REASON__*"]) and not has[code tool x; "*GW error: *"]} each ("kdbx_meta";"kdbx_list_indexes";"kdbx_search";"kdbx_search_tokens";"kdbx_hybrid_search";"kdbx_search_content")}];
.ut.true["every except path goes through exception_response"; {all {has[code tool x; "*return exception_response(e*"]} each gwTools}];
.ut.true["kdbx_query still dispatches the entry point directly"; {has[tool "kdbx_query"; "*_DISPATCH = \".api.query\"*"]}];

.ut.feature "python unit tests of the error contract (mcp-tests/test_errors.py)";
pyv:srv,"/.venv/bin/python";
// PYTHONPATH=<srv>/src: the venv's editable .pth points at the checkout it was built in; a private copy
// symlinking that venv must still test ITS source (see AGENT.md section 5)
$[()~key hsym `$pyv;
    .ut.skip["test_errors.py passes under the server venv"; "server venv not built (uv sync on first mcp.sh start)"];
    [outf:first system "mktemp ",.ut.tmpdir[],"/errors.XXXXXX";
     rc:system "env true; PYTHONPATH=",srv,"/src ",pyv," -m unittest discover -s ",srv,"/mcp-tests -p test_errors.py > ",outf," 2>&1; echo EXIT=$?";
     out:read0 hsym `$outf;
     .ut.match["test_errors.py passes under the server venv (last two lines: OK, EXIT=0)"; {(last out; first rc)}; ("OK";"EXIT=0")];
     .ut.true["it ran the classification, envelope, all-tiers and per-tool cases (>= 50 tests)"; {l:first out where .ut.like[;"Ran * test*"] each out; t:4_l; 50<="J"$(t?" ")#t}]]];
