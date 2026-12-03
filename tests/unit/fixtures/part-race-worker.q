// tests/unit/fixtures/part-race-worker.q — one side of the two-process stub race driven by
// tests/unit/part-race-test.q (a helper, never run as a suite). Two of these run against one
// HDB root, in lockstep over the same dates:
//
//   -role owner   owns table t1: for each date writes 200 rows, by -mode
//                   hdbw  .hdbw.savePart: the first write of a date is built aside and renamed
//                         in (batch loader, document ingest)
//                   dpft  .Q.dpft in place (a legacy writer; the RDB on a segmented root)
//                   set   one in-place `set` of the enumerated splay (a legacy writer)
//                 and records what it wrote under -exp for the check
//   -role filler  owns table t0: for each date writes one row of t0 (.hdbw.savePart: built aside,
//                 a new date arrives whole, stubs included), then makes "an empty t1
//                 where missing" in every partition, by -fill
//                   part  .hdbw.fill (core/utils/part.q: build aside, rename)   — the product
//                   chk   .Q.chk     (in place)  — the former behaviour, kept so the defect
//                         can be reproduced by hand; no suite asserts on it
//
// Date i is written at -start + i*-step ms + -lag ms + a random jitter below -jitter ms, so
// -lag decides which side tends to reach a date first. Each side writes <out>/<role>.res (a
// dictionary) and then <out>/<role>.done.
//
// q part-race-worker.q -home <repo> -role owner|filler -root <hdb> -out <dir> -exp <dir>
//   -iters N -start <timestamp> -step ms -lag ms -jitter ms [-mode hdbw|dpft|set] [-fill part|chk] -q
a:.Q.opt .z.x;
g:{[k;d] $[k in key a; first a k; d]};
home:g[`home;""]; role:`$g[`role;"owner"]; root:hsym `$g[`root;""]; out:g[`out;""]; expd:hsym `$g[`exp;""];
I:"J"$g[`iters;"50"]; st:"P"$g[`start;""]; stepN:1000000*"J"$g[`step;"30"]; lagN:1000000*"J"$g[`lag;"0"];
jit:"F"$g[`jitter;"6"]; M:`$g[`mode;"hdbw"]; F:`$g[`fill;"part"];
if[count home; setenv[`RA_HOME; home]];
system"l ",home,"/components/batch-ingest/utils/hdbwrite.q";
// hdbwrite.q checks every write against the per-table ownership rule (.part.check). No catalog
// is loaded here, so state one: both tables belong to the batch role, and so do both workers.
.catalog.partitioned:`t0`t1; .catalog.persisted:{[] `symbol$()}; .catalog.owner:{[t] $[t in `t0`t1; `batch; `]};
.part.setRole`batch;
system"S ",string 7+`owner=role;
errs:(); stubbed:`symbol$();
waitFor:{[i] w:st+lagN+(i*stepN)+`long$1000000*first 1?jit; while[.z.p<w; ::];};
day:{[i] 2001.01.01+i};

mk:{[i] s:(`$("n",string[i],"_"),/:string til 30),`$"S",/:string til 20; ([] time:200#.z.n; sym:200?s; v:til 200)};
t1:([] time:`timespan$(); sym:`symbol$(); v:`long$());
ownerWrite:{[d;t]
    $[M=`hdbw; .hdbw.savePart[root;d;`t1;t;cols t];
      M=`dpft; [`t1 set t; .Q.dpft[root;d;`sym;`t1]];
      (` sv root,(`$string d),`t1,`) set .Q.en[root] t];
 };
ownerStep:{[i]
    t:mk i; waitFor i;
    (` sv expd,`$string i) set t;
    r:@[{[d;t] ownerWrite[d;t]; `ok}[day i]; t; {x}];
    if[not `ok~r; errs,::enlist (i;r)];
 };

// `stubbed` collects the dates this side reached first: the owner's table was not there yet when
// this side started the date (its own commit then brings the date in whole, with a t1 stub, or
// its fill makes the stub).
fillerStep:{[i]
    waitFor i; d:day i;
    first1:()~key ` sv root,(`$string d),`t1;
    r:@[{[d]
        t:([] time:enlist 0D; sym:enlist `X; v:enlist 0);
        .hdbw.savePart[root;d;`t0;t;cols t];
        $[F=`chk; .Q.chk root; .hdbw.fill root]; `ok}; d; {(`E;x)}];
    $[`E~first r; errs,::enlist (i;last r); first1; stubbed,::`$string d; ::];
 };

while[.z.p<st; ::];
$[role=`owner; ownerStep each til I; fillerStep each til I];
(hsym `$out,"/",string[role],".res") set `errs`stubbed!(errs; stubbed);
(hsym `$out,"/",string[role],".done") 0: enlist "done";
exit 0
