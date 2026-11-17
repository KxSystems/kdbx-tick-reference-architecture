# Coverage suites (requirements section 4, items 1 and 2), 2026-11-17

Hand-back of the `fable` test-authoring agent, saved by the delegating session. Test-only: no product source edited, nothing committed, no stack started. Claims are the agent's except where marked.

## Files added

| File | Lines | What |
|---|---|---|
| `components/dual-mode/tests/unit/hdb-index-test.q` | 14 | suite entry: kx.ai presence check, then loads the cases or the skips file |
| `components/dual-mode/tests/unit/hdb-index-cases.q` | 295 | the assertions |
| `components/dual-mode/tests/unit/hdb-index-skips.q` | 26 | 21 `.ut.skip` rows recorded when kx.ai is absent (verified by loading it directly) |
| `components/doc-ingest/tests/unit/insert-search-test.q` | 179 | doc-ingest insert and search |

`tests/unit/README.md`: two rows appended (hdb-index 155 assertions, 3 skips; insert-search 80, 3 skips). The header counts line was not changed.

## Verification (agent's run)

`q tests/unit/run-unit.q -q`: 37 suites, 2207 assertions, 2197 passed, 0 failed, 0 errors, 10 skipped (run twice). unittest 37 OK. kx.ai is installed on this Mac, so the index cases ran against the vendored ai_utilities 1.2.9. `kx.test` is still absent. The README header must be recomputed from the final run.

## Suite 1: dual-mode `hdb-ext.q` index (155 assertions, 3 skips)

`hdb-ext.q` is loaded whole three times in a child over an in-memory `vectors` table with the HDB surface stubbed. Covers: data-only HDB, writer load, first build and persistence, `.hdb.search` envelope and ordering (CS is cosine similarity, ranked descending), the `searchBackends` seam, `searchTokens` and BM25 ordering, BM25 persist and load, writer restart keep versus stale rebuild, the B2 guard (a good index is never replaced by an empty one, `vectorIndexDegraded`), verifiably-empty rebuild, mixed widths, incremental dense and BM25 append, efSearch, the afterLoad hook, reader load, retry timer and lag, and `.hdb.indexSources`.

Findings pinned as skip plus `(Xn repro)`:

| Id | Where | Finding |
|---|---|---|
| V1 | `hdb-ext.q:553-555` `.hdb.search` | `.aiu.search` is resolved before the capability check, so on a data-only HDB the documented "No vector index resident" envelope is unreachable: the call signals `'.aiu.search` |
| V2 | `hdb-ext.q:508` `.hdb.indexList` | `(),x[]` does not wrap a single six-field row; its fields are spliced into six malformed rows (the gpu component enlists, so it is not hit today) |
| V3 | `hdb-ext.q:385-386` `.hdb.bm25.indexVectors` | with the vectors role verifiably empty the dense path rebuilds to empty but BM25 keeps a stale resident and persisted index |

Pinned as current behaviour, judged intended: `.hdb.bm25.search` pads top-n with zero-score documents; BM25 indexes a bag whose dense vector has the wrong width.

## Suite 2: doc-ingest insert and search (80 assertions, 3 skips)

`ingest.q` has no in-process collection store: `.rag.insert` writes content and vectors splays through `hdbwrite.q` and `.rag.search` forwards to the GW. The suite tests those real surfaces with a lambda standing in for the GW handle. It covers first batch, payload shapes, rejections that leave partitions untouched, write failures, search envelope, order and join, refusals and empty hits, `getDocuments`, `hdbTargets`, `refreshOne` and the `refreshHDBs` guards. It does not assert `.ingest.lf/.sf/.mval`.

| Id | Where | Finding |
|---|---|---|
| D4 | `.rag.search` content-join fallback | when the join fails the code logs "returning hits without document text" but then filters hits against the empty join, so the caller gets no hits |
| D5 | same block | the GW's error dict carries the text under `error` with `msg` empty, but the code logs `msg`, so the warning always reads "content join returned no table ()" |
| (e2e) | `.ingest.refreshHDBs` writer-first ordering | needs live handles; covered by the doc-ingest e2e suite |

## Pitfalls met (for the unit README's pitfalls list)

`x::y` at the top level of a suite file defines a view, not an assignment; `.Q.s1` truncates at 80 columns so render log lists to full strings in a `.log.*` stub; `LOGS,:enlist x` wraps strings once a list has been logged; list literals evaluate right to left; `update __distance:` is not valid qsql; the shared scratchpad is per session, so another agent overwrote a file mid-run.

## Unverified

The kx.ai-absent path was checked only by loading the skips file. Nothing ran on Linux.
