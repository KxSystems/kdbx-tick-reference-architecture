# Dual mode

Stores unstructured text and its embeddings beside the structured tables, in the same
partitioned database, and searches it through the same gateway API. Dense (HNSW) and
lexical (BM25) indexes live on the HDB; an offline pipeline chunks documents, embeds them
and loads the result as partitions. No new long-running process.

## Value to the system

A tick database answers "what happened" from numbers. The documents that explain *why*
(reports, filings, chat, tickets) normally live in a separate store with a separate query
language and a separate operational life. This component keeps both in one KDB-X database
so a structured filter and a semantic search share partitions, sym enumeration, end-of-day
and backup. It adds:

- **A neutral text contract.** Two role tables, `content` (one row per text record: where
  it came from, when, the text, and the `vectorID`s embedded from it) and `vectors` (one row
  per chunk: dense vector, model, token bag, tokenizer). Any adapter maps its source into
  them; the sample is the DUKES energy statistics PDF.
- **Indexes on the HDB.** The HDB launched with `-buildIndex 1` loads
  `utils/ai_utilities.q` (kx.ai: HNSW, BM25), builds both indexes over the vectors role after
  every reload and advertises `vectorCapable`. One HDB is the `vectorWriter` that persists the
  index; other vector HDBs load its copy.
- **Search in the API.** `.api.searchVec` (dense, with an optional post-search filter on
  vectorID/date/distance), `.api.searchTokens` (BM25) and `.api.listIndexes`, with the same
  validation style as the query-api; heavy columns (`denseVector`, `tokens`) are dropped from
  all-columns queries unless asked for.
- **An offline enrichment pipeline.** `chunk-pdf.py` → `batch-load.sh -t content` →
  `enrich.sh` (`embed_text.py` with sentence-transformers, `enrich-load.q`, HDB refresh),
  incremental by date, with a `--fake` mode for plumbing tests.

Cost: index RAM on the vector HDBs (a 384-dim float32 vector is 1.5 KB plus HNSW links),
build time after a full reload (minutes per million vectors), and a Python environment for
the producer. Searches are IPC calls into the HDB, so the core's synchronous gateway serves
them one at a time; attach query-scaling for concurrency and capability routing.

## What it adds

| | Core + query-api + batch-ingest | With dual-mode |
|---|---|---|
| Tables | structured only | + `content`, `vectors` (hdb-only, partitioned) |
| HDB | serves partitions | + HNSW + BM25 indexes, `vectorCapable`/`vectorWriter` capabilities, `.hdb.search` |
| API | `.api.query/qsql/meta/compareWindows` | + `.api.searchVec/searchTokens/listIndexes` |
| GW targets | `rdb hdb all` | + `searchVec searchTokens` |
| Loader | typed columns | + cell parsers for `denseVector` (floats) and `tokens` (`id:count`) |
| Tooling | batch-load, reload-hdb | + `chunk-pdf.py`, `enrich.sh`, `prestage-models.sh`, Python venv |

## How it attaches

