// components/batch-ingest/tests/unit/hdbwrite-test.q — utils/hdbwrite.q, the shared splay-write
// primitives every component partition writer uses (batch loader, enrich loader, document
// ingest), against a scratch HDB root with the REAL core/utils/part.q: path helpers; the
// ownership guard (.hdbw.check) as an allow / refuse matrix over role, table and date, with the
// delegate rule decided by fixture closure records, TP logs and intraday staging; the in-place
// primitives (owner only, onto a real table); the build-aside path (.hdbw.open / .put / .commit
// / .abort / .write) with its markers and its "live partition untouched until the commit"
// property; and .hdbw.savePart choosing between the two. No stack, no main.q: the catalog's
// ownership is stubbed here (core/utils/catalog.q's own resolution is tests/unit/catalog-test.q).
// Run through: q tests/unit/run-unit.q -suite hdbwrite -q
LOGS:(); .log.info:{[x] LOGS::LOGS,enlist x}; .log.warn:.log.info; .log.error:.log.info; .log.debug:{[x]};
// The catalog as .part.check and .part.end read it: trade and quote are persisted (owned by the
// end-of-day saver, here the core RDB), ref is the batch role's own, doc belongs to ingest.
OWNERS:`trade`quote`ref`doc!`rdb`rdb`batch`ingest;
.catalog.partitioned:key OWNERS;
.catalog.owner:{[t] $[t in key OWNERS; OWNERS t; `]};
.catalog.owned:{[r] where OWNERS=r};
.catalog.persisted:{[] `trade`quote};
system"l ",.ut.home,"/components/batch-ingest/utils/hdbwrite.q";
tmp:.ut.tmpdir[];
hdb:hsym `$tmp,"/hdb"; system"mkdir -p ",tmp,"/hdb ",tmp,"/tplogs ",tmp,"/idb/stage";
// A fixed calendar and the stack directories .part.isOpen reads
TODAY:2026.03.10; .part.i.today:{[] TODAY};
setenv[`TPLOG_DIR; tmp,"/tplogs"]; setenv[`TPLOG_NAME; "tplog"]; setenv[`IDB_DIR; tmp,"/idb"];
d:2026.01.05;                                                           / a historical date: no log, no staging
rd:{[dt;t] sym::get ` sv hdb,`sym; get .hdbw.splayPath[hdb;dt;t]};      / read a splay back with the sym domain
pdir:{[dt;t] .hdbw.partDir[hdb;dt;t]};
files:{[dt;t] asc (),key pdir[dt;t]};
snap:{[p] fs:asc (),key p; fs!{[p;f] read1 ` sv p,f}[p] each fs};       / every file of a table dir, as bytes
marker:{[dt;t] .part.owner[hdb;dt;t]};
builds:{[] count (),@[key; ` sv hdb,.part.wip; {()}]};                  / build directories left under stage$
// Fixture closure records in the spec's on-disk format (<root>/closed$/<date>, key=value lines)
closeRec:{[dt;complete]
    system"mkdir -p '",tmp,"/hdb/closed$'";
    (hsym `$tmp,"/hdb/closed$/",string dt) 0: ("date=",string dt; "complete=",string complete; "reason=",$[complete=1; ""; "missing-log"]; "by=wdb"; "proc=WDB"; "epoch=7"; "msgs=10"; "rows=trade:3"; "skipped="; "at=2026.03.10D00:00:07.000000000");};
tplog:{[dt] (hsym `$tmp,"/tplogs/tplog",string dt) 0: enlist "log";};
staging:{[dt] system"mkdir -p ",tmp,"/idb/stage/",string dt;};
as:{[role;f] .part.setRole role; r:@[f; ::; {'x}]; r};
chk:{[role;dt;t] .part.setRole role; .hdbw.check[hdb;dt;t]};
r1:([] time:0D09:00 0D09:01 0D09:02; sym:`B`A`B; price:1 2 3f);
r2:([] time:enlist 0D09:03; sym:enlist `C; price:enlist 4f);
q1:([] time:0D09:00 0D09:01; sym:`Z`Y; bid:1 2f);

.ut.feature "paths";
.ut.match["partDir"; {.hdbw.partDir[hdb;d;`trade]}; hsym `$tmp,"/hdb/2026.01.05/trade"];
.ut.match["splayPath has the trailing slash"; {.hdbw.splayPath[hdb;d;`trade]}; hsym `$tmp,"/hdb/2026.01.05/trade/"];
.ut.type["both are symbols"; {.hdbw.partDir[hdb;d;`trade]}; -11h];

