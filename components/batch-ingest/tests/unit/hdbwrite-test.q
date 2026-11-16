// components/batch-ingest/tests/unit/hdbwrite-test.q — utils/hdbwrite.q, the shared splay-write
// primitives every partition writer uses (batch loader, enrich loader, document ingest, the
// intraday EOD merge): path helpers, append (.Q.en + upsert), finalise (.d, sym sort, `p#),
// savePart and clearPartition, against a scratch HDB root. No stack, no main.q.
// Run through: q tests/unit/run-unit.q -suite hdbwrite -q
system"l ",.ut.home,"/components/batch-ingest/utils/hdbwrite.q";
tmp:.ut.tmpdir[];
hdb:hsym `$tmp,"/hdb"; system"mkdir -p ",tmp,"/hdb";
d:2026.01.05;
rd:{[t] sym::get ` sv hdb,`sym; get .hdbw.splayPath[hdb;d;t]};     / read a splay back with the sym domain

.ut.feature "paths";
.ut.match["partDir"; {.hdbw.partDir[hdb;d;`trade]}; hsym `$tmp,"/hdb/2026.01.05/trade"];
.ut.match["splayPath has the trailing slash"; {.hdbw.splayPath[hdb;d;`trade]}; hsym `$tmp,"/hdb/2026.01.05/trade/"];
.ut.type["both are symbols"; {.hdbw.partDir[hdb;d;`trade]}; -11h];

.ut.feature ".hdbw.append";
r1:([] time:0D09:00 0D09:01 0D09:02; sym:`B`A`B; price:1 2 3f);
.ut.match["returns the row count"; {.hdbw.append[hdb;d;`trade;r1]}; 3];
.ut.true["the partition directory exists with one file per column"; {all `time`sym`price in key .hdbw.partDir[hdb;d;`trade]}];
.ut.true["the sym file is created at the HDB root"; {not ()~key ` sv hdb,`sym}];
.ut.match["rows are readable, in insert order, syms enumerated against the HDB sym file"; {t:rd `trade; (count t; type exec sym from t; value exec sym from t)}; (3; 20h; `B`A`B)];
.ut.match["a second append accumulates"; {.hdbw.append[hdb;d;`trade;([] time:enlist 0D09:03; sym:enlist `C; price:enlist 4f)]; count rd `trade}; 4];
.ut.match["new syms extend the sym file"; {`C in get ` sv hdb,`sym}; 1b];
.ut.match["columns are aligned by name, not position"; {.hdbw.append[hdb;d;`trade;([] price:enlist 5f; sym:enlist `A; time:enlist 0D09:04)]; r:last rd `trade; (r`time; value r`sym; r`price)}; (0D09:04;`A;5f)];

.ut.feature ".hdbw.finalise";
.ut.match["writes .d in the given column order"; {.hdbw.finalise[hdb;d;`trade;`time`sym`price]; get ` sv .hdbw.partDir[hdb;d;`trade],`.d}; `time`sym`price];
.ut.match["sorts by sym"; {value exec sym from rd `trade}; `A`A`B`B`C];
.ut.match["and applies the parted attribute"; {attr exec sym from rd `trade}; `p];
.ut.match["other columns move with their rows"; {exec price from rd `trade}; 2 5 1 3 4f];
.ut.match["finalise on a missing partition is a no-op"; {.hdbw.finalise[hdb;d;`nosuch;`a`b]}; ()];

.ut.feature ".hdbw.savePart (append + finalise + .Q.chk)";
q1:([] time:0D09:00 0D09:01; sym:`Z`Y; bid:1 2f);
.ut.match["writes a finished partition in one call"; {.hdbw.savePart[hdb;d;`quote;q1;`time`sym`bid]; t:rd `quote; (value exec sym from t; attr t`sym; get ` sv .hdbw.partDir[hdb;d;`quote],`.d)}; (`Y`Z; `p; `time`sym`bid)];
.ut.match["a second date partition"; {.hdbw.savePart[hdb;2026.01.06;`quote;q1;`time`sym`bid]; asc key hdb}; `s#`$("2026.01.05";"2026.01.06";"sym")];
.ut.true[".Q.chk finds nothing left to fill (savePart's own .Q.chk already filled trade into 2026.01.06)"; {all 0=count each .Q.chk hdb}];
.ut.match["(the filled-in empty trade partition for 2026.01.06 exists)"; {count get hsym `$tmp,"/hdb/2026.01.06/trade/"}; 0];

.ut.feature ".hdbw.clearPartition";
.ut.match["removes the partition directory"; {.hdbw.clearPartition[hdb;d;`quote]; ()~key .hdbw.partDir[hdb;d;`quote]}; 1b];
.ut.match["leaves the other tables of the date"; {count rd `trade}; 5];
.ut.match["a missing partition is a no-op"; {.hdbw.clearPartition[hdb;d;`quote]}; ()];
.ut.match["append after clear starts fresh"; {.hdbw.append[hdb;d;`quote;q1]; count rd `quote}; 2];
