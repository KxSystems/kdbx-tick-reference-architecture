// components/dual-mode/tests/unit/hdb-index-skips.q — what hdb-index-test.q records when kx.ai
// is not installed (`use`kx.ai` fails): one skip per feature block of hdb-index-cases.q, so the
// gap is visible in the summary and the JUnit report. Not a suite on its own: no -test.q suffix.
.ut.feature "hdb-ext.q index build and search";
{.ut.skip[x; "needs kx.ai (`use`kx.ai` failed or no ai/ under the module roots): components/dual-mode/tests/unit/hdb-index-cases.q is not run"]} each (
    "data-only HDB (BUILD_INDEX off)";
    "writer load: AIUROOT and settings";
    "first build: rebuild, persist, ready";
    ".hdb.search (dense) result shape";
    ".hdb.search through a registered backend";
    ".hdb.searchTokens / .hdb.bm25.search result shape and ordering";
    "BM25 persist / load";
    "dense index: restart reloads the persisted copy";
    "dense index: stale -> rebuild";
    "dense index: the B2 guard (refuse, serve degraded)";
    "dense index: live read fails (refuse / unavailable)";
    "dense index: verifiably empty";
    "dense index: no row of the configured width";
    "incremental append: dense";
    "incremental append: BM25";
    "BM25 loadOrBuild and the B2 guard";
    "efSearch";
    "the afterLoad hook on the writer";
    "reader load of the shared index";
    "reader decisions";
    ".hdb.indexSources");
