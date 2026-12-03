// components/batch-ingest/tests/unit/batch-ownership-test.q — src/batch.q as a writer under
// per-table ownership, run as the REAL one-shot process (a grandchild q per load) against a
// scratch HDB root, schema directory and deployment catalog: `trade is streamed and partitioned
// (owned by the end-of-day saver, the core default `rdb), `ref is partitioned only (the batch
// role's own). Covers: the loader's own table on any date; another role's table refused on the
// current day and on a closing day (its TP log, or intraday staging, with no closure record)
// before the file is read, exit code 3, nothing written; the delegate rule on a closed day
// (fixture closure records, complete=1 and complete=0) and on a historical date, with
// delegate=1 in the .owner marker; -mode append (a copy, then the commit) and -mode overwrite;
// a load that dies part-way leaving the live partition byte-identical; a claim that takes the
// loader's table away; and that the loader no longer uses `.Q.chk` or removes a live partition.
// Run through: q tests/unit/run-unit.q -suite batch-ownership -q
tmp:.ut.tmpdir[];
system"mkdir -p ",tmp,"/hdb ",tmp,"/schemas ",tmp,"/tplogs ",tmp,"/idb/stage ",tmp,"/ext";
(hsym `$tmp,"/schemas/t.q") 0: ("trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());"; "ref:([] time:`timespan$(); sym:`symbol$(); val:`float$());");
(hsym `$tmp,"/catalog.q") 0: (".catalog.placement:`trade`ref!(`rdb`hdb; enlist `hdb);"; ".catalog.partitioned:`trade`ref;"; ".catalog.streaming:enlist `trade;");
// an early extension, as a component's catalog-ext.q: another writer role claims `ref
(hsym `$tmp,"/ext/claim-ref.q") 0: enlist ".catalog.claim[`ingest; `ref; `ut];";
(hsym `$tmp,"/trade.csv") 0: ("sym,price"; "B,1"; "A,2"; "B,3");
(hsym `$tmp,"/trade2.csv") 0: ("sym,price"; "C,4");
(hsym `$tmp,"/ref.csv") 0: ("sym,val"; "Y,10"; "X,20");
// a file whose fourth line is longer than the chunk size: with -chunkSize 16 the loader saves
// the first chunks into its build, then meets the torn line and exits 1 — a load that dies
// after writing part of its rows
(hsym `$tmp,"/torn.csv") 0: ("sym,price"; "D,7"; "E,8"; "F,",60#"9");
hdb:hsym `$tmp,"/hdb";
// Run batch.q with the scratch stack environment; returns `exit`out!(code; console lines).
// The grandchild runs from a shell script (a system string starting with "q " is taken by q as
// one of its own commands) with stdout to a file and the exit code appended as the last line.
run:{[args;extAll]
    o:tmp,"/run.out"; sh:tmp,"/run.sh";
    (hsym `$sh) 0: ("#!/bin/sh";
        "export CATALOG_FILE='",tmp,"/catalog.q' TPLOG_DIR='",tmp,"/tplogs' TPLOG_NAME=tpLog IDB_DIR='",tmp,"/idb' LOG_FILE=0 RA_EXT_ALL='",extAll,"'";
        "unset RA_EXT_BATCH_UT";
        "q ",.ut.home,"/components/batch-ingest/src/batch.q ",args," -hdbDir ",tmp,"/hdb -schemaDir ",tmp,"/schemas -procName BATCH_UT -q > ",o," 2>&1 < /dev/null";
        "echo EXIT=$? >> ",o);
    system"/bin/sh ",sh;
    l:read0 hsym `$o;
    `exit`out!("J"$5_last l; -1_l)
 };
load1:{[file;t;dt;extra] run["-file ",tmp,"/",file," -table ",string[t]," -date ",string[dt]," ",extra; ""]};
said:{[r;sub] any {[sub;l] 0<count ss[l;sub]}[sub] each r`out};
rd:{[dt;t] sym::get ` sv hdb,`sym; get ` sv hdb,(`$string dt),t,`};
pdir:{[dt;t] ` sv hdb,(`$string dt),t};
snap:{[p] fs:asc (),key p; fs!{[p;f] read1 ` sv p,f}[p] each fs};
kv:{[f] l:read0 f; l:l where l like "*=*"; (`$(l?\:"=")#'l)!(1+l?\:"=")_'l};
marker:{[dt;t] kv ` sv pdir[dt;t],`.owner};
builds:{[] count (),@[key; ` sv hdb,`$"stage$"; {()}]};
closeRec:{[dt;complete]
    system"mkdir -p '",tmp,"/hdb/closed$'";
    (hsym `$tmp,"/hdb/closed$/",string dt) 0: ("date=",string dt; "complete=",string complete; "reason=",$[complete=1; ""; "missing-log"]; "by=rdb"; "proc=RDB"; "epoch=-1"; "msgs=3"; "rows=trade:3"; "skipped="; "at=",string .z.p);};