.ut.feature "guard: a process must state its writer role";
.ut.err["no role set: refused, saying so"; {.part.setRole `; .hdbw.check[hdb;d;`ref]}; "ownership: a process with no writer role*may not write ref for 2026.01.05*"];
.ut.err["a table with no owner in the catalog is refused for every role"; {chk[`batch;d;`nosuch]}; "ownership: batch may not write nosuch for 2026.01.05: the table has no owner in the catalog"];

.ut.feature "guard: the owner writes any date";
.ut.match["batch on its own table: a historical date, today, a future date"; {chk[`batch;;`ref] each (d;TODAY;TODAY+1)}; `owner`owner`owner];
.ut.match["rdb on a persisted table"; {chk[`rdb;;`trade] each (d;TODAY)}; `owner`owner];
.ut.match["ingest on its table, today"; {chk[`ingest;TODAY;`doc]}; `owner];

.ut.feature "guard: a role that is neither the owner nor batch is always refused";
.ut.err["ingest on a persisted table, closed historical date"; {chk[`ingest;d;`trade]}; "ownership: ingest may not write trade for 2026.01.05: owned by rdb"];
.ut.err["rdb on the batch role's table"; {chk[`rdb;d;`ref]}; "ownership: rdb may not write ref for 2026.01.05: owned by batch"];
.ut.err["rdb on ingest's table, today"; {chk[`rdb;TODAY;`doc]}; "ownership: rdb may not write doc for 2026.03.10: owned by ingest"];
.ut.err["a role that owns nothing (wdb here)"; {chk[`wdb;d;`trade]}; "ownership: wdb may not write trade for 2026.01.05: owned by rdb"];

