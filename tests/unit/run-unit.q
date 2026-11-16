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
//   .ut.like[s;pat] glob match for conditions (handles "a*b*c", which `like` cannot)
//   .ut.loadDefs[file;names] / .ut.tmpdir[] / .ut.home — see "Suite helpers" below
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
    // a dictionary row: a plain list of (mostly) strings is taken as COLUMNS by upsert ('length)
    `.ut.REPORT upsert `file`feature`name`status`msg`ms!(.ut.file; .ut.FEATURE; .ut.i.str name; status; .ut.i.trunc msg; ms);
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
    .ut.i.run[name;input;{[e;r] ok:.[{all raze x=y}; (r;e); {0b}];       / . not @: two arguments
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
    pat:$[0=count pat; enlist "*"; (),pat];        / (),: a one-char pattern such as "*" is an atom
    .ut.i.rec[name;
        $[not r 0; `fail; .ut.like[r 1; pat]; `pass; `fail];
        $[not r 0; "expected a signal, got ",.Q.s1 r 1; .ut.like[r 1; pat]; ""; "signal '",(r 1),"' does not match ",pat];
        .ut.i.ms t0]
 };
.ut.skip:{[name;reason] .ut.i.rec[name;`skip;reason;0f]};
// Glob match that tolerates what q's `like` does not: several `*` with the first one not
// leading ("a*b*c" signals 'nyi) — such a pattern is matched piecewise, in order. `[` keeps its
// `like` meaning (a character class), so write "?x?" to match a literal "[x]".
.ut.like:{[s;p]
    s:.ut.i.str s; p:(),p;
    r:@[{x like y}[s]; p; {`nyi}];
    if[not `nyi~r; :r];
    parts:"*" vs p;
    if[count first parts; if[not (count[first parts]#s)~first parts; :0b]];
    if[count last parts; if[not (neg[count last parts]#s)~last parts; :0b]];
    // every piece must occur, each after the previous one
    pos:{[s;pos;part] if[null pos; :pos]; if[0=count part; :pos]; i:(pos _ s) ss part; $[0=count i; 0N; pos+i[0]+count part]}[s]/[0; parts];
    not null pos
 };

// ── Suite helpers ───────────────────────────────────────────────────────
// Repository root, for loading the file under test (RA_HOME is set by the parent).
.ut.home:$[count h:getenv`RA_HOME; h; first system"pwd"];
// A per-suite scratch directory (tests/unit/results/scratch/<suite>), emptied on first call,
// for suites that need files (an HDB splay, a watermark file, a schema dir). Returns the path.
.ut.tmpdir:{[]
    d:.ut.home,"/tests/unit/results/scratch/",ssr[ssr[.ut.file;"/";"__"];".q";""];
    if[not .ut.i.tmpReady; system"rm -rf ",d; system"mkdir -p ",d; .ut.i.tmpReady::1b];
    d
 };
.ut.i.tmpReady:0b;
// Load only the named top-level definitions from a q file, without running the rest of it.
// For process scripts (batch.q, ingest.q) whose pure helpers sit beside load-time side effects
// (CLI parsing, main.q, connects). A definition is the line whose trimmed text starts with
// "<name>:" plus every following line indented deeper than it. Signals when a name is absent.
// Returns the names loaded.
.ut.loadDefs:{[file;names]
    ls:read0 hsym `$.ut.i.abs file;
    names:(),names;
    ind:{$[0=count trim x; 0W; sum mins " "=x]} each ls;      / blank lines continue a body
    tr:ltrim each ls;
    starts:{[tr;n] first where tr like (string n),":*"}[tr] each names;
    if[any null starts; '"definition(s) not found in ",file,": "," " sv string names where null starts];
    body:{[ls;ind;s]
        n:s+1+sum mins (ind (s+1)_til count ls)>ind s;
        ls[s]:(ind s)_ls s;
        ls s+til n-s
     }[ls;ind] each starts;
    tmp:.ut.home,"/tests/unit/results/defs-",ssr[ssr[.ut.file;"/";"__"];".q";""],"-",string[.z.i],".q";
    (hsym `$tmp) 0: raze body;
    system"l ",tmp;
    system"rm -f ",tmp;
    names
 };
.ut.i.abs:{[p] $[any p[0] in "/:"; p; .ut.home,"/",p]};
// Is kx.test installed? Checked on disk first (the roots `use` resolves, as launch.sh's
// ra_module_roots) because a failing `use` prints every path it tried to the console.
.ut.i.moduleRoots:{[]
    r:$[count q:getenv`QPATH; (":" vs q),\:"/kx"; ()];
    if[count q:getenv`QHOME; r,:enlist q,"/mod/kx"];
    r,(getenv[`HOME],"/.kx/mod/kx"; getenv[`HOME],"/q/mod/kx")
 };
