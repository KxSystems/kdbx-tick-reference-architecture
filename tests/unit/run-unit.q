// tests/unit/run-unit.q — the unit-test runner (the "standard wrapper" over kx.test)
//
// Discovers every suite named *-test.q under tests/unit/ and components/*/tests/unit/, runs
// each one in its own child q process under a wall-clock budget, aggregates the results, prints
// a summary, writes JUnit XML and exits non-zero on any fail, error or timeout. Pure functions
// only: no suite starts a stack, and a suite that needs a core file loaded standalone (gw.q,
// api.q) stubs what that file touches at load time.
//
//   q tests/unit/run-unit.q -q                       every suite
//   q tests/unit/run-unit.q -suite catalog -q        suites whose path contains "catalog"
//   q tests/unit/run-unit.q -timeout 60 -q           per-suite budget in seconds (default 120)
//   q tests/unit/run-unit.q -junit path/junit.xml -q (default tests/unit/results/junit.xml)
//
// Backend. kx.test (KX's unit-test module, `use`kx.test`) is an assertion library without a
// CLI, discovery, exit code, timeout or isolation, so this runner supplies those around it. It
// also supplies the assertion surface suites write against — .ut.* below — which records every
// assertion with a NAME (kx.test names are optional, which makes failures hard to address) and
// evaluates inputs in the root namespace (kx.test recompiles lambdas in a private namespace, so
// root globals may not resolve there). When kx.test is installed the child loads it as .test,
// so a suite may also use .test.mock / .test.unmock and the native assertions directly; its
// report rows are counted in the summary. When it is not installed (the case on the macOS
// development hosts as of 2026-10-30: no test/ under ~/.kx/mod/kx) nothing changes for the
// suites: .ut.* is self-contained.
//
// A suite file:
//   // @args -noRest 1 -rdbPort 1          optional: CLI args for the child q (-> CLI_ARGS)
//   .ut.feature "what is under test";
//   .ut.match["name"; {expression or nullary lambda}; expected];
//   .ut.eq / .ut.true / .ut.false / .ut.err / .ut.type / .ut.null / .ut.skip
// Inputs are a string (evaluated with `value`) or a function (applied to ::); any other value
// is taken as-is. Evaluation errors are recorded as `error, never abort the suite.
//
// Process model. Parent: discovery, scheduling, aggregation, JUnit, exit code. Child (-file
// <suite> -out <result>): defines .ut, loads kx.test if present, loads the suite, saves
// .ut.REPORT to <result>. One child per suite isolates stubs and lets the parent kill a hung
// suite (kill -9 after the budget) without a `timeout` binary — plain POSIX sh, macOS included.

args:.Q.opt .z.x;

