// tests/unit/part-race-test.q — core/utils/part.q under a real two-process race: the owner of a
// table writing its first rows of a date while another process creates "an empty table where
// missing" for the same <date>/<table>. With stubs written in place (.Q.chk, the former
// .rdb.fillPartitions) this lost every row of the owner in 10 of 3000 date-writes
// (reports/2026-11-30-sym-file-locking-verify.md, N2). Two child q processes
// (fixtures/part-race-worker.q) run in lockstep over the same dates against one HDB root, in
// both orders (the stub creator tends to reach a date first; the owner tends to), and with the
// three ways an owner's first write of a date can be made (.hdbw.savePart, which builds aside
// and renames in; an in-place .Q.dpft; an in-place `set`). After each trial the root is checked from disk: every owner row present exactly
// once, no error on either side, every partition carries both tables with a .d, nothing left
// in the build directory (stage$). The stub creator writes its own table through
// .hdbw.savePart too, so a new date arrives from it whole (its table plus a stub of the
// owner's): the dpft and set modes are LEGACY in-place first writes racing that (the window
// .part.stub and .part.end must survive); the hdbw mode is two build-aside commits of one date
// racing each other.
// The children are started by this suite and stopped by pid if they overrun; no ports.
// Run through: q tests/unit/run-unit.q -suite part-race -q
tmp:.ut.tmpdir[];
qbin:$[(count .z.X) and count first .z.X; first .z.X; "q"];
worker:.ut.home,"/tests/unit/fixtures/part-race-worker.q";
I:40;                                    / dates per trial
STEP:40;                                 / ms between dates

start:{[] p:.z.p+0D00:00:01.5; string p};
spawn:{[dir;role;extra]
    cmd:"env ",qbin," ",worker," -home ",.ut.home," -role ",role," -root ",dir,"/hdb -out ",dir," -exp ",dir,"/exp",
        " -iters ",string[I]," -step ",string[STEP]," ",extra," -q < /dev/null > ",dir,"/",role,".log 2>&1 & echo $!";
    "J"$first system cmd
 };
done:{[dir] all {[dir;r] not ()~key hsym `$dir,"/",r,".done"}[dir] each ("owner";"filler")};
// Run one trial; returns a dictionary of what the disk holds afterwards.
trial:{[name;mode;ownerLag;fillerLag]
    dir:tmp,"/",name;
    system"mkdir -p ",dir,"/hdb ",dir,"/exp";
    root:hsym `$dir,"/hdb";
    (` sv root,`sym) set `symbol$();            / the launcher creates sym before any writer starts
    st:start[];
    pids:(spawn[dir;"owner";"-start ",st," -mode ",mode," -lag ",string ownerLag];
          spawn[dir;"filler";"-start ",st," -fill part -lag ",string fillerLag]);
    n:0; while[(not done dir) and n<300; system"sleep 0.2"; n+:1];
    if[not done dir; {@[system; "kill -9 ",string x; {}]} each pids; :`timeout`pids!(1b; pids)];
    o:get hsym `$dir,"/owner.res"; f:get hsym `$dir,"/filler.res";
    sy:get ` sv root,`sym;
    // read a splay off disk without mounting the root: every column, the enumeration resolved
    rd:{[root;sy;d;t] @[{[sy;p] m:get p; flip cols[m]!{[sy;m;c] v:m c; $[20h=type v; sy "j"$v; v]}[sy;m] each cols m}[sy]; ` sv root,(`$string d),t,`; {`ERR}]}[root;sy];
    st1:{[dir;rd;i]
        e:get hsym `$dir,"/exp/",string i; r:rd[2001.01.01+i;`t1];
        $[`ERR~r; `unreadable; 0=count r; `lost; count[r]>count e; `dup; count[r]<count e; `short;
          ((`v xasc e)`sym)~(`v xasc r)`sym; `ok; `bad]}[dir;rd] each til I;
    t0n:{[rd;i] r:rd[2001.01.01+i;`t0]; $[`ERR~r; -1; count r]}[rd] each til I;
    parts:key[root] except `sym,`$"stage$";
    dOk:all {[root;p] all {[root;p;t] `.d in key ` sv root,p,t}[root;p] each `t0`t1}[root] each parts;
    `timeout`ownerErrs`fillerErrs`t1`t0rows`parts`dOk`wipLeft`stubFirst`nested!(0b; o`errs; f`errs; count each group st1; distinct t0n;
        count parts; dOk; count @[key; ` sv root,`$"stage$"; {()}]; count distinct f`stubbed;
        any {[root;p] any `t1`t0 in raze {[root;p;t] key ` sv root,p,t}[root;p] each `t0`t1}[root] each parts)
 };
check:{[name;r;order]
    R::r;
    .ut.false[name,": both processes finished"; {R`timeout}];
    if[r`timeout; :()];
    .ut.match[name,": every owner date-write is intact (all rows, once)"; {R`t1}; enlist[`ok]!enlist I];
    .ut.match[name,": the owner saw no error"; {count R`ownerErrs}; 0];
    .ut.match[name,": the stub creator saw no error (losing the race is not one)"; {count R`fillerErrs}; 0];
    .ut.match[name,": the stub creator's own table is intact"; {R`t0rows}; enlist 1];
    .ut.match[name,": every partition carries both tables, each with a .d, none nested"; {(R`parts; R`dOk; R`nested)}; (I; 1b; 0b)];
    .ut.match[name,": no build is left behind"; {R`wipLeft}; 0];
    $[order=`stubFirst; .ut.true[name,": the stub creator did reach dates before the owner"; {0<R`stubFirst}];
      order=`ownerFirst; .ut.true[name,": the owner did reach dates before the stub creator"; {I>R`stubFirst}];
      ::];
 };

// lag in ms: the side with the lag reaches each date later. 0/0 is the unbiased collision.
.ut.feature "owner by .hdbw.savePart (batch loader, document ingest): two build-aside commits of one date";
check["hdbw, stub creator first"; trial["hdbw_sf";"hdbw";20;0]; `stubFirst];
check["hdbw, owner first";        trial["hdbw_of";"hdbw";0;20]; `ownerFirst];
check["hdbw, head-on";            trial["hdbw_ho";"hdbw";0;0]; `none];

.ut.feature "owner by .Q.dpft (the RDB end-of-day save)";
check["dpft, stub creator first"; trial["dpft_sf";"dpft";20;0]; `stubFirst];
check["dpft, owner first";        trial["dpft_of";"dpft";0;20]; `ownerFirst];
check["dpft, head-on";            trial["dpft_ho";"dpft";0;0]; `none];

.ut.feature "owner by a plain set of the splay";
check["set, stub creator first";  trial["set_sf";"set";20;0]; `stubFirst];
check["set, head-on";             trial["set_ho";"set";0;0]; `none];