.ut.i.kxTestPresent:{[]
    any {[root] fs:key hsym `$root; $[(()~fs) or 11h<>type fs; 0b; any raze (string fs) like/: ("test";"test.*")]} each .ut.i.moduleRoots[]
 };
.ut.i.loadKxTest:{[] $[.ut.i.kxTestPresent[]; @[{.test:use`kx.test; 1b}; ::; {0b}]; 0b]};

// ── Child: run one suite and save its report ────────────────────────────
if[`file in key args;
    if[count h:getenv`RA_HOME; system"cd ",h];
    .ut.file:first args`file;
    .ut.native:.ut.i.loadKxTest[];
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
if[0=count getenv`LOG_FILE; setenv[`LOG_FILE;enlist "0"]];
if[0=count getenv`PROCESS_LOG_DIR; setenv[`PROCESS_LOG_DIR; .ut.resultsDir,"/proclogs"]];
.ut.timeout:$[`timeout in key args; "J"$first args`timeout; 120];
.ut.junit:$[`junit in key args; first args`junit; .ut.resultsDir,"/junit.xml"];
.ut.filter:$[`suite in key args; first args`suite; ""];
.ut.runner:.ut.root,"/tests/unit/run-unit.q";
// The child q is the same binary that started this parent (first .z.X), so a parent started
// by absolute path works on a runner where q is not on PATH
.ut.qbin:$[(count .z.X) and count first .z.X; first .z.X; "q"];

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
// enlist: system returns a 1-char STRING; "0"~"0"-the-string is the atom-vs-vector trap (always 0b)
.ut.i.alive:{[pid] (enlist "0")~first system"kill -0 ",string[pid]," 2>/dev/null; echo $?"};
.ut.i.safeName:{[f] ssr[ssr[f;"/";"__"];".q";""]};

.ut.runSuite:{[f]
    nm:.ut.i.safeName f;
    out:.ut.resultsDir,"/",nm,".res"; logf:.ut.resultsDir,"/",nm,".log";
    system"rm -f ",out;
    // "env " prefix: q intercepts a system string whose first token is a single letter ("q ...")
    // as one of its own \-commands, prints the output and returns :: — the pid was never captured
    cmd:"env ",.ut.qbin," ",.ut.runner," -file ",f," -out ",out," ",.ut.i.suiteArgs[f]," -q < /dev/null > ",logf," 2>&1 & echo $!";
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
.ut.i.secs:{[ms] .Q.f[6; ms%1000]};
.ut.i.case:{[r]
    body:$[r[`status]=`pass; "";
        r[`status]=`skip; "<skipped",.ut.i.attr[`message;r`msg],"/>";
        r[`status]=`fail; "<failure",.ut.i.attr[`message;r`msg],"/>";
        "<error",.ut.i.attr[`type;string r`status],.ut.i.attr[`message;r`msg],"/>"];
    "    <testcase",.ut.i.attr[`classname;$[count r`feature;r`feature;r`file]],.ut.i.attr[`name;r`name],.ut.i.attr[`time;.ut.i.secs r`ms],">",body,"</testcase>"
 };
.ut.i.counts:{[t] `tests`failures`errors`skipped`time!(count t; `long$sum t[`status]=`fail; `long$sum t[`status] in `error`timeout; `long$sum t[`status]=`skip; .ut.i.secs sum t`ms)};
.ut.i.suiteXml:{[t]
    c:.ut.i.counts t;
    (enlist "  <testsuite",.ut.i.attr[`name;first t`file],raze .ut.i.attr'[key c;.ut.i.str each value c],">"),
    (.ut.i.case each t),            / parenthesised: `t,enlist ...` would bind first and feed the closing tag to .ut.i.case
    enlist "  </testsuite>"
 };
.ut.junitXml:{[R]
    c:.ut.i.counts R;
    (enlist "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"),
    (enlist "<testsuites",raze .ut.i.attr'[key c;.ut.i.str each value c],">"),
    (raze .ut.i.suiteXml each R group R`file),
    enlist "</testsuites>"
 };

// ── Run ─────────────────────────────────────────────────────────────────
-1 "run-unit: ",string[count .ut.suites]," suite(s), ",string[.ut.timeout],"s budget each, kx.test ",
    $[.ut.i.loadKxTest[]; "installed"; "not installed (.ut shim only)"];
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