| Hook | File | Effect |
|---|---|---|
| `SCHEMA_DIR` (colon list) | `schemas/dual-mode-schemas.q` | every process loads the two role tables beside the deployment's schemas |
| `RA_EXT_ALL` | `src/catalog-ext.q` | content/vectors placed on `hdb`, partitioned, roles registered, validator |
| `RA_EXT_HDB` | `src/hdb-ext.q` | index build/load, capabilities, `.hdb.indexList`, `.hdb.search`, `.hdb.searchTokens`, `.hdb.hooks.afterLoad` |
| `RA_EXT_GW` | `src/gw-ext.q` | search API, `.kxgw.addRoutedTarget` for `searchVec`/`searchTokens` (routed: served by the HDB-side handler with the core alone, by a vector-capable worker's `.qp.handlers` executor from `src/qp-ext.q` with query-scaling), `.api.searchVec`/`searchTokens`/`listIndexes` registered as gateway entry points (`.kxgw.addEntryPoint`, so a direct call is deferred under query-scaling), heavy columns |
| `RA_EXT_BATCH` | `src/batch-ext.q` | `.batch.cellParsers` for the vectors role |
| `RA_EXT_QP_i` / `RA_EXT_QR` | `src/qp-ext.q`, `src/qr-ext.q` | (with query-scaling) worker executors and `vectorCapable` routing rule |
| `core_args HDB` | `scripts/hooks.sh` | `-buildIndex 1 -vectorWriter 1`; with query-scaling the first `VECTOR_HDB_COUNT` worker HDBs, HDB_0 the writer |
| `verify` | `scripts/hooks.sh` | waits for a vector-capable HDB (or worker) |

Requires `query-api` and `batch-ingest` (resolved automatically).

## Mechanics

**Startup.** The HDB mounts the database, then `hdb-ext.q` loads `AIU_LIB`, sets `AIUROOT`
to `<parent of HDB_DIR>/aiu/<procName>`, and builds or loads: the writer tries to load a
persisted index whose vector count matches the partitions, otherwise rebuilds and persists;
a reader loads the writer's copy (its `default/` directory is a symlink the launcher creates)
and retries from the housekeeping timer until it appears. `EMBED_DIMS` and `EMBED_METRIC`
must be set; rows whose vector length does not match are excluded with a warning.

**Rebuild policy.** The writer replaces its persisted index only after it has READ the live
rows; it never overwrites a non-empty persisted index with an empty rebuild unless the vectors
role is verifiably empty (mounted from every partition and counting zero rows — an in-memory
schema stub left by a partition that lacks the table is not verifiable). When the live rows
cannot be read (a date partition missing `vectors`, the B1 state), the persisted copy is kept
and served, `.hdb.capability[`vectorIndexDegraded]` turns on, `.hdb.aiu.status[]` and the log
carry the reason, and the `hdb_vector_index_degraded` gauge is 1 until the partitions are fixed
and the HDB reloaded. Deleting the HDB's `AIUROOT` forces a rebuild. The same policy guards the
BM25 index. The decision is the pure function `.hdb.aiu.rebuildDecision`
(`tests/unit/index-rebuild-test.q`).

**Refresh.** `reload-hdb.sh` (batch-ingest) refreshes the writer first; `.hdb.hooks.afterLoad`
appends new vectorIDs to both indexes (`incr`) or rebuilds (`--rebuild`, `full`), persists,
and readers reload the shared copy.

**Search.** The GW validates, then sends `(`.hdb.search; params)` to the hdb tier; the HDB
over-fetches `n*n_overfetch` when a post-search `where` is present, renames `__distance` to
`distance`, drops the vector unless `includeVector`, applies the filter and truncates to `n`.
`.api.searchTokens` does the same with BM25 scores. With query-scaling the targets route only
to workers advertising `vectorCapable`. How a search that names no table or index is handled
is a deployment setting, `SEARCH_PARAM_MODE` (`component.env`, read once by `gw-ext.q` into
`.api.searchParamMode`): `permissive` (the default) has `.api.searchVec` and
`.api.searchTokens` default `table` to the vectors role (`.catalog.roles`vectors`) and
`.api.searchVec` default `index` to `hnsw0`, so a client that only has a vector gets the one
sensible answer and the explicit parameters still override; `strict` is the reference's
behaviour — both are required and the omission is rejected with `Missing required param: table`
/ `Missing required param: index` (returned as `` `error`msg!("Missing required param: table";"") ``,
the entry-point contract of the query-api: a search entry point never signals to the client),
the right choice once several vector tables or indexes exist
and a default would be a guess. `.api.searchConfig[]` returns the mode, the defaults it applies
and the required parameter lists, so a client or the MCP server can discover it; the MCP search
tools always name table and index and work in either mode.

**Pipeline.**

```bash
python3 -m venv components/dual-mode/.venv && components/dual-mode/.venv/bin/pip install -r components/dual-mode/requirements.txt
./components/dual-mode/scripts/prestage-models.sh            # once, with internet access
./core/scripts/startup.sh -e .env -c dual-mode
components/dual-mode/.venv/bin/python components/dual-mode/scripts/chunk-pdf.py \
    --input samples/data/unstructured/DUKES_2025_Chapter_1.pdf --output /tmp/content.csv
./components/batch-ingest/scripts/batch-load.sh -e .env -f /tmp/content.csv -t content -d 2025.07.01 -s dukes
./components/dual-mode/scripts/enrich.sh -e .env -i /tmp/content.csv -d 2025.07.01
components/dual-mode/.venv/bin/python components/dual-mode/scripts/embed_query.py -o /tmp/q.txt "renewable generation"
```

Pass the same `-e` file to every step when the stack was started with one (the loaders read
`HDB_DIR` and `SCHEMA_DIR` from it). `enrich.sh` writes the vectors CSV and its association
map to `<parent of HDB_DIR>/embeddings/` unless `-o` says otherwise. Then from a q client
connected to the GW:

```q
v:"E"$" " vs first read0 `:/tmp/q.txt      / the query vector written by embed_query.py
r:.api.searchVec `vector`n!(v; 5)           / `success`result`error; result: vectorID date distance
.api.query `table`target`where!(`content; `hdb; `date`vectorID!(2025.07.01; (enlist `in)!enlist r[`result]`vectorID))
.api.listIndexes[]
```

`embed_text.py --fake` and `enrich.sh --fake` produce deterministic synthetic vectors so the
loading, indexing and search plumbing can be exercised without a model.

## Composed with

- **query-scaling**: `VECTOR_HDB_COUNT` worker HDBs hold the indexes (`INDEX_PER_HDB=1` makes
  each its own writer); the router sends search targets only to capable workers; the deferred
  GW serves searches and structured queries concurrently.
- **intraday-writedown**: unaffected; the text tables are hdb-only and never stream.
- **gpu**: registers a second dense backend through `.hdb.searchBackends` (`cagra0`, served by
  `.hdb.search` when the request names it), advertises it through `.hdb.indexSources`, and
  overrides `.api.searchTargetFor` / `.api.validateSearchParams` so a GPU index name routes to
  `searchVecGpu` with validated CAGRA search parameters.
- **doc-ingest**: a resident listener (`INGEST`) appending to today's content/vectors
  partitions with `.hdb.refresh` (incremental) fanned writer-first to every HDB. It owns the
  two role tables, so `batch-load.sh -t content` and `enrich.sh` are then refused for the
  current day (exit 3) and write closed dates only, as delegates.
- **mcp**: exposes `.api.searchVec/searchTokens/listIndexes` and the structured API to an LLM
  client; it registers the search tools only when `.api.searchVec` exists on the GW.

## Trade-offs

- Table ownership: this component brings no writer role of its own. Its loaders run as the
  `batch` role, which owns the content and vectors tables by the core default (any date may be
  loaded) unless doc-ingest is attached. `enrich-load.q` checks both tables before it writes
  either; the vectors partition is built aside and renamed in, so a failed load leaves it as
  it was.
- The association `content.vectorID` is a positional column rewrite, still made in place: the
  nested column is two files and cannot be swapped by one rename. `enrich-load.q` refuses if
  the partition changed between read and write, so run enrichment with no concurrent writer
  of that content partition. See "Known gap" below for what a failure in that write leaves.
- One writer per index copy: a second writer on the same `AIUROOT` is blocked by the library's
  lock. Readers are eventually consistent (next refresh or timer retry).
- A degraded index is served, not withheld: searches keep answering from the persisted copy
  while `vectorIndexDegraded` is on, so a stale result is possible until the partitions are
  repaired. The alternative (refusing every search) was judged worse for a reference stack.
- Model, dimension, metric and prefixes are deployment constants; changing them means
  re-enriching every date and `--rebuild`.

## Known gap: the in-place `content/vectorID` rewrite

Every other partition write in the stack is built aside under `$HDB_DIR/stage$` and renamed
into place. One write is not: the last step of `src/enrich-load.q`,
``(` sv cPath,`vectorID) set newVID``, replaces the nested column `vectorID` of the live
`$HDB_DIR/<date>/<content table>` directory. A nested column is two files, `vectorID` and
`vectorID#`, and `set` writes them one after the other. This is accepted for now and is not
planned to change in this release.