// ── .ut — assertion API and report (shared by parent and child) ─────────
.ut.REPORT:([] file:(); feature:(); name:(); status:`symbol$(); msg:(); ms:`float$());
.ut.file:"";
.ut.FEATURE:"";
.ut.feature:{[n] .ut.FEATURE::$[10h=type n; n; string n];};
.ut.i.str:{[x] $[10h=type x; x; -11h=type x; string x; .Q.s1 x]};
.ut.i.trunc:{[s] $[300<count s; (300#s),"..."; s]};
.ut.i.eval:{[input] $[10h=type input; value input; type[input] within 100 112h; input (::); input]};
.ut.i.rec:{[name;status;msg;ms]
    `.ut.REPORT upsert (.ut.file; .ut.FEATURE; .ut.i.str name; status; .ut.i.trunc msg; ms);
    status
 };
.ut.i.ms:{[t0] `float$(.z.p-t0)%1000000};
// Evaluate `input` under protection, then judge the result with pred: result -> (ok;msg)
.ut.i.run:{[name;input;pred]
    t0:.z.p;
    r:@[{(1b;.ut.i.eval x)}; input; {(0b;x)}];
    if[not r 0; :.ut.i.rec[name;`error;"evaluation error: ",r 1;.ut.i.ms t0]];
    pm:@[pred; r 1; {(0b;"predicate error: ",x)}];
    .ut.i.rec[name; $[pm 0;`pass;`fail]; pm 1; .ut.i.ms t0]
 };
// exact match (~)
.ut.match:{[name;input;expected]
    .ut.i.run[name;input;{[e;r] $[r~e;(1b;"");(0b;"expected ",.Q.s1[e],", got ",.Q.s1 r)]}[expected]]};
// equal under = (atoms, same-shape lists; shape or type mismatch is a fail, not an error)
.ut.eq:{[name;input;expected]
    .ut.i.run[name;input;{[e;r] ok:@[{all raze x=y}; (r;e); {0b}];
        $[ok;(1b;"");(0b;"expected ",.Q.s1[e],", got ",.Q.s1 r)]}[expected]]};
.ut.true:{[name;input]
    .ut.i.run[name;input;{$[x~1b;(1b;"");(0b;"expected 1b, got ",.Q.s1 x)]}]};
.ut.false:{[name;input]
    .ut.i.run[name;input;{$[x~0b;(1b;"");(0b;"expected 0b, got ",.Q.s1 x)]}]};
.ut.null:{[name;input]
    .ut.i.run[name;input;{$[all null x;(1b;"");(0b;"expected null, got ",.Q.s1 x)]}]};
.ut.type:{[name;input;t]
    .ut.i.run[name;input;{[t;r] $[t=type r;(1b;"");(0b;"expected type ",string[t],"h, got ",string[type r],"h")]}[t]]};
// input must signal, and the signal text must match `pat` ("" or "*" accepts any)
.ut.err:{[name;input;pat]
    t0:.z.p;
    r:@[{(0b;.ut.i.eval x)}; input; {(1b;x)}];
    pat:$[0=count pat; "*"; pat];
    .ut.i.rec[name;
        $[not r 0; `fail; (r 1) like pat; `pass; `fail];
        $[not r 0; "expected a signal, got ",.Q.s1 r 1; (r 1) like pat; ""; "signal '",(r 1),"' does not match ",pat];
        .ut.i.ms t0]
 };
.ut.skip:{[name;reason] .ut.i.rec[name;`skip;reason;0f]};

// ── Child: run one suite and save its report ────────────────────────────
if[`file in key args;
    .ut.file:first args`file;
    .ut.native:@[{.test:use`kx.test; 1b}; ::; {0b}];
    r:@[{system"l ",x; 1b}; .ut.file; {[e] .ut.i.rec["<load>";`error;"suite failed to load: ",e;0f]; 0b}];
    // kx.test native assertions, if a suite used them: counted, not interpreted (schema not pinned)
    if[.ut.native;
        n:@[{count .test.getReport[]}; ::; {0}];
        if[n>0; .ut.i.rec["<kx.test native assertions>";`pass;string[n]," rows in .test.getReport[]";0f]]];
    (hsym `$first args`out) set .ut.REPORT;
    exit 0];

// ── Parent: discover, schedule, aggregate ───────────────────────────────
.ut.root:$[count h:getenv`RA_HOME; h; first system"pwd"];
if[()~key hsym `$.ut.root,"/tests/unit"; -2 "run from the repository root (or set RA_HOME): tests/unit not found under ",.ut.root; exit 2];
setenv[`RA_HOME; .ut.root];
.ut.resultsDir:.ut.root,"/tests/unit/results";
system"mkdir -p ",.ut.resultsDir;
// Suites that load core files log through kx.log: console only, into the per-suite log
if[0=count getenv`LOG_FILE; setenv[`LOG_FILE;"0"]];
if[0=count getenv`PROCESS_LOG_DIR; setenv[`PROCESS_LOG_DIR; .ut.resultsDir,"/proclogs"]];
.ut.timeout:$[`timeout in key args; "J"$first args`timeout; 120];
.ut.junit:$[`junit in key args; first args`junit; .ut.resultsDir,"/junit.xml"];
.ut.filter:$[`suite in key args; first args`suite; ""];
.ut.runner:.ut.root,"/tests/unit/run-unit.q";

// *-test.q under a directory (relative to the root), or () when the directory is absent
.ut.i.suitesIn:{[rel]
    d:hsym `$.ut.root,"/",rel;
    fs:key d;
    if[(()~fs) or 11h<>type fs; :()];
    (rel,"/"),/:string fs where (string fs) like "*-test.q"
 };
.ut.suites:asc .ut.i.suitesIn["tests/unit"],
    raze .ut.i.suitesIn each {"components/",x,"/tests/unit"} each string (key hsym `$.ut.root,"/components") except `README.md`_template;
if[count .ut.filter; .ut.suites:.ut.suites where .ut.suites like "*",.ut.filter,"*"];
if[0=count .ut.suites; -2 "no suites found",$[count .ut.filter; " matching ",.ut.filter; ""]; exit 2];

// "// @args ..." directive on any line of the suite: extra CLI args for its child q
.ut.i.suiteArgs:{[f] ls:read0 hsym `$.ut.root,"/",f; ls:ls where ls like "// @args *"; $[count ls; 9_first ls; ""]};
.ut.i.alive:{[pid] "0"~first system"kill -0 ",string[pid]," 2>/dev/null; echo $?"};
.ut.i.safeName:{[f] ssr[ssr[f;"/";"__"];".q";""]};

.ut.runSuite:{[f]
    nm:.ut.i.safeName f;
    out:.ut.resultsDir,"/",nm,".res"; logf:.ut.resultsDir,"/",nm,".log";
    system"rm -f ",out;
    cmd:"q ",.ut.runner," -file ",f," -out ",out," ",.ut.i.suiteArgs[f]," -q < /dev/null > ",logf," 2>&1 & echo $!";
    pid:"J"$first system cmd;
    t0:.z.p; timedOut:0b;
    while[.ut.i.alive pid;
        if[.ut.timeout<(.z.p-t0)%1000000000; timedOut:1b; system"kill -9 ",string[pid]," 2>/dev/null"; system"sleep 0.2"; :.ut.i.timeoutRow[f;logf]];
        system"sleep 0.1"];
    if[()~key hsym `$out;
        :enlist `file`feature`name`status`msg`ms!(f;"";"<run>";`error;"child q wrote no report (crashed or exited early) — see ",logf;.ut.i.ms t0)];
    r:get hsym `$out;
    if[0=count r; r:enlist `file`feature`name`status`msg`ms!(f;"";"<run>";`error;"suite made no assertions";0f)];
    r
 };
.ut.i.timeoutRow:{[f;logf]
    enlist `file`feature`name`status`msg`ms!(f;"";"<timeout>";`timeout;"exceeded ",string[.ut.timeout],"s budget, killed — see ",logf;1000f*.ut.timeout)};

// ── JUnit XML ───────────────────────────────────────────────────────────
.ut.i.esc:{[s] s:.ut.i.str s; ssr/[s; ("&";"<";">";"\"");("&amp;";"&lt;";"&gt;";"&quot;")]};
.ut.i.attr:{[k;v] " ",string[k],"=\"",.ut.i.esc[v],"\""};
.ut.i.secs:{[ms] string ms%1000};
.ut.i.case:{[r]
    body:$[r[`status]=`pass; "";
        r[`status]=`skip; "<skipped",.ut.i.attr[`message;r`msg],"/>";
        r[`status]=`fail; "<failure",.ut.i.attr[`message;r`msg],"/>";
        "<error",.ut.i.attr[`type;string r`status],.ut.i.attr[`message;r`msg],"/>"];
    "    <testcase",.ut.i.attr[`classname;$[count r`feature;r`feature;r`file]],.ut.i.attr[`name;r`name],.ut.i.attr[`time;.ut.i.secs r`ms],">",body,"</testcase>"
 };
.ut.i.counts:{[t] `tests`failures`errors`skipped`time!(count t; sum t[`status]=`fail; sum t[`status] in `error`timeout; sum t[`status]=`skip; .ut.i.secs sum t`ms)};
.ut.i.suiteXml:{[t]
    c:.ut.i.counts t;
    ("  <testsuite",.ut.i.attr[`name;first t`file],raze .ut.i.attr'[key c;string value c],">"),
    .ut.i.case each t,
    enlist "  </testsuite>"
 };
.ut.junitXml:{[R]
    c:.ut.i.counts R;
    (enlist "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"),
    (enlist "<testsuites",raze .ut.i.attr'[key c;string value c],">"),
    (raze .ut.i.suiteXml each R group R`file),
    enlist "</testsuites>"
 };

// ── Run ─────────────────────────────────────────────────────────────────
-1 "run-unit: ",string[count .ut.suites]," suite(s), ",string[.ut.timeout],"s budget each, kx.test ",
    $[@[{.test:use`kx.test;1b};::;{0b}]; "installed"; "not installed (.ut shim only)"];
R:raze {[f]
    r:.ut.runSuite f;
    c:.ut.i.counts r;
    -1 "  ",(60$f)," ",string[c`tests]," assertions, ",string[c`failures]," failed, ",string[c`errors]," errors, ",string[c`skipped]," skipped (",string[`int$sum r`ms]," ms)";
    r
 } each .ut.suites;
bad:select from R where status in `fail`error`timeout;
if[count bad;
    -2 "";
    -2 "FAILURES:";
    {-2 "  [",string[x`status],"] ",x[`file]," :: ",x[`feature]," :: ",x[`name]," — ",x`msg} each bad];
(hsym `$.ut.junit) 0: .ut.junitXml R;
c:.ut.i.counts R;
-1 "";
-1 "run-unit: ",string[c`tests]," assertions in ",string[count .ut.suites]," suite(s): ",
    string[sum R[`status]=`pass]," passed, ",string[c`failures]," failed, ",string[c`errors]," errors/timeouts, ",string[c`skipped]," skipped — ",
    $[count bad;"FAIL";"PASS"],"  (junit: ",.ut.junit,")";
exit $[count bad; 1; 0]
