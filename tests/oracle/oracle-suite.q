// tests/oracle/oracle-suite.q — the q suite core/tests/run_e2e.py runs (--suite) for the oracle.
//
// The oracle's end-to-end suite is a port of the dual-mode reference's Python harness
// (tests/oracle/e2e_oracle.py), so this wrapper only hands it the stack's ports (from the env the
// core harness generated), relays its PASS/FAIL/SKIP lines in the format the harness counts, and
// prints the RESULT line. The Python also runs the retained api-test.q, rest-test.q and
// ingest-test.q oracle copies, exactly where the reference harness ran them.
//
// Usage (by the harness): q tests/oracle/oracle-suite.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e -envFile F
// Env: ORACLE_OUT (results dir), ORACLE_PY (python with sentence-transformers; default the dual-mode venv),
//      ORACLE_MCP=1 with MCP_PORT to run the MCP phase.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

if[not `envFile in key CLI_ARGS; -2 "oracle-suite.q needs -envFile (the harness passes it)"; exit 2];
envFile:first CLI_ARGS`envFile;
out:$[count o:getenv`ORACLE_OUT; o; .ra.home,"/tests/oracle/e2e-results"];
system "mkdir -p ",out;
logf:out,"/e2e_oracle.out";

-1 "=== oracle: tests/oracle/e2e_oracle.py against the running stack (log: ",logf,") ===";
// q's system signals 'os on a non-zero exit and intercepts a leading cd/( /:, hence the env prefix
// and the exit-code echo; the Python writes its own progress to the log file as it goes.
cmd:"env ORACLE_ENV_FILE=",envFile," ORACLE_OUT=",out," python3 ",.ra.home,"/tests/oracle/e2e_oracle.py > ",logf," 2>&1; echo EXIT=$?";
rc:system cmd;
lines:read0 hsym `$logf;
{-1 "  | ",x} each lines;                        / full transcript into the harness's e2e.out (prefixed, so it is not counted twice)
{-1 x} each lines where lines like "PASS *";     / relayed for the harness's per-check accounting
{-1 x} each lines where lines like "FAIL *";
{-1 x} each lines where lines like "SKIP *";
res:first lines where lines like "ORACLE_RESULT *";
kv:(!/) flip {("S"$x 0; "J"$x 1)} each "=" vs/: 1_" " vs $[count res; res; "ORACLE_RESULT pass=0 fail=1 skip=0"];
if[not count res; -1 "FAIL e2e_oracle.py did not reach its summary (",first[rc],")"; kv[`fail]:1+kv`fail];
-1 "RESULT pass=",string[kv`pass]," fail=",string[kv`fail]," skip=",string kv`skip;
exit $[kv[`fail]>0; 1; 0];
