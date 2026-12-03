// tests/unit/rdb-partition-fill-test.q — core/src/rdb.q .rdb.fillPartitions (the catalog-aware
// .Q.chk every EOD path runs before the HDBs reload) and .rdb.i.eodTables (the empty-table skip
// it completes). A scratch HDB root gets partitions from three different "writers" — a realtime
// EOD, a one-table batch load, a document-ingest date — plus a stray non-catalog table dir and
// a non-partition directory at the root; after the fill the root is mounted with \l and every
// partitioned table is queryable across every date (the B1 error was
// "./<date>/<table>. OS reports: No such file"). Pure functions through .ut.loadDefs; the
// logger is stubbed to record. Stubs are made by core/utils/part.q (build aside, rename; its own
// suites are part-test.q and part-race-test.q); here: the fill never touches an existing table
// dir, and the in-place EOD save (.rdb.i.hdpf: since core 1.5 the path of a segmented root only;
// every other root saves through .rdb.i.save, covered by rdb-eod-test.q) makes an empty table's
// partition as a stub, so a partition another writer created after .rdb.i.eodTables looked is not
// truncated. Stub builds sit under <root>/stage$ and each stub carries a .stub marker.
// Run through: q tests/unit/run-unit.q -suite partition-fill -q
tmp:.ut.tmpdir[];
hdb:tmp,"/hdb"; root:hsym `$hdb;
system"mkdir -p ",hdb;
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x}; .log.error:{[x] LOGS,:enlist x}; .log.debug:{[x] LOGS,:enlist x};
msg:{[x] $[10h=type x; x; 0h=type x; first x; ""]};
logged:{[pat] any .ut.like[;pat] each msg each LOGS};        / .ut.like: `like` rejects a*b*c
system"l ",.ut.home,"/core/utils/part.q";                       / the stub primitives rdb.q loads
.ut.loadDefs["core/src/rdb.q"; `.rdb.fillPartitions`.rdb.i.partExists`.rdb.i.eodTables`.rdb.i.eodStub`.rdb.i.hdpf];
.catalog.partitioned:`energy`weather`heat`content;
.catalog.persisted:{[] `energy`weather`heat};
.rdb.hdbDir:hdb;
energy:([] time:`timespan$(); sym:`symbol$(); kwh:`float$());
weather:([] time:`timespan$(); sym:`symbol$(); temp:`float$());
heat:([] time:`timespan$(); sym:`symbol$(); idx:`float$());
content:([] time:`timespan$(); sym:`symbol$(); text:(); vectorID:());
w:{[d;t;rows] (` sv root,(`$string d),t,`) set .Q.en[root] rows};
// realtime EOD on day 3: energy + weather (and a stray table the catalog does not know)
w[2022.01.03; `energy; ([] time:0D09:00 0D09:01; sym:`A`B; kwh:1 2f)];
w[2022.01.03; `weather; ([] time:enlist 0D09:00; sym:enlist `A; temp:enlist 20f)];
w[2022.01.03; `stray; ([] time:enlist 0D09:00; sym:enlist `A; x:enlist 1)];
// a batch load of one table on day 1
w[2022.01.01; `energy; ([] time:enlist 0D10:00; sym:enlist `C; kwh:enlist 5f)];
// a document-ingest date holding only the text table (nested columns)
w[2022.01.02; `content; ([] time:enlist 0D11:00; sym:enlist `doc; text:enlist "hello"; vectorID:enlist enlist "v1")];
// a non-partition directory at the root (doc-ingest's collection catalogue) and a plain file
system"mkdir -p ",hdb,"/ingestState";
(hsym `$hdb,"/ingestState/collections") set ([] a:1 2);
(hsym `$hdb,"/notes.txt") 0: enlist "not a partition";

