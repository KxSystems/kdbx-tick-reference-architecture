// Exercise the actual helper definition from each suite without starting the stack.
{[level]
    lines:read0 hsym `$level,"/tests/e2e-test.q";
    value first lines where lines like ".t.runScript:*";
    if[.t.runScript "q tests/fixtures/exit-failure.q"; -2 "FAIL child exit 7 was ignored";exit 1];
    if[not .t.runScript "q tests/fixtures/exit-success.q"; -2 "FAIL child exit 0 rejected";exit 1];
    -1 "PASS ",level," child process status propagation";
    } each ("tick";"tick-x");
exit 0;
