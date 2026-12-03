# Document ingest

A resident listener (`INGEST`) that accepts documents from an external RAG pipeline over the
NVIDIA `.rag.*` q-IPC protocol and writes them into the dual-mode `content` and `vectors` role
tables as today's partitions, with an incremental index refresh on every HDB. It is a protocol
adapter over the source-neutral text contract, not a required source provider: the offline
pipeline in [dual-mode](../dual-mode/README.md) keeps working beside it.

## Value to the system

Dual mode's enrichment pipeline is batch and date-oriented: chunk, embed, load, refresh. Many
document pipelines instead push already-embedded chunks as they are produced (an ingestion
service with its own chunker and embedding model). This component gives them a live target
that speaks the vector-store protocol they already emit, so documents become searchable
minutes after they arrive, without a CSV hand-off and without teaching the pipeline about
partitions, sym enumeration or index refresh. It adds:

- **The `.rag.*` contract.** `createCollection` (validates dimension and metric against the
  deployment), `insert` (ids, vectors, texts, metadata), `search` (dense search through the
  gateway plus a content join for text and provenance), `listCollections`,
  `getDocuments[WithMeta]`, `rehydrate`, and explicit errors for what the storage cannot do
  atomically (deletion, server-side metadata schemas, metadata search filters).
- **Tokenize on write.** With `INGEST_TOKENIZE=1` each chunk is tokenized with the embedding
  model's tokenizer (pykx embedding Python inside the q process), so BM25 and hybrid search see
  ingested documents exactly as they see enriched ones. Without a usable Python it degrades to
  dense-only and says so in its log.
- **Writer-first refresh.** After each write it calls `.hdb.refresh` on the vector writer, and
  only when that succeeds on the readers, so a reader never loads a half-written shared index.

Cost: one more q process, a Python with pykx and transformers if tokenizing, and the HDBs
re-mapping partitions after every insert (batch your inserts; a refresh is cheap but not free).
Do not attach it when documents arrive as files on a schedule: `enrich.sh` is the simpler path.

## What it adds

| | Core + dual-mode | With doc-ingest |
|---|---|---|
| Processes | TP RDB HDB FH RTE GW | + `INGEST` (`INGEST_PORT`) |
| Write path | `batch-load.sh` + `enrich.sh` (files, by date) | + live `.rag.insert` into today's `content`/`vectors` partitions |
| Index refresh | `reload-hdb.sh` after a load | + automatic `.hdb.refresh` fan-out, writer first |
| Search | `.api.searchVec/searchTokens` on the GW | + `.rag.search` (dense hits joined to text and provenance) |
| Configuration | `EMBED_*` | + `INGEST_PORT`, `INGEST_TOKENIZE`, `INGEST_PYTHON`, `PYKX_Q` |

## How it attaches