.ut.feature ".rdb.i.eodTables keeps its skip: never truncate another writer's partition";
.ut.match["an empty table whose partition exists is skipped; one with no partition yet is kept"; {.rdb.i.eodTables 2022.01.03}; enlist `heat];
.ut.true["the skip is logged"; {logged "EOD: not writing %d empty table(s) over existing partitions*"}];
.ut.match["a table with rows is always written"; {weather::([] time:enlist 0D09:00; sym:enlist `A; temp:enlist 1f); .rdb.i.eodTables 2022.01.03}; `weather`heat];
.ut.match["on a date with no partition every persisted table is written"; {.rdb.i.eodTables 2022.01.09}; `energy`weather`heat];

.ut.feature ".rdb.fillPartitions";
LOGS:();
r:.rdb.fillPartitions[root];
.ut.match["returns the (part; tab) stubs it wrote: catalog tables missing from a date that another date holds";
    {`part`tab xasc r}; `part`tab xasc ([] part:`2022.01.01`2022.01.01`2022.01.02`2022.01.02`2022.01.03; tab:`content`weather`energy`weather`content)];
.ut.match["a stub is an empty splay with the source table's columns"; {(count get ` sv root,`2022.01.01,`weather,`; cols get ` sv root,`2022.01.02,`energy,`)}; (0; `time`sym`kwh)];
.ut.match["a stub's sym column stays enumerated against the root's sym file"; {type (get ` sv root,`2022.01.01,`weather,`)`sym}; 20h];
.ut.match["a stub of a table with nested columns"; {cols get ` sv root,`2022.01.03,`content,`}; `time`sym`text`vectorID];
.ut.match["existing table dirs are untouched"; {(count get ` sv root,`2022.01.01,`energy,`; count get ` sv root,`2022.01.03,`energy,`; count get ` sv root,`2022.01.02,`content,`)}; (1; 2; 1)];
.ut.match["a catalog table in no partition is not invented; a stray table dir is not propagated"; {(()~key ` sv root,`2022.01.01,`heat; ()~key ` sv root,`2022.01.01,`stray)}; (1b; 1b)];
// the stubbed logger keeps the format tuple, so patterns match the format string
.ut.true["the stray dir is reported"; {logged "fillPartitions: %d non-catalog table dir(s) in partitions, not propagated*"}];
.ut.true["the stubs are logged by partition/table"; {logged "fillPartitions: wrote %d empty table dir(s) across %d partition(s)*"}];
.ut.match["the log row carries the counts and the pairs"; {l:first LOGS where (msg each LOGS) like "fillPartitions: wrote*"; (l 1; l 2; l[3] like "2022.01.01/weather, 2022.01.01/content, *")}; (5; 3; 1b)];
.ut.match["the sym file is left alone"; {sym~get ` sv root,`sym}; 1b];
.ut.match["a second run has nothing to write"; {count .rdb.fillPartitions[root]}; 0];
.ut.match["a string root is accepted"; {count .rdb.fillPartitions[hdb]}; 0];
.ut.match["an empty root is a no-op"; {system"mkdir -p ",tmp,"/empty"; count .rdb.fillPartitions[tmp,"/empty"]}; 0];
.ut.match["a missing root is a no-op"; {count .rdb.fillPartitions[tmp,"/nope"]}; 0];
.ut.match["a root with a partition dir but no table dirs writes nothing"; {system"mkdir -p ",tmp,"/bare/2022.01.01"; count .rdb.fillPartitions[tmp,"/bare"]}; 0];

.ut.feature ".rdb.fillPartitions never modifies an existing table dir";
snap:{[p] fs:asc (),key p; fs!{[p;f] read1 ` sv p,f}[p] each fs};       / every file of a table dir, as bytes
.ut.match["a table dir with rows, a stub and a half-written dir (one column, no .d) are byte-identical after a fill that has work to do";
    {(` sv root,`2022.01.03,`heat,`time) set 1#0D09:00;
     ps:(` sv root,`2022.01.03,`energy; ` sv root,`2022.01.01,`weather; ` sv root,`2022.01.03,`heat);
     b:snap each ps; system"rm -rf ",hdb,"/2022.01.02/weather"; r:.rdb.fillPartitions[root];
     (r; b~snap each ps; key ` sv root,`2022.01.03,`heat)};
    (([] part:enlist `2022.01.02; tab:enlist `weather); 1b; `s#enlist `time)];
