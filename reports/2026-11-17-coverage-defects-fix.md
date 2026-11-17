# Coverage-exposed defects fix (V1, V2, V3, D4, D5, latent `and`), 2026-11-17

Hand-back of the `fable` development agent, saved by the delegating session. I re-ran the unit layer myself afterwards: 37 suites, 2232 assertions, 2227 passed, 0 failed, 5 skipped; unittest 37 OK.

## Changes

- `components/dual-mode/src/hdb-ext.q`
  - V1: `.hdb.search` checks `vectorCapable` before resolving `.aiu.search`, so a data-only HDB returns the documented "No vector index resident on this HDB" envelope.
  - V2: new `.hdb.i.indexCols` and `.hdb.i.indexRows` normalise what an `.hdb.indexSources` function returns (nothing, one bare row as a list or a dict, a list of rows, a table); rows without six fields make that source signal, which the existing trap warns about and skips. The gpu component's enlisted rows are unchanged.
  - V3: `.hdb.bm25.indexVectors` with no indexable bags and `.hdb.aiu.verifiedEmpty[]` rebuilds the BM25 index empty (resident and, on the writer, persisted). Not verifiable keeps the resident index (B2 semantics). The empty index is the `()!()` seed with empty `vectorIDs` and `dates`, because `.ai.bm25.put` on an empty index signals `'type`. `.hdb.bm25.search` answers an empty table when the index holds no ids.
  - Latent: `.hdb.aiu.i.imageIDs` (nested conditional) replaces the two `(98h=type got) and `vectorID in cols got` sites in `loadOrBuild` and `loadShared`; `.hdb.search` returns an error envelope when a backend's success envelope has no table.
  - Consequential: `.hdb.aiu.i.sameIDs` (and the same test inline in `.hdb.aiu.rebuildDecision`) treats two empty id lists as equal whatever their types. Without it an index rebuilt empty was judged stale on every restart, for BM25 and dense alike.
- `components/doc-ingest/src/ingest.q`
  - D4: when the content join fails (signals, or the GW returns its error dict), `.rag.search` keeps every hit with empty `docs` and the no-provenance pair as `metas` (`source`content_metadata!("{}";"{}")`). A join that answers with no rows still drops the hits, as before.
  - D5: one warning carries the GW's `error` text via new `.ingest.i.gwErrText`. New `.rag.emptyJoin` and `.rag.i.joinRow` (guards the empty-join case where `()?"c2"` searches per character).
- Tests: `hdb-index-cases.q` 155 to 176 assertions, 3 to 0 skips; `insert-search-test.q` 80 to 83, 3 to 1 skip (the live-handles skip, not a defect); two rows in `tests/unit/README.md`.

## Verification (agent's runs; unit layer and unittest re-run by the delegating session)

Unit 2232 / 2227 passed / 0 failed / 5 skipped. From a private copy: dual-mode 85 plain, 85 strict, 88 scaled; doc-ingest 79 and 81 scaled; gpu 50 (`RA_SKIP_MODULE_CHECK=1`). A final parenthesisation tidy came after those runs; gpu and dual-mode plain were re-run afterwards, strict, scaled and doc-ingest were not (the unit layer covers it).

## Design notes

- `metas` for a failed join uses the existing no-provenance pair; if the owner wants the hit date in `content_metadata`, it is a one-line change in `metaOf`'s fallback.
- The join-signal path still does not drop and redial the GW handle (the search-failure path does).
- The core e2e harness has no base-port option, so the agent's stacks ran on the harness's own allocation, not on its assigned 46000-46499.

## Sweep

hdb-ext.q lines 248 and 281 fixed; `BUILD_INDEX`, `VECTOR_WRITER`, `.hdb.capability` and the count-based guards are safe; ingest.q has no further hits.

## Follow-ups

1. An env override for the port base in `core/tests/run_e2e.py` `allocate_ports`, so an assigned range can be honoured.
2. `.rag.search`: drop the GW handle on a join signal like the search-failure path.
3. `.ingest.gwq` could log through `gwErrText` for consistent rendering.
4. The dense `loadShared` logs "shared index is EMPTY" for a corrupt non-table image too; a distinct message would help operators.

## Pitfalls for the unit README

q's `and` evaluates both sides; `type ([])` is 99h (a dict); an empty `select` over a general-list column yields `""` so compare empty id lists by count; `()?"c2"` searches per character; `"e"` is a char atom.