tplog:{[dt] (hsym `$tmp,"/tplogs/tpLog",string dt) 0: enlist "log";};
TODAY:.z.D;                    / the loader's calendar (local, like the tickerplant's)
H:2019.06.03;                  / a historical date the stack never saw

.ut.feature "the loader's own table: any date, as the owner";
r:load1["ref.csv";`ref;H;""];
.ut.match["a historical date: exit 0"; {r`exit}; 0];
.ut.match["rows on disk, sorted by sym, p# on sym"; {t:rd[H;`ref]; (count t; value exec sym from t; attr t`sym)}; (2; `X`Y; `p)];
.ut.match["the .owner marker: batch wrote its own table"; {`role`writer`delegate`complete#marker[H;`ref]}; `role`writer`delegate`complete!("batch";"batch";enlist "0";enlist "1")];
.ut.true["the loader says it committed as the owner"; {said[r;"Committed 2019.06.03/ref as owner"]}];
r:load1["ref.csv";`ref;TODAY;""];
.ut.match["the current day: exit 0 (the owner is not bound by the closed-date rule)"; {r`exit}; 0];
.ut.match["...written"; {count rd[TODAY;`ref]}; 2];
.ut.match["a future date: exit 0"; {(load1["ref.csv";`ref;TODAY+3;""])`exit}; 0];
.ut.true["the sym file exists and is a valid symbol list"; {11h=type get ` sv hdb,`sym}];
.ut.match["no build is left behind"; {builds[]}; 0];
.ut.true["the commit left an empty stub of the other partitioned table nowhere: trade exists in no partition yet"; {not any {`trade in key ` sv hdb,x} each (key hdb) where (string key hdb) like "[0-9]*"}];

.ut.feature "another role's table: refused on the current day, before the file is read";
r:load1["trade.csv";`trade;TODAY;""];
.ut.match["exit code 3 (ownership)"; {r`exit}; 3];
.ut.true["the refusal names the role, the table, the date, the owner and why"; {said[r;"ownership: batch may not write trade for ",string[TODAY],": owned by rdb (the date is open)"]}];
.ut.true["and says what the loader may do instead"; {said[r;"CLOSED dates only"]}];
.ut.false["the file was never read"; {said[r;"File size"] or said[r;"Reading file"]}];
.ut.match["nothing was written: no table, no build"; {(key pdir[TODAY;`trade]; builds[])}; (();0)];
.ut.match["the same for a future date"; {(load1["trade.csv";`trade;TODAY+1;""])`exit}; 3];
.ut.match["a missing file is still reported for a date the loader may write (exit 1, not 3)"; {(run["-file ",tmp,"/nope.csv -table trade -date ",string H;""])`exit}; 1];

.ut.feature "another role's table: refused on a closing day (open until the saver's closure record)";
C1:TODAY-1; tplog C1;
r:load1["trade.csv";`trade;C1;""];
.ut.match["the day's TP log exists and it has no closure record: exit 3"; {r`exit}; 3];
.ut.true["saying the date is open"; {said[r;"(the date is open)"]}];
.ut.match["nothing was written"; {(key pdir[C1;`trade]; builds[])}; (();0)];
C3:TODAY-3; system"mkdir -p ",tmp,"/idb/stage/",string C3;
.ut.match["intraday staging for the day and no closure record: exit 3"; {(load1["trade.csv";`trade;C3;""])`exit}; 3];
.ut.match["the loader's own table is still loadable on a closing day"; {(load1["ref.csv";`ref;C1;""])`exit}; 0];

.ut.feature "the delegate rule: a closed date of another role's table";
closeRec[C1;1];
r:load1["trade.csv";`trade;C1;""];
.ut.match["the closing day once its closure record says complete=1: exit 0"; {r`exit}; 0];
.ut.match["the marker records the owner, the writer and delegate=1"; {`role`writer`delegate#marker[C1;`trade]}; `role`writer`delegate!("rdb";"batch";enlist "1")];
.ut.true["the loader says it writes as a delegate"; {said[r;"written as a delegate"] and said[r;"as delegate"]}];
.ut.match["the rows"; {t:rd[C1;`trade]; (count t; value exec sym from t; attr t`sym)}; (3; `A`B`B; `p)];
C2:TODAY-2; tplog C2; closeRec[C2;0];
.ut.match["a day closed complete=0 (the partial day of a missing log) may be repaired: exit 0, delegate=1"; {r:load1["trade.csv";`trade;C2;""]; (r`exit; (marker[C2;`trade])`delegate)}; (0; enlist "1")];
closeRec[C3;1];
.ut.match["staging left behind but the day has its record: exit 0"; {(load1["trade.csv";`trade;C3;""])`exit}; 0];
r:load1["trade.csv";`trade;H;""];
.ut.match["a historical date (no log, no staging, no record): exit 0, delegate=1"; {(r`exit; (marker[H;`trade])`delegate)}; (0; enlist "1")];
.ut.match["the loader's own table beside it is untouched and keeps delegate=0"; {(count rd[H;`ref]; (marker[H;`ref])`delegate)}; (2; enlist "0")];
.ut.true["every date that holds a table now holds both (stubs filled by the commit, not by .Q.chk)"; {all {all `trade`ref in key ` sv hdb,x} each (key hdb) where (string key hdb) like "[0-9]*"}];
.ut.true["a stub carries the .stub marker and no rows"; {(`.stub in key pdir[TODAY;`trade]) and 0=count rd[TODAY;`trade]}];
.ut.match["the root loads as an HDB with the builds and closure records in place"; {system"cd ",tmp,"/hdb"; r:@[{system"l ."; count select from trade}; ::; {`loadFailed}]; system"cd ",.ut.home; r}; 12];

.ut.feature "-mode append copies the live table into the build, then commits; -mode overwrite replaces";
m0:marker[H;`trade];
r:load1["trade2.csv";`trade;H;"-mode append"];
.ut.match["append: exit 0"; {r`exit}; 0];
.ut.true["the build started from a copy of the existing partition"; {said[r;"on a copy of the existing partition"]}];
.ut.match["the old rows and the new, sorted, p#"; {t:rd[H;`trade]; (count t; value exec sym from t; attr t`sym; exec price from t)}; (4; `A`B`B`C; `p; 2 1 3 4f)];
.ut.true["the marker was rewritten by the commit (still a delegate's)"; {m:marker[H;`trade]; (m[`delegate]~enlist "1") and not m[`at]~m0`at}];
.ut.match["append is the default mode"; {load1["trade2.csv";`trade;H;""]; count rd[H;`trade]}; 5];
.ut.match["append onto a stub starts from nothing (the stub is replaced)"; {r:load1["trade2.csv";`trade;TODAY-10;""]; load1["ref.csv";`ref;TODAY-10;""]; (count rd[TODAY-10;`trade]; `.stub in key pdir[TODAY-10;`trade]; count rd[TODAY-10;`ref]; `.stub in key pdir[TODAY-10;`ref])}; (1; 0b; 2; 0b)];
r:load1["trade.csv";`trade;H;"-mode overwrite"];
.ut.match["overwrite: exit 0 and exactly the file's rows"; {(r`exit; count rd[H;`trade])}; (0; 3)];
.ut.false["overwrite never clears the live partition first"; {said[r;"Clearing partition"]}];
.ut.match["no build is left behind by any of these"; {builds[]}; 0];

.ut.feature "a load that dies part-way leaves the live partition untouched";
L0:snap pdir[H;`trade];
r:load1["torn.csv";`trade;H;"-mode overwrite -chunkSize 16"];
.ut.match["the loader exits 1 on the torn line"; {r`exit}; 1];
.ut.true["after it had saved rows into its build"; {said[r;"Saved "] and said[r;"torn read"]}];
.ut.true["the live partition is byte-identical (an overwrite that failed replaced nothing)"; {L0~snap pdir[H;`trade]}];
r:load1["torn.csv";`trade;H;"-mode append -chunkSize 16"];
.ut.true["the same for an append that failed"; {(1=r`exit) and L0~snap pdir[H;`trade]}];
.ut.match["a first load of a date that failed leaves no table at the live path"; {r:load1["torn.csv";`trade;H-1;"-chunkSize 16"]; (r`exit; key pdir[H-1;`trade])}; (1; ())];
.ut.match["each loader swept its dead predecessor's build at start; the last failed load's build is still under stage$, out of every reader's sight"; {builds[]}; 1];
.ut.match["...the root still loads and the table reads as before"; {system"cd ",tmp,"/hdb"; r:@[{system"l ."; count select from trade where date=2019.06.03}; ::; {`loadFailed}]; system"cd ",.ut.home; r}; 3];
.ut.match["the next writer's sweep removes it: its process is gone"; {system"l ",.ut.home,"/core/utils/part.q"; n:.part.sweep[hdb; .part.staleMin]; (n; builds[])}; 1 0];
.ut.true["and the live partition is still byte-identical"; {L0~snap pdir[H;`trade]}];

.ut.feature "a claim takes the loader's table away (start-up and write-time refusal)";
ext:tmp,"/ext/claim-ref.q";
B0:builds[];                   / whatever the sweep above left: the cases below must add nothing
r:run["-file ",tmp,"/ref.csv -table ref -date ",string TODAY; ext];
.ut.match["with another role claiming ref, the loader is refused on the current day: exit 3"; {r`exit}; 3];
.ut.true["naming the new owner"; {said[r;"owned by ingest (the date is open)"]}];
.ut.match["the earlier rows are untouched"; {count rd[TODAY;`ref]}; 2];
L1:snap pdir[H;`ref];
r:run["-file ",tmp,"/ref.csv -table ref -date ",string[H]," -mode overwrite"; ext];
.ut.match["on a closed date it would be a delegate, but the directory on disk was written for batch: refused at the commit, exit 3"; {r`exit}; 3];
.ut.true["saying whose directory it is"; {said[r;"was written for role batch, not the table's owner ingest"]}];
.ut.true["the directory is byte-identical and no build remains"; {(L1~snap pdir[H;`ref]) and B0=builds[]}];
.ut.match["a date with no such directory is written as ingest's delegate"; {r:run["-file ",tmp,"/ref.csv -table ref -date ",string H-5; ext]; (r`exit; `role`writer`delegate#marker[H-5;`ref])}; (0; `role`writer`delegate!("ingest";"batch";enlist "1"))];
(hsym `$tmp,"/ext/claim-two.q") 0: (".catalog.claim[`ingest; `ref; `ut];"; ".catalog.claim[`other; `ref; `ut2];");
r:run["-file ",tmp,"/ref.csv -table ref -date ",string H-6; tmp,"/ext/claim-two.q"];
.ut.match["two roles claiming one table stops the loader at start-up (catalog validation): exit 1"; {r`exit}; 1];
.ut.true["naming both claimants"; {said[r;"table ref has two owners: ingest (from ut) and other (from ut2)"]}];
.ut.match["nothing was written"; {key ` sv hdb,`$string H-6}; ()];

.ut.feature "the source";
src:read0 hsym `$.ut.home,"/components/batch-ingest/src/batch.q";
code:src where not (trim each src) like "//*";
// literal substring test (ss treats [ ] ? * as pattern characters)
lit:{[sub;l] n:count sub; $[n>count l; 0b; any sub~/:l (til 1+count[l]-n)+\:til n]};
has:{[sub] any lit[sub] each code};
.ut.false["no .Q.chk call"; {has ".Q.chk"}];
.ut.false["no rm -rf of a partition"; {has "rm -rf"}];
.ut.false["no in-place .hdbw.append / .hdbw.clearPartition"; {has[".hdbw.append["] or has ".hdbw.clearPartition"}];
.ut.true["it states its writer role and checks ownership before the load"; {has[".part.setRole`batch"] and has ".hdbw.check[HDB_DIR;DATE]"}];
.ut.true["(self-check of the literal search)"; {lit["a[b";"xa[b]"] and not lit["a[c";"xa[b]"]}];
