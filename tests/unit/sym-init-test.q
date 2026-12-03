// tests/unit/sym-init-test.q — the HDB sym file the launcher creates (core/scripts/lib/launch.sh
// ra_ensure_sym, called by ra_ensure_dirs in every launch path) seen from q: the file is a valid
// empty symbol list, .Q.en extends it, the temp and lock names the step uses are invisible to
// the HDB's `\l`, and N concurrent first writers of a fresh HDB lose nothing.
//
// The concurrency check starts N child q processes per trial (tests/unit/fixtures/sym-writer.q),
// each running ra_ensure_sym and then its first partition write (the real .hdbw.append and
// .hdbw.finalise) at the same instant, the way the containers of a stack reach a fresh volume.
// It spawns q children but no stack: nothing listens on a port. SYM_INIT_TRIALS and
// SYM_INIT_WRITERS size it (defaults 4 trials of 8 writers).
// The shell-level contract (bytes, idempotence, zero-byte repair, refusal, concurrency of the
// step itself) is in tests/test_sym_init.py.
// Run through: q tests/unit/run-unit.q -suite sym-init -q
tmp:.ut.tmpdir[];
lib:.ut.home,"/core/scripts/lib/launch.sh";
qbin:$[(count .z.X) and count first .z.X; first .z.X; "q"];
// run the launcher step on a directory; returns the exit status
ensure:{[dir] "J"$first system"bash -c '. \"",lib,"\"; ra_ensure_sym \"",dir,"\"' >/dev/null 2>&1; echo $?"};
fresh:{[name] d:tmp,"/",name; system"rm -rf ",d; system"mkdir -p ",d; d};
bytes:{[f] read1 hsym `$f};

.ut.feature "ra_ensure_sym: the file q reads";
h1:fresh "single";
.ut.match["exit status 0 on a fresh HDB directory"; {ensure h1}; 0];
.ut.match["sym holds the 8-byte empty symbol list"; {bytes h1,"/sym"}; 0xff010b0000000000];
.ut.match["q reads it as an empty symbol vector"; {get hsym `$h1,"/sym"}; `symbol$()];
.ut.match["nothing else is left in the HDB root"; {key hsym `$h1}; enlist `sym];
.ut.match[".Q.en enumerates against it and extends it"; {t:.Q.en[hsym `$h1] ([] sym:`a`b`a; v:1 2 3); (type t`sym; get hsym `$h1,"/sym")}; (20h; `a`b)];
.ut.match["a second run leaves the extended file alone"; {ensure h1; get hsym `$h1,"/sym"}; `a`b];
.ut.match["a partition written against it loads with the root"; {
    (hsym `$h1,"/2020.01.01/t/") set .Q.en[hsym `$h1] ([] time:2#0D; sym:`b`c; v:1 2);
    system"l ",h1; r:value exec sym from select from t where date=2020.01.01; system"cd ",.ut.home; r}; `b`c];

.ut.feature "why the content matters: a zero-byte sym";
h2:fresh "zero";
(hsym `$h2,"/sym") 1: `byte$();
.ut.err[".Q.en against a zero-byte sym signals (so `touch` is not a way to create it)"; {.Q.en[hsym `$h2] ([] sym:`a`b)}; "*"];
.ut.match["the launcher step repairs it in an HDB without data"; {ensure h2; bytes h2,"/sym"}; 0xff010b0000000000];
.ut.match[".Q.en works after the repair"; {.Q.en[hsym `$h2] ([] sym:`a`b); get hsym `$h2,"/sym"}; `a`b];
h3:fresh "zerodata";
(hsym `$h3,"/2020.01.01/t/") set .Q.en[hsym `$h3] ([] time:2#0D; sym:`b`c; v:1 2);
(hsym `$h3,"/sym") 1: `byte$();
.ut.match["a zero-byte sym beside data is refused (exit 1) and left as found"; {(ensure h3; count bytes h3,"/sym")}; (1; 0)];

.ut.feature "the temp and lock names are invisible to the HDB's directory load";
h4:fresh "names";
ensure h4;
(hsym `$h4,"/sym.init.host.1.2$") 1: `byte$();          / even a torn (zero-byte) temp file
system"mkdir ",h4,"/sym.repair.lock\\$";
.ut.match["\\l of the root ignores names ending in $"; {r:@[{system"l ",x; `ok}; h4; {x}]; system"cd ",.ut.home; r}; `ok];
.ut.match["a dot-prefixed file is NOT ignored (why the names end in $ and do not start with a dot)"; {
    (hsym `$h4,"/.sym.init") 1: `byte$();
    r:@[{system"l ",x; `ok}; h4; {`signalled}]; system"cd ",.ut.home; hdel hsym `$h4,"/.sym.init"; r}; `signalled];

.ut.feature "N concurrent first writers of a fresh HDB lose nothing";
N:$[count e:getenv`SYM_INIT_WRITERS; "J"$e; 8];
TRIALS:$[count e:getenv`SYM_INIT_TRIALS; "J"$e; 4];
writer:.ut.home,"/tests/unit/fixtures/sym-writer.q";
// one trial: N writers released together; returns (writers that printed OK; errors; symbols in
// sym; distinct symbols in sym; dates whose sym column does not decode to what its writer wrote;
// entries left in the root that are neither sym nor a date)
trial:{[i]
    d:fresh "race";
    startAt:string .z.p+0D00:00:01;
    cmd:"bash -c 'for w in $(seq 0 ",string[N-1],"); do env ",qbin," ",writer," -home ",.ut.home," -root ",d," -wid $w -start ",startAt," -q > ",d,".w$w.out 2>&1 < /dev/null & done; wait'";
    system cmd;
    out:raze {[d;w] read0 hsym `$d,".w",string[w],".out"}[d] each til N;
    system"rm -f ",d,".w*.out";
    s:get hsym `$d,"/sym";
    shared:`$"shared_",/:string til 50;
    wrong:sum {[d;s;shared;w]
        own:`$("w",string[w],"_"),/:string til 50;
        c:@[{get hsym `$x}; d,"/",string[2020.01.01+w],"/t/sym"; {`long$()}];
        not (asc own,shared)~s `long$c}[d;s;shared] each til N;
    `long$(sum out like "OK"; sum out like "ERR*"; count s; count distinct s; wrong; count (key hsym `$d) except (`sym;`$"stage$"),`$string 2020.01.01+til N)
 };
R:trial each til TRIALS;
want:(N; 0; 50+50*N; 50+50*N; 0; 0);
.ut.match["every writer of every trial succeeded, sym holds each symbol once, every date decodes to its writer's symbols (",string[TRIALS]," trials x ",string[N]," writers)";
    {distinct R}; enlist want];
