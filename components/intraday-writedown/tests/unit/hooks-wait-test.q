// components/intraday-writedown/tests/unit/hooks-wait-test.q — scripts/hooks.sh,
// comp_intraday_writedown_wait_saver: under REALTIME_PERSIST=0 the launcher holds the feed back
// until the WDB has REGISTERED. Since the WDB takes the saver role before it recovers (S2-1) it
// writes <IDB_DIR>/.saver twice, with state=claimed and then with state=registered; a wait that
// returned on the first would start the feed while the WDB is still closing old days and not
// subscribed, and those rows would be saved by nobody. The function is sourced into a real bash
// and given the pid of a real child (a sleep started and stopped here); no stack, no ports.
// (tests/test_launcher.py covers the hook's place in the start order and a record with no state.)
// Run through: q tests/unit/run-unit.q -suite hooks-wait -q
tmp:.ut.tmpdir[];
hooks:.ut.home,"/components/intraday-writedown/scripts/hooks.sh";
// run the wait for `secs` against a .saver made of `lines` ("PID" stands for the child's pid);
// returns (the function's exit status; seconds it took, rounded down)
wait:{[lines;secs]
    cmd:"bash -c 'sleep 30 & p=$!; . \"$1\"; export IDB_DIR=\"$2\" PROCESS_LOG_DIR=\"$2\"; rm -f \"$2/.saver\"; ",
        "for l in $4; do echo \"$l\" | sed \"s/PID/$p/\" >> \"$2/.saver\"; done; ",
        "s=$(date +%s); comp_intraday_writedown_wait_saver $p $3 > /dev/null 2>&1; rc=$?; e=$(date +%s); kill $p 2>/dev/null; echo \"$rc $((e-s))\"' sh '",
        hooks,"' '",tmp,"' ",string[secs]," '",(" " sv lines),"'";
    "J"$" " vs last system cmd
 };
.ut.feature "the launcher waits for the registration, not for the claim";
.ut.match["a .saver with the WDB's pid and state=registered: the wait returns at once, successfully"; {wait[("epoch=3";"pid=PID";"state=registered"); 5]}; 0 0];
.ut.match["a .saver with the WDB's pid and state=claimed (it holds the role and is still recovering, not subscribed): the wait does NOT return until its time is up, and fails"; {r:wait[("epoch=3";"pid=PID";"state=claimed"); 1]; (r 0; r[1]>=1)}; (1; 1b)];
.ut.match["a record with the pid and no state line (a fence written by an earlier build) still counts"; {wait[("epoch=3";"pid=PID"); 5]}; 0 0];
.ut.match["another process's registered record does not"; {r:wait[("epoch=3";"pid=1";"state=registered"); 1]; r 0}; 1];
.ut.match["no .saver at all does not"; {r:wait[(); 1]; r 0}; 1];