.ut.match["heat has no readable copy yet, so it is not propagated, and that is not an error"; {(()~key ` sv root,`2022.01.01,`heat; count .rdb.fillPartitions[root])}; (1b; 0)];
system"rm -rf ",hdb,"/2022.01.03/heat";
.ut.match["no stub build is left behind"; {count key ` sv root,.part.wip}; 0];

.ut.feature ".rdb.i.hdpf: an empty table's partition is a stub, never a write in place";
// A second root. energy and heat hold no rows today, weather one. .rdb.i.eodTables looks
// (no partition for the date: all three are kept), THEN another writer creates the date's
// energy partition, THEN the save runs: the former .Q.dpft of the empty table truncated it.
hdb2:tmp,"/hdb2"; root2:hsym `$hdb2; system"mkdir -p ",hdb2;
.rdb.hdbDir:hdb2;
energy:0#energy; heat:0#heat; weather:([] time:enlist 0D09:00; sym:enlist `A; temp:enlist 1f);
(` sv root2,`2022.01.08,`weather,`) set .Q.en[root2] weather;          / an earlier day, so sym exists
tabs:.rdb.i.eodTables 2022.01.09;
(` sv root2,`2022.01.09,`energy,`) set .Q.en[root2] ([] time:0D10:00 0D10:01; sym:`A`A; kwh:5 6f);
E9:snap ` sv root2,`2022.01.09,`energy; SY2:read1 ` sv root2,`sym;
LOGS:();
.rdb.i.hdpf[`::1; root2; 2022.01.09; `sym; tabs];                       / no HDB listening: the reload is skipped
.ut.match["the tables it was asked to save"; {tabs}; `energy`weather`heat];
.ut.true["the other writer's partition is byte-identical (2 rows, not truncated)"; {E9~snap ` sv root2,`2022.01.09,`energy}];
.ut.match["the table with rows is saved and cleared from memory"; {(count get ` sv root2,`2022.01.09,`weather,`; count weather)}; (1; 0)];
.ut.match["the empty table gets an empty partition laid out as .Q.dpft would: sym first, enumerated, `p#"; {t:get ` sv root2,`2022.01.09,`heat,`; (count t; cols t; type t`sym; attr t`sym; get ` sv root2,`2022.01.09,`heat,`.d)}; (0; `sym`time`idx; 20h; `p; `sym`time`idx)];
.ut.true["the sym file is byte-identical (nothing is appended for zero rows)"; {SY2~read1 ` sv root2,`sym}];
.ut.match["the fill then gave the earlier date the tables it lacked"; {asc key ` sv root2,`2022.01.08}; `s#`energy`heat`weather];
.ut.false["nothing was logged as an error"; {any {(msg x) like "EOD: *"} each LOGS}];
.ut.match["a day with no rows at all: the partition is created with every table as a stub"; {.rdb.i.hdpf[`::1; root2; 2022.01.10; `sym; .rdb.i.eodTables 2022.01.10]; t:asc key ` sv root2,`2022.01.10; (t; {count get ` sv root2,`2022.01.10,x,`} each t)}; (`s#`energy`heat`weather; 0 0 0)];
.ut.match["no stub build is left behind"; {count key ` sv root2,.part.wip}; 0];
.ut.match["the second root mounts and queries every table on every date"; {system"l ",hdb2; r:(count energy; count weather; count heat; count select from heat where date=2022.01.08); system"cd ",.ut.home; r}; (2; 2; 0; 0)];
.rdb.hdbDir:hdb;
heat:([] time:`timespan$(); sym:`symbol$(); idx:`float$());

.ut.feature "the filled root mounts and every partitioned table queries across every date";
system"rm -f ",hdb,"/notes.txt";                  / \l of a root parses any stray top-level file as q
system"l ",hdb;
.ut.match["tables come from the partitions, the heat table stays the in-memory schema"; {(count energy; count weather; count content; count heat)}; (3; 1; 1; 0)];
.ut.match["a query touching a filled date works (the B1 error was ./2022.01.01/weather)"; {count select from weather where date=2022.01.01}; 0];
.ut.match["rows are where their writer put them"; {{exec distinct date from select date from x} each (energy;weather;content)}; (2022.01.01 2022.01.03; enlist 2022.01.03; enlist 2022.01.02)];
.ut.match["a nested column reads back through a stub date"; {(select text from content where date within 2022.01.01 2022.01.03)`text}; enlist "hello"];
.ut.match["a stub written for the latest date keeps that table in the HDB's table list"; {`content in .Q.pt}; 1b];
