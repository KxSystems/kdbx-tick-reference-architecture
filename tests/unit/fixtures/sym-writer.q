// tests/unit/fixtures/sym-writer.q — one first writer of a fresh HDB (helper of sym-init-test.q
// and tests/test_sym_init.py; never run as a suite).
//
//   q sym-writer.q -home RA_HOME -root HDB_DIR -wid N -start TIMESTAMP [-init 0|1] [-save 0|1] -q
//
// Waits for the barrier (-start, so every writer of a trial acts in the same instant), then does
// what a process of the stack does on a fresh HDB volume: with -init 1 the launcher's
// ra_ensure_sym (core/scripts/lib/launch.sh), then its first partition write through the real
// splay-write primitives of components/batch-ingest/utils/hdbwrite.q. Each writer owns one
// date (2020.01.01+wid) and writes 50 symbols only it uses plus 50 symbols every writer adds at
// the same moment. -init 0 is the control: q creates the missing sym file itself (shared
// `sym$` + rename), the race the launcher step removes. -save 1 writes with the one-shot
// .hdbw.savePart (build aside + rename + the fill of missing tables) instead of the plain
// build-aside write (.hdbw.write): since core 1.5 a first write is never made in place.
// Prints "OK" or "ERR <signal>" and exits 0.
a:.Q.opt .z.x;
home:first a`home; dir:first a`root; root:hsym `$dir; W:"J"$first a`wid; startAt:"P"$first a`start;
// first a`init is a 1-char STRING: compare with enlist "1", not the atom "1"
init:$[`init in key a; (enlist "1")~first a`init; 1b];
save1:$[`save in key a; (enlist "1")~first a`save; 0b];
// hdbwrite.q finds core/utils/part.q through RA_CORE / RA_HOME
setenv[`RA_HOME; home]; setenv[`RA_CORE; home,"/core"];
system"l ",home,"/components/batch-ingest/utils/hdbwrite.q";
// hdbwrite.q checks every write against the per-table ownership rule (.part.check). No catalog
// is loaded here: this writer is the batch role and owns its table.
.catalog.partitioned:enlist `t; .catalog.persisted:{[] `symbol$()}; .catalog.owner:{[x] $[x=`t; `batch; `]};
.part.setRole`batch;
own:`$("w",string[W],"_"),/:string til 50;
shared:`$"shared_",/:string til 50;
t:([] time:100#0D00:00:01; sym:own,shared; v:til 100);
d:2020.01.01+W;
while[.z.p<startAt; ::];
if[init; system"bash -c '. \"",home,"/core/scripts/lib/launch.sh\"; ra_ensure_sym \"",dir,"\"'"];
r:@[{[x] $[save1; .hdbw.savePart[root;d;`t;t;cols t]; .hdbw.write[root;d;`t;t;cols t;`overwrite]]; `ok}; ::; {x}];
-1 $[r~`ok; "OK"; "ERR ",r];
exit 0