| Hook | File | Effect |
|---|---|---|
| `start` / `processes` / `port` / `owns` / `restart` / `verify` | `scripts/hooks.sh` | launches `INGEST` after the core with `-gwPort $GW_PORT -hdbPort <core HDB [worker HDBs]>` (the worker list comes from query-scaling when attached) and waits for `.rag.ping` |
| catalog roles | `.catalog.roles` (set by dual-mode's early extension, inherited through `RA_EXT_ALL`) | the listener never names tables: it writes `.catalog.roles`content` and `.catalog.roles`vectors` |
| `RA_EXT_ALL` | `src/catalog-ext.q` | table ownership: the writer role `ingest` claims the content and vectors role tables in every process (`.comp.owns`), so every writer agrees on the owner |
| HDB | `.hdb.refresh`, `.hdb.tmo.disarm/restore`, `.hdb.capability`vectorWriter` | incremental refresh with the query timeout disarmed; writer detected by capability |
| GW | `.api.searchVec`, `.kxgw.query[`hdb; …]` | `.rag.search` and the document listings |
| splay primitives | `components/batch-ingest/utils/hdbwrite.q` | partitions byte-identical to the loader's and the EOD layout |

No core process's behaviour changes; the one early extension only registers the ownership
claim. Requires `dual-mode` (which brings `query-api` and
`batch-ingest`), resolved automatically:

```bash
./core/scripts/startup.sh -e .env -c doc-ingest
```

### Prerequisite for tokenize-on-write: `pykx.q`

q must be able to load `pykx.q` and it must find a Python that has `pykx` and `transformers`
installed with the `EMBED_MODEL` tokenizer cached (offline). The component resolves this as:

1. `PYKX_Q`, if set, is the `pykx.q` to load (for example `$QHOME/pykx.q` on a server install);
2. otherwise `INGEST_PYTHON` (default: the dual-mode venv, or `DM_PYTHON`) is asked for its
   `pykx` package and `<site-packages>/pykx/pykx.q` is loaded with `PYKX_EXECUTABLE` pointing at
   that interpreter;
3. otherwise `pykx.q` from `QHOME`.

The macOS KDB-X install does not ship `pykx.q`; `pip install pykx` into
`components/dual-mode/.venv` (after its `requirements.txt`) is enough. Any failure leaves the
listener running dense-only (`tokens` empty) with a warning naming the cause, and the
`ingest_tokenizer_ready` metric reads 0.

## Mechanics

**Startup.** `ingest.q` loads the core bootstrap (catalog, logging, TLS), the schemas from
`SCHEMA_DIR` (a colon list once dual-mode appended its role tables), the batch-ingest splay
primitives and, when enabled, the tokenizer. The collection catalogue is restored from
`$HDB_DIR/ingestState/collections` — a subdirectory whose name is not a partition value, never a
bare file at the HDB root, because the HDB's `\l` would try to parse one.

**Insert.** Ids are normalised to strings (numeric or opaque; must be unique within a batch),
vectors to float32 and checked against `EMBED_DIMS`. One `content` row per record
(`sourceType=`doc`, `sourceID`/`sourceURI`/`chunkType`/`page` from the `source` and
`content_metadata` JSON, raw metadata kept verbatim, `vectorID` set to the record id) and one
`vectors` row (`denseVector`, `denseModel`, `tokens`, `tokenModel`) are appended to today's
partitions through `.hdbw.savePart`: content first, then vectors. The two writes are not
atomic; a vectors-side failure leaves text that is unsearchable (and a log line naming the id
range to re-ingest), never a wrong answer. Repeated insertion appends; it does not replace.

**Ownership.** `INGEST` runs as writer role `ingest` and owns the two role tables. It refuses
to start when the catalog names another owner (its claim was not loaded, or another role
claims a table), and every write is checked again. The first write of a date, and a write
over an empty stub, are built aside under `$HDB_DIR/stage$/` and renamed into place with an
`.owner` marker; later writes of the day append in place, which only the owner may do. With
this component attached the batch loader and `enrich.sh` (role `batch`) are refused on the
content and vectors tables for the current day and may write closed dates only, as delegates.

**Refresh.** The listener dials every `-hdbPort`, asks each `.hdb.capability`vectorWriter`,
disarms the HDB's `-T` through `.hdb.tmo.disarm`, calls `.hdb.refresh` (the dual-mode
`afterLoad` hook appends the new vectorIDs to hnsw0 and BM25 and persists them), restores the
timeout, then repeats for the readers. If no writer is reachable or its refresh fails, readers
are left alone and the log says to run `reload-hdb.sh` once the writer is back.

**Search.** `.rag.search[collection; vector; k; filter]` forwards to the gateway's
`.api.searchVec` (index `hnsw0`, the vectors role), then selects the hit chunks' content rows
for the hit dates and collection and reshapes to `ids`, `distances`, `docs`, `metas` (with the
`source` JSON rebuilt from `sourceID`/`sourceURI`/`chunkType`). ANN candidates can include
chunks from other collections in the same index, so after the collection scope fewer than `k`
rows may come back. The shared index is not a security boundary.

From a q client:

```q
h:hopen `::5020
h (`.rag.createCollection; "docs"; 384; (); "hnsw"; "CS")
m1:`source`content_metadata!(.j.j `source_id`source_name!("DUKES";"file:///dukes.pdf"); .j.j `page_number`type!(1;"text"))
h (`.rag.insert; "docs"; 1 2; (v1;v2); ("first chunk";"second chunk"); (m1;m1))
h (`.rag.search; "docs"; v1; 5; ())
```

`source.source_id` becomes `content.sourceID`, `source.source_name` becomes `sourceURI`,
`content_metadata.page_number` becomes `page` and `content_metadata.type` becomes `chunkType`;
the raw `content_metadata` JSON is kept verbatim in `content.metadata`.

## Composed with

- **dual-mode**: required. Ingested chunks and enriched chunks share the same tables, indexes
  and search API. `batch-load.sh -t content` and `enrich.sh` keep working for past dates (as
  delegates of the listener) and are refused for the current day.
- **query-scaling**: the refresh list grows to every worker HDB (`HDB_0` the writer, readers
  after it); searches route through the router to vector-capable workers.
- **gpu**: `.rag.search` uses `hnsw0`; CAGRA has no incremental append and serves its snapshot
  until rebuilt, so ingested chunks appear in `cagra0` only after a writer rebuild.
- **mcp**: both expose the same data; the MCP server's search tools see ingested chunks after
  the refresh.
- **intraday-writedown**: no interaction (the text tables never stream).

## Trade-offs

- Point the external ingestor at `INGEST_PORT`, never at the gateway. The listener accepts
  precomputed embeddings; it does not embed.
- One logical collection per deployment; a second name is rejected. This is not a tenant
  boundary.
- Every insert re-maps partitions on every HDB; batch inserts (hundreds of chunks) rather than
  one call per chunk.
- A later append is in place: an HDB that re-maps during it can see the partition mid-write
  (the first write of a date is a rename and has no such window).
- Deletion is an explicit error: content, vectors and indexes cannot be reconciled atomically
  here, so applications own that workflow (then `reload-hdb.sh --rebuild`).

## Testing

```bash
python3 components/doc-ingest/tests/run_e2e.py            # core + query-api + batch-ingest + dual-mode + doc-ingest
python3 components/doc-ingest/tests/run_e2e.py --scaled   # + query-scaling, 2 workers, VECTOR_HDB_COUNT=2
```

The suite exercises the full `.rag.*` contract with one-hot vectors (no model needed), checks
the partitions and the incremental index refresh, retrieves the ingested chunks through
`.api.searchVec` and (tokenizer permitting) `.api.searchTokens`, runs the PyKX wire-parity
client when a Python with pykx is available, restarts `INGEST` and checks the persisted
catalogue, and when scaled checks the fan-out to the worker HDBs.
`q tests/unit/run-unit.q -suite doc-ingest -q` covers the ownership claim, the start-up
refusal and the rename-then-append write path without a stack.

## Diagram

![doc-ingest](../../arch/doc-ingest.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c doc-ingest`.