The failure window opens when that `set` starts and closes when both files are complete.
It is short for a small partition and grows with the number of content rows of the date.
Inside it:

- **The loader is killed, the host dies, or the disk fills.** The two files no longer
  belong together: one is new and the other old, or one is truncated. The column is
  corrupt. A query that reads `vectorID` for that date fails or returns associations that
  belong to other rows. Every other column of the partition, the `vectors` table and the
  sym file are untouched. Nothing rolls the column back, because no copy of the old column
  is kept.
- **A reader maps the partition.** An HDB that reads `vectorID` for that date during the
  window can see the same mismatch for that query. It clears when the write completes and
  the HDB reloads.
- **Another writer changes the same content partition.** `enrich-load.q` snapshots
  `sourceID` and `recordID`, builds the new column by position, re-reads both columns and
  refuses if they changed. A writer that appends to or re-sorts the partition after that
  re-read and before the `set` completes leaves `vectorID` short or misaligned, with no
  error. The ownership check narrows this: with doc-ingest attached the loader is a delegate
  and is refused on any open date, which is the only date the listener writes. It does not
  cover a second `enrich-load.q` or a batch load of the same content date.

The write also leaves the table's `.owner` marker as it was, so the marker does not record
that a delegate changed the directory.

Recovery is to re-run `enrich-load.q` for the same date with the same vectors file and its
map file. The column is derived only from the map file and from `sourceID` and `recordID`,
which the rewrite never touches, so a second run rewrites both files completely. The
`vectors` partition of the first run was already committed before the failed write, so pass
`-mode overwrite` when that partition came from this one file: the default `append` would
add the same vector rows a second time. Keep both files until the load has exited 0 and a
query on `vectorID` for the date succeeds, and reload the HDBs only then. To stay out of the
window, run enrichment for a date with no other writer of that content partition.

## Testing

```bash
python3 components/dual-mode/tests/run_e2e.py            # core + query-api + batch-ingest + dual-mode
python3 components/dual-mode/tests/run_e2e.py --scaled   # + query-scaling, 2 workers, VECTOR_HDB_COUNT=2
python3 components/dual-mode/tests/run_e2e.py --strict   # SEARCH_PARAM_MODE=strict: omitted table/index rejected
```

The suite chunks the sample PDF, loads two dates, embeds them with the real model when
`components/dual-mode/.venv` (or `DM_PYTHON`) has sentence-transformers, and checks the
contract, the pipeline, dense/BM25 retrieval (a chunk's own text retrieves itself first),
API rules, incremental refresh, when scaled capability routing, and finally an end of day
followed by a restart of the writer HDB: every partitioned table still answers on the `hdb`
tier and the persisted index comes back with its original row count instead of being rebuilt
empty. Without a model it falls back to `--fake` vectors and skips the semantic checks.
`q tests/unit/run-unit.q -suite index-rebuild -q` covers the rebuild policy without a stack,
and `-suite enrich-ownership` runs `enrich-load.q` as a real process against a scratch HDB
(owner, delegate, refusals on an open date, both tables checked before either write).

## Diagram

![dual-mode](../../arch/dual-mode.drawio.png)
