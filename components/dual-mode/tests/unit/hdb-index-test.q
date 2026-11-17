// components/dual-mode/tests/unit/hdb-index-test.q — src/hdb-ext.q loaded WHOLE (data-only
// HDB, then vector writer, then reader) over a small in-memory vectors corpus, with the real
// ai_utilities.q and kx.ai: the dense (HNSW) and lexical (BM25) index build, persist under a
// scratch AIUROOT, reload on a simulated restart, the stale / refuse / unavailable decisions of
// .hdb.aiu.loadOrBuild as executed (the B2 end-of-day fix), incremental appends, the reader's
// load-only split, .hdb.search / .hdb.searchTokens result shape, index discovery, metrics.
// Needs kx.ai (`use`kx.ai`): without it every case is recorded as a skip.
// The assertions are in hdb-index-cases.q (a top-level if[] block must not wrap a suite body).
// Run through: q tests/unit/run-unit.q -suite hdb-index -q
.ut.i.kxAiPresent:{[]
    any {[root] fs:key hsym `$root; $[(()~fs) or 11h<>type fs; 0b; any raze (string fs) like/: ("ai";"ai.*")]} each .ut.i.moduleRoots[]
 };
HAVE_AI:$[.ut.i.kxAiPresent[]; @[{.ai:use`kx.ai; 1b}; ::; {0b}]; 0b];
system"l ",.ut.home,$[HAVE_AI; "/components/dual-mode/tests/unit/hdb-index-cases.q"; "/components/dual-mode/tests/unit/hdb-index-skips.q"];
