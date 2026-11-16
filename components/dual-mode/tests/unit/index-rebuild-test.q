// components/dual-mode/tests/unit/index-rebuild-test.q — hdb-ext.q's rebuild policy for the
// writer's persisted dense index (B2): .hdb.aiu.rebuildDecision (a live row set that cannot be
// read never triggers a rebuild; a non-empty persisted index is never replaced by an empty
// rebuild unless the vectors role is verifiably empty), .hdb.aiu.verifiedEmpty (mounted from
// every partition AND zero rows; an in-memory schema stub is not verifiable), .hdb.aiu.i.degrade
// (reason recorded, error logged) and .hdb.aiu.status. Pure functions through .ut.loadDefs.
// Run through: q tests/unit/run-unit.q -suite index-rebuild -q
LOGS:(); .log.error:{[x] LOGS,:enlist x};
.dm.vectors:`vectors;
VECTOR_WRITER:1b;
.ut.loadDefs["components/dual-mode/src/hdb-ext.q"; `.hdb.aiu.degraded`.hdb.aiu.i.degrade`.hdb.aiu.verifiedEmpty`.hdb.aiu.rebuildDecision`.hdb.aiu.status];
ids:("a";"b";"c");
dec:.hdb.aiu.rebuildDecision;

.ut.feature ".hdb.aiu.rebuildDecision";
.ut.match["persisted matches live (any order) -> keep"; {first dec[ids; 1b; (1b; reverse ids); 0b]}; `keep];
d:dec[ids; 1b; (0b; "./2026.11.04/vectors. OS reports: No such file"); 0b];
.ut.match["live read failed, persisted index resident -> refuse (serve it, degraded)"; {d 0}; `refuse];
.ut.true["the reason carries the error and the kept row count"; {.ut.like[d 1; "*No such file*keeping the 3-row persisted index*NOT rebuilding"]}];
.ut.match["live read failed, nothing persisted -> unavailable"; {first dec[(); 0b; (0b; "boom"); 0b]}; `unavailable];
.ut.true["with the reason"; {.ut.like[last dec[(); 0b; (0b; "boom"); 0b]; "*boom*no persisted index*"]}];
.ut.match["live reads 0 rows, persisted 3, not verifiably empty -> refuse (the B2 case)"; {first dec[ids; 1b; (1b; ()); 0b]}; `refuse];
.ut.true["the reason says why the empty rebuild is refused"; {.ut.like[last dec[ids; 1b; (1b; ()); 0b]; "*0 indexable rows*not verifiably empty*3-row*NOT overwriting*empty rebuild"]}];
.ut.match["live reads 0 rows, persisted 3, verifiably empty -> rebuild (an empty index is right)"; {first dec[ids; 1b; (1b; ()); 1b]}; `rebuild];
.ut.match["live grew -> rebuild, reason gives both counts"; {dec[ids; 1b; (1b; ids,enlist "d"); 0b]}; (`rebuild; "persisted index stale (disk 3 rows vs live 4)")];
.ut.match["live shrank but not to zero -> rebuild"; {first dec[ids; 1b; (1b; 2#ids); 0b]}; `rebuild];
.ut.match["nothing persisted, live readable -> rebuild"; {dec[(); 0b; (1b; ids); 0b]}; (`rebuild; "no persisted index on disk")];
.ut.match["nothing persisted, live empty -> rebuild (a legitimate empty first build)"; {first dec[(); 0b; (1b; ()); 0b]}; `rebuild];
.ut.match["a persisted copy that failed to load counts as not loaded"; {first dec[(); 0b; (0b; "x"); 0b]}; `unavailable];

.ut.feature ".hdb.aiu.verifiedEmpty";
.ut.false["no partitioned database mounted (.Q.pt empty) -> not verifiable"; {.hdb.aiu.verifiedEmpty[]}];
.Q.pt:enlist `energy;
vectors:([] vectorID:(); date:`date$(); denseVector:());
.ut.false["vectors missing from the last partition (in-memory schema stub reads 0) -> not verifiable"; {.hdb.aiu.verifiedEmpty[]}];
.Q.pt:`energy`vectors;
.ut.true["mounted from every partition and zero rows -> verifiably empty"; {.hdb.aiu.verifiedEmpty[]}];
.ut.false["mounted with rows -> not empty"; {vectors::([] vectorID:enlist "a"; date:enlist .z.d; denseVector:enlist 1 2 3e); .hdb.aiu.verifiedEmpty[]}];
.ut.false["a count that fails -> not verifiable"; {delete vectors from `.; .hdb.aiu.verifiedEmpty[]}];
.Q.pt:`symbol$();

.ut.feature ".hdb.aiu.i.degrade and .hdb.aiu.status";
.ut.match["healthy at start"; {.hdb.aiu.degraded}; ""];
.ut.match["records the reason and logs one error pointing at the partitions and AIUROOT"; {LOGS::(); .hdb.aiu.i.degrade "why"; (.hdb.aiu.degraded; count LOGS; .ut.like[first LOGS; "vectors index DEGRADED: why.*every partitioned table*AIUROOT*"])}; ("why"; 1; 1b)];
.ut.match["status reports ready/degraded/indexed/writer, tolerant of state not yet defined"; {.hdb.aiu.status[]}; `ready`degraded`indexed`writer!(0b; "why"; 0N; 1b)];
.ut.match["status once the index is resident"; {.hdb.aiu.ready:1b; .hdb.aiu.indexedIDs:ids; .hdb.aiu.degraded:""; .hdb.aiu.status[]}; `ready`degraded`indexed`writer!(1b; ""; 3; 1b)];