.ut.feature "guard: the batch delegate rule (closed dates only)";
.ut.match["a historical date the stack never saw (no log, no staging, no record): delegate"; {chk[`batch;d;`trade]}; `delegate];
.ut.match["the same for another role's non-persisted table"; {chk[`batch;d;`doc]}; `delegate];
.ut.err["never the current day"; {chk[`batch;TODAY;`trade]}; "ownership: batch may not write trade for 2026.03.10: owned by rdb (the date is open)"];
.ut.err["never a future day"; {chk[`batch;TODAY+1;`trade]}; "ownership: batch may not write trade for 2026.03.11: owned by rdb (the date is open)"];
.ut.err["never the current day, even with a closure record for it"; {closeRec[TODAY;1]; r:@[chk[`batch;TODAY]; `trade; {x}]; hdel hsym `$tmp,"/hdb/closed$/",string TODAY; 'r}; "*(the date is open)"];
C1:2026.03.09; tplog C1;                                                / the closing day: its TP log exists, the saver has not finished
.ut.err["the closing day (TP log present, no closure record) is refused"; {chk[`batch;C1;`trade]}; "ownership: batch may not write trade for 2026.03.09: owned by rdb (the date is open)"];
.ut.err["...for another role's non-persisted table too"; {chk[`batch;C1;`doc]}; "*owned by ingest (the date is open)"];
.ut.match["...while the batch role's own table is still writable that day"; {chk[`batch;C1;`ref]}; `owner];
.ut.match["once the saver wrote its closure record (complete=1): delegate"; {closeRec[C1;1]; chk[`batch;C1;`trade]}; `delegate];
C2:2026.03.08; tplog C2; closeRec[C2;0];
.ut.match["a day closed complete=0 (partial: D5) is closed, so the loader may repair it"; {chk[`batch;C2;`trade]}; `delegate];
C3:2026.03.07; staging C3;
.ut.err["intraday staging present and no closure record: refused"; {chk[`batch;C3;`trade]}; "*owned by rdb (the date is open)"];
.ut.match["staging left behind but the day has its record: delegate"; {closeRec[C3;1]; chk[`batch;C3;`trade]}; `delegate];
.ut.match["without the stack environment only the calendar and the record decide: a logged, unclosed day reads as closed"; {setenv[`TPLOG_DIR;""]; setenv[`IDB_DIR;""]; tplog 2026.03.06; r:chk[`batch;2026.03.06;`trade]; setenv[`TPLOG_DIR; tmp,"/tplogs"]; setenv[`IDB_DIR; tmp,"/idb"]; r}; `delegate];
.ut.err["...and with it the same day is refused"; {chk[`batch;2026.03.06;`trade]}; "*(the date is open)"];
.ut.match["the guard reads; it creates nothing under the root"; {asc key hdb}; `s#enlist `$"closed$"];

.ut.feature ".hdbw.savePart as the owner: the first write of a date is built aside and renamed in";
.part.setRole `batch;
.ut.match["returns the row count"; {.hdbw.savePart[hdb;d;`ref;r1;`time`sym`price]}; 3];
.ut.match["a finished table: sorted by sym, p# on sym, .d in the given order"; {t:rd[d;`ref]; (value exec sym from t; attr t`sym; get ` sv pdir[d;`ref],`.d; exec price from t)}; (`A`B`B; `p; `time`sym`price; 2 1 3f)];
.ut.true["the sym file is created at the HDB root"; {not ()~key ` sv hdb,`sym}];
.ut.match["the .owner marker names the owner, the writer and delegate=0, complete=1"; {`role`writer`delegate`complete#marker[d;`ref]}; `role`writer`delegate`complete!("batch";"batch";enlist "0";enlist "1")];
.ut.false["it is not a stub"; {.part.isStub[hdb;d;`ref]}];
.ut.match["no build is left behind"; {builds[]}; 0];
.ut.match["the root holds the date, the sym file and the two $-suffixed directories q's loaders skip"; {asc key hdb}; asc `$("2026.01.05";"sym";"stage$";"closed$")];
.ut.true["the root still loads as an HDB (stage$ and closed$ are skipped)"; {system"cd ",tmp,"/hdb"; r:@[{system"l ."; 1b}; ::; {0b}]; system"cd ",.ut.home; r}];

.ut.feature ".hdbw.savePart as the owner: later writes append in place";
T0:snap pdir[d;`ref];
.ut.match["a second savePart accumulates"; {.hdbw.savePart[hdb;d;`ref;r2;`time`sym`price]; count rd[d;`ref]}; 4];
.ut.match["still sorted and parted, new syms in the sym file"; {t:rd[d;`ref]; (value exec sym from t; attr t`sym; `C in get ` sv hdb,`sym)}; (`A`B`B`C; `p; 1b)];
.ut.match["the marker written by the first commit is kept"; {(marker[d;`ref])`role}; "batch"];
.ut.match["columns are aligned by name, not position"; {.hdbw.savePart[hdb;d;`ref;([] price:enlist 5f; sym:enlist `A; time:enlist 0D09:04);`time`sym`price]; t:rd[d;`ref]; exec price from t where sym=`A}; 2 5f];
.ut.match["no build was made for an in-place append"; {builds[]}; 0];

.ut.feature ".hdbw.savePart over a stub: replaced by rename, never appended into";
T1:snap pdir[d;`ref];
.ut.match["ingest writes its table for a second date"; {.part.setRole `ingest; r:.hdbw.savePart[hdb;2026.01.06;`doc;q1;`time`sym`bid]; .part.setRole `batch; r}; 2];
.ut.true["ref was stubbed into 2026.01.06 by that commit, doc into 2026.01.05"; {.part.isStub[hdb;2026.01.06;`ref] and .part.isStub[hdb;2026.01.05;`doc]}];
.ut.match["the stubs are empty tables"; {(count rd[2026.01.06;`ref]; count rd[2026.01.05;`doc])}; 0 0];
.ut.match["savePart onto the stub writes the rows"; {.hdbw.savePart[hdb;2026.01.06;`ref;r1;`time`sym`price]; count rd[2026.01.06;`ref]}; 3];
.ut.false["the stub marker is gone: the directory was replaced, not written into"; {.part.isStub[hdb;2026.01.06;`ref]}];
.ut.match["and it carries the owner's marker"; {(marker[2026.01.06;`ref])`writer}; "batch"];
.ut.true["the other date's table was not touched: byte-identical"; {(snap pdir[d;`ref])~T1}];
.ut.match["no build is left behind"; {builds[]}; 0];

.ut.feature ".hdbw.savePart refused: nothing is written";
.ut.err["ingest on the batch role's table"; {as[`ingest; {.hdbw.savePart[hdb;2026.01.07;`ref;r1;`time`sym`price]}]}; "ownership: ingest may not write ref for 2026.01.07: owned by batch"];
.ut.err["batch on a persisted table for the current day"; {as[`batch; {.hdbw.savePart[hdb;TODAY;`trade;r1;`time`sym`price]}]}; "ownership: batch may not write trade for 2026.03.10: owned by rdb (the date is open)"];
.ut.err["batch on ingest's table for the closing day"; {as[`batch; {.hdbw.savePart[hdb;2026.03.06;`doc;q1;`time`sym`bid]}]}; "*owned by ingest (the date is open)"];
.ut.match["no partition and no build exists for any refused write"; {(key pdir[2026.01.07;`ref]; key ` sv hdb,`$string TODAY; key ` sv hdb,`$"2026.03.06"; builds[])}; (();();();0)];

.ut.feature ".hdbw.savePart as a delegate (batch, a closed date of another role's table)";
.part.setRole `batch;
.ut.match["the first write of a historical date"; {.hdbw.savePart[hdb;d;`trade;r1;`time`sym`price]}; 3];
.ut.match["the marker records the owner, the writer and delegate=1"; {`role`writer`delegate#marker[d;`trade]}; `role`writer`delegate!("rdb";"batch";enlist "1")];
.ut.match["a second delegate write is built aside on a copy and committed: the rows accumulate"; {.hdbw.savePart[hdb;d;`trade;r2;`time`sym`price]; t:rd[d;`trade]; (count t; value exec sym from t; attr t`sym)}; (4; `A`B`B`C; `p)];
.ut.match["still a delegate's directory"; {(marker[d;`trade])`delegate}; enlist "1"];
.ut.match["a closed day (record complete=1, its TP log still there)"; {.hdbw.savePart[hdb;C1;`trade;r1;`time`sym`price]; (count rd[C1;`trade]; (marker[C1;`trade])`delegate)}; (3; enlist "1")];
.ut.match["no build is left behind"; {builds[]}; 0];

.ut.feature ".hdbw.append / .hdbw.finalise (in place: the owner, onto a real table)";
.ut.match["the owner appends to its existing table; returns the row count"; {.hdbw.append[hdb;d;`ref;r2]}; 1];
.ut.match["finalise re-sorts and re-applies p#"; {.hdbw.finalise[hdb;d;`ref;`time`sym`price]; t:rd[d;`ref]; (count t; attr t`sym; value exec sym from t)}; (6; `p; `A`A`B`B`C`C)];
.ut.match["finalise on a missing partition is a no-op"; {.hdbw.finalise[hdb;d;`nosuch;`a`b]}; ()];
.ut.err["no table there: refused (a first write is never made in place)"; {.hdbw.append[hdb;2026.01.09;`ref;r1]}; "hdbw.append: no table at *2026.01.09/ref to append to*"];
.ut.match["...and no directory was created at the live path"; {key pdir[2026.01.09;`ref]}; ()];
.ut.err["a stub there: refused"; {.hdbw.append[hdb;2026.01.05;`doc;q1]}; "ownership: *"];
.ut.err["(as its owner) a stub is still not appended into"; {as[`ingest; {.hdbw.append[hdb;2026.01.05;`doc;q1]}]}; "hdbw.append: no table at *2026.01.05/doc to append to (missing, or a stub)*"];
.ut.true["the stub is still a stub with no rows"; {.part.isStub[hdb;2026.01.05;`doc] and 0=count rd[2026.01.05;`doc]}];
// r3 review N1: q cuts a signal at about 250 characters; under a root deeper than that the reason must still arrive
.ut.match["under a root deeper than a signal is long the refusal still names the date, the table and the remedy"; {
    deep:tmp,"/deep/",("/" sv 3#enlist 80#"a-very-long-directory-name-"),"/hdb"; system"mkdir -p ",deep;
    DEEPH::hsym `$deep;
    r:@[{as[`batch; {.hdbw.append[DEEPH;2026.01.09;`ref;r1]}]}; ::; {x}]; system"rm -rf ",tmp,"/deep";
    (250<count deep; r like "hdbw.append: no table at 2026.01.09/ref to append to (missing, or a stub): the first write goes through .hdbw.savePart or .hdbw.write (root *")}; 11b];
.ut.err["a delegate never appends in place"; {as[`batch; {.hdbw.append[hdb;d;`trade;r2]}]}; "ownership: in-place append to trade for 2026.01.05 is the owner's only (this process is a delegate)*"];
.ut.err["a role with no claim is refused by the guard"; {as[`ingest; {.hdbw.append[hdb;d;`ref;r2]}]}; "ownership: ingest may not write ref*"];
.ut.match["the refused appends changed nothing"; {(count rd[d;`ref]; count rd[d;`trade])}; 6 4];
.part.setRole `batch;

.ut.feature "build aside: .hdbw.open / .put / .commit";
D2:2026.01.12;
.hdbw.write[hdb;D2;`ref;r1;`time`sym`price;`overwrite];
L0:snap pdir[D2;`ref];
b:.hdbw.open[hdb;D2;`ref;`overwrite];
.ut.match["open returns the build: where it writes, and as what"; {(b`kind; b`mode; b`table; b`date)}; (`owner;`overwrite;`ref;D2)];
.ut.true["the build sits under <root>/stage$/<op>/<date>/<table>"; {p:1_string b`dir; (p like "*/2026.01.12/ref") and 0<count ss[p;"/hdb/stage$/"]}];
.ut.match["put returns the rows written, repeatedly (chunks)"; {(.hdbw.put[b;r2]; .hdbw.put[b;r2])}; 1 1];
.ut.true["the live partition is byte-identical while the build is being written"; {L0~snap pdir[D2;`ref]}];
.ut.match["commit publishes the build"; {.hdbw.commit[b;`time`sym`price]}; `committed`skipped!(enlist `ref; `symbol$())];
.ut.match["overwrite: the live table is now exactly the build's rows"; {t:rd[D2;`ref]; (count t; value exec sym from t; attr t`sym)}; (2; `C`C; `p)];
.ut.match["the build is gone"; {builds[]}; 0];
b:.hdbw.open[hdb;D2;`ref;`append];
.ut.true["append: the build starts as a copy of the live table"; {(count get ` sv (b`dir),`)=2}];
.ut.match["append: the commit carries the old rows and the new"; {.hdbw.put[b;r1]; .hdbw.commit[b;`time`sym`price]; t:rd[D2;`ref]; (count t; value exec sym from t; attr t`sym)}; (5; `A`B`B`C`C; `p)];
.ut.match["append onto a stub starts empty (the stub's marker is not carried over)"; {b:.hdbw.open[hdb;2026.01.06;`trade;`append]; r:key b`dir; .hdbw.abort b; r}; ()];
.ut.match["append onto nothing starts empty"; {b:.hdbw.open[hdb;2026.01.13;`ref;`append]; r:key b`dir; .hdbw.abort b; r}; ()];
.ut.match["a build that never received a row publishes nothing and creates no date"; {b:.hdbw.open[hdb;2026.01.13;`ref;`overwrite]; r:.hdbw.commit[b;`time`sym`price]; (r; key ` sv hdb,`$"2026.01.13"; builds[])}; (`committed`skipped!(`symbol$();`symbol$()); (); 0)];
.ut.err["an unknown mode is refused before anything is made"; {.hdbw.open[hdb;D2;`ref;`replace]}; "hdbw.open: mode must be append or overwrite"];
.ut.err["open is refused by the guard before a build exists"; {.hdbw.open[hdb;TODAY;`trade;`overwrite]}; "*(the date is open)"];
.ut.match["...no build was made"; {builds[]}; 0];

.ut.feature "build aside: a load that stops part-way leaves the live partition untouched";
L1:snap pdir[D2;`ref];
b:.hdbw.open[hdb;D2;`ref;`overwrite]; .hdbw.put[b;r1];
.ut.match["abort removes the build"; {.hdbw.abort b; builds[]}; 0];
.ut.true["the live partition is byte-identical after an aborted overwrite"; {L1~snap pdir[D2;`ref]}];
b:.hdbw.open[hdb;D2;`ref;`append]; .hdbw.put[b;r1];
.ut.true["a killed load (the build simply abandoned): live partition byte-identical"; {L1~snap pdir[D2;`ref]}];
.ut.match["the abandoned build is not visible to an HDB load of the root"; {system"cd ",tmp,"/hdb"; r:@[{system"l ."; count select from ref where date=2026.01.12}; ::; {`loadFailed}]; system"cd ",.ut.home; r}; 5];
.hdbw.abort b;
.ut.match["abort is safe to repeat and never signals"; {.hdbw.abort b; .hdbw.abort b; builds[]}; 0];
.ut.err["write: a put that fails (rows that do not fit the copied table) signals"; {.hdbw.write[hdb;D2;`ref;([] a:1 2);`a;`append]}; "*"];
.ut.true["...the live partition is unchanged and the build removed"; {(L1~snap pdir[D2;`ref]) and 0=builds[]}];

.ut.feature "build aside: the marker on disk is checked at the commit";
// a directory written for another role (as if the catalog had named ingest the owner of ref
// when it was written): the batch role owns ref now, but must not replace that directory
(` sv pdir[D2;`ref],`.owner) 0: ("role=ingest";"writer=ingest";"proc=INGEST";"delegate=0";"complete=1";"at=2026.01.12D00:00:00.000000000");
L2:snap pdir[D2;`ref];
.ut.err["a commit over a directory written for another role is refused"; {.hdbw.write[hdb;D2;`ref;r1;`time`sym`price;`overwrite]}; "ownership: *2026.01.12/ref was written for role ingest, not the table's owner batch; not replaced"];
.ut.true["the directory is exactly as it was, and the build is gone"; {(L2~snap pdir[D2;`ref]) and 0=builds[]}];
.ut.err["savePart's in-place path is not a way round it for a non-owner"; {as[`ingest; {.hdbw.savePart[hdb;D2;`ref;r1;`time`sym`price]}]}; "ownership: ingest may not write ref*"];
.part.setRole `batch;

.ut.feature "the owner's rows the commit skipped are reported as not committed, never as written";
// r2 review S2-4. .part.end leaves a batch delegate's directory alone when the committer is the
// table's owner and lists the table under `skipped. .hdbw.write used to drop that list and
// return the row count it had put into the build, so the caller logged rows as written.
DS:2026.01.14; closeRec[DS;1];
as[`batch; {.hdbw.write[hdb;DS;`trade;r1;`time`sym`price;`overwrite]}];           / the delegate's correction of a closed date
L3:snap pdir[DS;`trade]; LOGS:();
.ut.match["(the fixture: a delegate's directory of a table rdb owns)"; {`role`writer`delegate#marker[DS;`trade]}; `role`writer`delegate!("rdb";"batch";enlist "1")];
.ut.err["the owner's .hdbw.write over it (overwrite): a signal saying the rows were NOT committed, not a row count"; {as[`rdb; {.hdbw.write[hdb;DS;`trade;r2;`time`sym`price;`overwrite]}]}; "hdbw.write: 1 row(s) of trade for 2026.01.14 NOT committed: 2026.01.14/trade was written by a batch delegate*"];
.ut.true["... the delegate's directory is byte-identical, the build is gone"; {(L3~snap pdir[DS;`trade]) and 0=builds[]}];
.ut.true["... and it is logged as an error"; {any {$[10h=type x; x like "hdbw.write: 1 row(s) of trade for 2026.01.14 NOT committed*"; 0b]} each LOGS}];
.ut.err["append mode (the delegate's rows copied into the build, the owner's added): skipped the same way, signalled"; {as[`rdb; {.hdbw.write[hdb;DS;`trade;r2;`time`sym`price;`append]}]}; "hdbw.write: 1 row(s) of trade for 2026.01.14 NOT committed*"];
.ut.true["... still byte-identical"; {(L3~snap pdir[DS;`trade]) and 0=builds[]}];
.ut.match[".hdbw.commit itself returns the skipped list (what batch.q reads)"; {as[`rdb; {b:.hdbw.open[hdb;DS;`trade;`overwrite]; .hdbw.put[b;r2]; .hdbw.commit[b;`time`sym`price]}]}; `committed`skipped!(`symbol$(); enlist `trade)];
.ut.match["a table that was committed still returns its row count (the delegate's own second correction)"; {as[`batch; {.hdbw.write[hdb;DS;`trade;r2;`time`sym`price;`overwrite]}]}; 1];
.ut.match[".hdbw.abort leaves a build that .part.end kept (.keep: it holds the only copy of a table) and removes any other"; {
    as[`batch; {b1:.hdbw.open[hdb;DS;`ref;`overwrite]; b2:.hdbw.open[hdb;DS;`ref;`overwrite];
        .part.i.keep[.part.i.opDir b1`staged; `table`reason!("ref";"test")];
        .hdbw.abort b1; .hdbw.abort b2; r:(builds[]; not ()~key b1`staged; ()~key b2`staged);
        .part.i.keptOps:`symbol$(); hdel ` sv (.part.i.opDir b1`staged),`.keep; .hdbw.abort b1; r,builds[]}]}; (1; 1b; 1b; 0)];
.part.setRole `batch;

.ut.feature ".hdbw.fill (empty table where missing, never in place)";
.ut.match["nothing to fill: an empty (part; tab) table"; {r:.hdbw.fill hdb; (count r; cols r)}; (0; `part`tab)];
.ut.match["an existing table is never replaced by a stub: a half-written one keeps exactly its files"; {(` sv pdir[2026.01.20;`quote],`time) set 1#0D09:00; r:.hdbw.fill hdb; (`quote in r`tab; key pdir[2026.01.20;`quote])}; (0b; `s#enlist `time)];
system"rm -rf ",tmp,"/hdb/2026.01.20";

.ut.feature ".hdbw.savePart does not report a committed in-place write as failed";
LOGS:(); PF:.part.fill;
.ut.match["a fill that signals after the rows are on disk is not signalled to the caller"; {.part.fill:{[r;t] '"boom"}; r:@[{.hdbw.savePart[hdb;d;`ref;r2;`time`sym`price]; `ok}; ::; {`signalled}]; .part.fill:PF; (r; count rd[d;`ref])}; (`ok; 7)];
.ut.true["it is logged as an error that says the rows were written"; {any {$[10h=type x; x like "hdbw.savePart: rows written, but the partition fill failed*boom"; 0b]} each LOGS}];
.part.fill:PF;

.ut.feature "removed";
.ut.false[".hdbw.clearPartition is gone: nothing removes a live partition (an overwrite replaces it by rename)"; {`clearPartition in key `.hdbw}];
.ut.true["the source has no rm of a live path and no .Q.chk"; {s:read0 hsym `$.ut.home,"/components/batch-ingest/utils/hdbwrite.q"; c:s where not (trim each s) like "//*"; not any {(0<count ss[x;".Q.chk"]) or 0<count ss[x;"clearPartition"]} each c}];
