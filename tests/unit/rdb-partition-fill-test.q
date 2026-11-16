// tests/unit/rdb-partition-fill-test.q — core/src/rdb.q .rdb.fillPartitions (the catalog-aware
// .Q.chk every EOD path runs before the HDBs reload) and .rdb.i.eodTables (the empty-table skip
// it completes). A scratch HDB root gets partitions from three different "writers" — a realtime
// EOD, a one-table batch load, a document-ingest date — plus a stray non-catalog table dir and
// a non-partition directory at the root; after the fill the root is mounted with \l and every
// partitioned table is queryable across every date (the B1 error was
// "./<date>/<table>. OS reports: No such file"). Pure functions through .ut.loadDefs; the
// logger is stubbed to record.
// Run through: q tests/unit/run-unit.q -suite partition-fill -q
tmp:.ut.tmpdir[];
hdb:tmp,"/hdb"; root:hsym `$hdb;
system"mkdir -p ",hdb;
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x}; .log.error:{[x] LOGS,:enlist x}; .log.debug:{[x] LOGS,:enlist x};
msg:{[x] $[10h=type x; x; 0h=type x; first x; ""]};
logged:{[pat] any .ut.like[;pat] each msg each LOGS};        / .ut.like: `like` rejects a*b*c
.ut.loadDefs["core/src/rdb.q"; `.rdb.fillPartitions`.rdb.i.partExists`.rdb.i.eodTables];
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

.ut.feature "the filled root mounts and every partitioned table queries across every date";
system"rm -f ",hdb,"/notes.txt";                  / \l of a root parses any stray top-level file as q
system"l ",hdb;
.ut.match["tables come from the partitions, the heat table stays the in-memory schema"; {(count energy; count weather; count content; count heat)}; (3; 1; 1; 0)];
.ut.match["a query touching a filled date works (the B1 error was ./2022.01.01/weather)"; {count select from weather where date=2022.01.01}; 0];
.ut.match["rows are where their writer put them"; {{exec distinct date from select date from x} each (energy;weather;content)}; (2022.01.01 2022.01.03; enlist 2022.01.03; enlist 2022.01.02)];
.ut.match["a nested column reads back through a stub date"; {(select text from content where date within 2022.01.01 2022.01.03)`text}; enlist "hello"];
.ut.match["a stub written for the latest date keeps that table in the HDB's table list"; {`content in .Q.pt}; 1b];
