# Question tree — dual-mode search (unstructured data beside the tick tables)

Scope: attaching `dual-mode` (and, as the answers demand, `query-scaling`, `doc-ingest`, `gpu`,
`mcp`) to a Tick-X deployment. Derived from `components/dual-mode/component.env`,
`src/gw-ext.q`, `src/hdb-ext.q`, `src/catalog-ext.q`, `schemas/dual-mode-schemas.q`,
`config/catalog.q`, `components/{gpu,query-scaling,doc-ingest,mcp}/component.env` and the
component READMEs. Re-read those when a setting below looks stale; the files win.

Facts to look up before round 1 (never ask the user): `q` on PATH with `kx.ai` (`q -c "use
kx.ai"` style probe per the dual-mode README), `components/dual-mode/.venv` present and the model
cached (`scripts/prestage-models.sh`), `nvidia-smi` and a `kx.cuvs` conda env on the target host,
what `config/catalog.q` and the deployment `.env` already define, which components are attached.

Fixed by the architecture (state, do not ask): the text contract is two role tables, `content`
(one row per text record, `vectorID` list backfilled) and `vectors` (one row per chunk:
`denseVector` float32 of `EMBED_DIMS`, `tokens` bag), both hdb-only date partitions
(`catalog-ext.q`); indexes live on the HDB (`AIUROOT=<parent of HDB_DIR>/aiu/<procName>`);
`hnsw0` and `bm25` are always built on the vector writer; searches are `.api.searchVec` /
`.api.searchTokens` / `.api.listIndexes` on the GW; `.api.searchConfig[]` tells a client the
parameter mode. `dual-mode` requires `query-api` and `batch-ingest` (resolved automatically).

## Round 1 — frontier with no prerequisites

**Q1 Corpus and tables — how many distinct corpora will be searched, and do they need
separate vector tables?**
- One corpus (or several sources that can share one table, discriminated by `content.sourceType`
  / `sym` and a post-search `where`) → the shipped roles as-is, `SEARCH_PARAM_MODE=permissive`
  (default): a client with only a vector gets `table=vectors`, `index=hnsw0`.
- Several corpora that must be separate tables → `SEARCH_PARAM_MODE=strict` (every call names
  `table` and `index`; omission → `` `error`msg!("Missing required param: table|index";"") ``
  returned by the entry point, never a signal) and explicit role names
  in `config/catalog.q`: `.catalog.roles[`vectors]:`<table>` / `.catalog.roles[`content]:`<table>`
  set before `catalog-ext.q` runs, with a schema file defining tables of those names on
  `SCHEMA_DIR`. **Open item to record:** `hdb-ext.q` builds one index set per `.dm.vectors`
  (one role); a second vector table needs an extension — strict mode is what keeps clients
  honest until then.
- Renamed tables but one corpus → roles as above, mode stays permissive.
- Default: one corpus, shipped names, permissive. Setting: `SEARCH_PARAM_MODE`, catalog lines.

**Q2 Ingest path — how does text arrive: offline files, a live pipeline, or both?**
- Offline (PDF/CSV in batches, by date): `chunk-pdf.py` → `batch-load.sh -t content -d <date>`
  → `enrich.sh` (`embed_text.py`, `enrich-load.q`, `reload-hdb.sh`). Drives nothing beyond
  `dual-mode`; needs `DM_PYTHON` or `components/dual-mode/.venv`.
- Live push from a RAG pipeline speaking NVIDIA `.rag.*` q-IPC → add `doc-ingest` to `-c`;
  `INGEST_PORT` (5020), `INGEST_TOKENIZE` (Q5 decides), `INGEST_PYTHON` (pykx + transformers),
  `PYKX_Q` on server installs. Today's partition, writer-first refresh.
- Both → both; same model on both producers (Q3).
- Default: offline. Setting: `-c` list, `INGEST_*`.

**Q3 Embedding agreement — which model, dimension, metric and prefixes, and who else embeds?**
- Producer (`embed_text.py` or the external pipeline), query side (`embed_query.py`, the MCP
  server) and the index must agree; `doc-ingest.createCollection` rejects a mismatch, the HDB
  drops rows whose vector length differs. An asymmetric model needs `EMBED_PASSAGE_PREFIX` /
  `EMBED_QUERY_PREFIX` (e.g. `passage: ` / `query: `). Changing any of these later means
  re-enriching every date and `reload-hdb.sh --rebuild`.
- Offline hosts: weights cached by `scripts/prestage-models.sh`, `HF_HUB_OFFLINE=1`,
  `TRANSFORMERS_OFFLINE=1` (defaults).
- Default: `sentence-transformers/all-MiniLM-L6-v2`, `EMBED_DIMS=384`, `EMBED_METRIC=CS`, no
  prefixes. Setting: `EMBED_MODEL`, `EMBED_DIMS`, `EMBED_METRIC`, `EMBED_PASSAGE_PREFIX`,
  `EMBED_QUERY_PREFIX`, `HF_HUB_OFFLINE`, `TRANSFORMERS_OFFLINE`.

**Q4 Corpus size and growth — how many chunks now, how many per day, how long retained?**
- Sizing (dual-mode README "Cost"): a 384-dim float32 vector is 1.5 KB plus HNSW links, so
  budget about 2 GB of index RAM per million vectors per vector HDB (every HDB that holds the
  index holds a full copy); a full rebuild takes minutes per million vectors, incremental
  refresh appends per date. Dimension scales it linearly (768-dim ≈ 2×).
- Under ~1M vectors: library HNSW defaults. Above, or recall-sensitive: `EMBED_HNSW_M`,
  `EMBED_HNSW_EFC` (baked at build; change needs `--rebuild`), `EMBED_HNSW_EFSEARCH` (restart).
  Tens of millions or batch query throughput → consider the GPU branch (Q7).
- Default: < 1M, library defaults, one index copy. Setting: `EMBED_HNSW_*`, and the RAM line
  of the brief.

**Q7 GPU availability — is there an NVIDIA device with `kx.cuvs` on the serving host?** (a
fact you look up; ask only whether they *want* it used)
- No → nothing; `cagra0` is reported unavailable by name and `hnsw0`/`bm25` serve.
- Yes and wanted → add `gpu` to `-c` (requires dual-mode); `CUVS_ENABLE=1` (default once
  attached), `CUVS_HDB_COUNT` (serving HDBs, one graph copy in VRAM each — one GPU per copy),
  `CUVS_GPU_ID`, `CUVS_LIB_PATH` (directory of libcuvs.so), `CAGRA_INDEX_HOME` (sibling of
  `HDB_DIR`), `CUVS_INDEX_NAME=cagra0`, `CUVS_BUILD_ALGO` (IVF_PQ | nn_descent),
  `CUVS_INS_BATCH`, graph-degree knobs, `CUVS_SEARCH_*`. Clients pick it by `index=cagra0`;
  with query-scaling the router sends `searchVecGpu` only to `cuvsCapable` workers. Linux only.
- Default: not used. Setting: `-c gpu`, `CUVS_*`, `CAGRA_INDEX_HOME`.

**Q9 Platform — where does this run (macOS dev, Linux server), and are weights/libraries
reachable offline?** Drives: GPU possible only on Linux; REST pool `SO_REUSEPORT` balancing is
Linux; offline flags; `DM_PYTHON`/`INGEST_PYTHON` paths. Default: Linux target, macOS for the
harnesses.

## Round 2 — after Q1–Q4, Q7, Q9

**Q5 Which indexes and search kinds — dense only, BM25 too, hybrid?**
- `hnsw0` and `bm25` are both built from the enrichment output regardless (BM25 needs the token
  bags `embed_text.py` writes). Dense only: fine, `tokens` stay present. BM25/hybrid wanted with
  doc-ingest (Q2) → `INGEST_TOKENIZE=1` (default) so pushed chunks get token bags; `0` = dense-only
  for ingested documents. Hybrid fusion is client-side (`kdbx_hybrid_search` in the MCP server,
  or the client's own RRF over `searchVec` + `searchTokens`); the GW does not fuse.
- Default: dense + BM25, hybrid through the MCP tool if Q8 is yes. Setting: `INGEST_TOKENIZE`.

**Q6 Query concurrency and the writer/reader split — how many concurrent searches, and
should structured queries be isolated from them?**
- The core GW is synchronous: searches are served one at a time and share the HDB with
  structured queries. Fine for a demo or a single analyst.
- Concurrency or isolation → add `query-scaling` to `-c` with `-m N` workers (RA_SCALE); the
  deferred-sync GW and the router send `searchVec`/`searchTokens` only to `vectorCapable`
  workers. `VECTOR_HDB_COUNT` = how many worker HDBs hold the index (the first N; unset = every
  worker; default 1 = HDB_0 only). `INDEX_PER_HDB=0` (default): HDB_0 is the writer, the others
  load its persisted copy (one build, shared on disk); `INDEX_PER_HDB=1`: every vector HDB builds
  its own (N builds, N copies, no shared directory). RAM = Q4 figure × `VECTOR_HDB_COUNT`.
  Also `QR_PORT`, `REST_PORT`, `REST_GW_COUNT`, `PARALLEL_PORT_RANGE_START`, `REQ_TIMEOUT` (>
  `QUERY_TIMEOUT`), `MAX_QUEUE_DEPTH`.
- Default (production): `-m 2`, `VECTOR_HDB_COUNT=2`, `INDEX_PER_HDB=0`. Default (dev): no
  query-scaling.

**Q8 MCP exposure — will LLM clients (Claude, agents) query this through the MCP server?**
- Yes → add `mcp` to `-c` (requires query-api; search tools register when `.api.searchVec`
  exists); `MCP_HOST` (127.0.0.1, `0.0.0.0` for remote clients), `MCP_PORT` (8000),
  `MCP_TRANSPORT` (streamable-http | stdio), `MCP_TOON_OUTPUT`, `MCP_AUTOSTART`, `MCP_UV`,
  `EMBED_DEVICE` (cpu | cuda for the server's own query embedding). The server embeds with
  `EMBED_MODEL` (Q3) and always names table and index, so it is unaffected by Q1's mode; it reads
  `.api.searchConfig[]` if it wants to tell the model the defaults.
- No → q/IPC and REST clients call `.api.searchVec` directly; in strict mode they must pass
  `table` and `index`.
- Default: yes when the request mentions agents, RAG or Claude; otherwise no. Setting: `-c mcp`,
  `MCP_*`, `EMBED_DEVICE`.

**Q10 HNSW tuning (only if Q4 said large or recall-sensitive)** — `EMBED_HNSW_M` (16–64),
`EMBED_HNSW_EFC` (64–400), `EMBED_HNSW_EFSEARCH` (≥ n). Default: unset. Say that M/efC changes
need `reload-hdb.sh --rebuild`.

## Round 3 — acceptance (after the composition is settled)

**Q11 What proves it?** Offer the harness ladder that matches the `-c` list and ask for the
user's own acceptance check (a known question whose answer chunk must rank first; a latency or
concurrency figure):
- `python3 components/dual-mode/tests/run_e2e.py` — core + query-api + batch-ingest + dual-mode
  (`--strict` when Q1 chose strict; `--scaled` when Q6 attached query-scaling; `--keep` to inspect).
- `python3 components/mcp/tests/run_e2e.py --with-dual-mode` — when Q8 is yes.
- `python3 components/doc-ingest/tests/run_e2e.py` — when Q2 attached doc-ingest.
- `python3 components/gpu/tests/run_e2e.py` (and `tests/vbench/bench-cagra.q`) on the GPU host —
  when Q7 attached gpu.
- `python3 tests/oracle/run_oracle.py [--with-mcp]` — the reference's own suites against the
  composed stack (honours `SEARCH_PARAM_MODE`).
- `python3 -m unittest discover -s tests` — component contract.
- Operator check after `startup.sh`: `.api.listIndexes[]` shows `hnsw0`/`bm25` (and `cagra0`),
  `.api.searchConfig[]` shows the chosen mode, `monitor.sh status` shows every vector HDB
  `vectorCapable`.

**Q12 Anything assumed?** Read back every default accepted silently (mode, model, size band,
no GPU, no MCP) and ask for a final yes.

## Brief template for this scope

```
-c dual-mode[,query-scaling][,doc-ingest][,gpu][,mcp]          # query-api, batch-ingest resolve automatically
export SEARCH_PARAM_MODE=permissive|strict                      # Q1
export EMBED_MODEL=... EMBED_DIMS=... EMBED_METRIC=CS|L2|IP      # Q3 (+ EMBED_*_PREFIX for asymmetric models)
export EMBED_HNSW_M= EMBED_HNSW_EFC= EMBED_HNSW_EFSEARCH=        # Q4/Q10, only when chosen
export VECTOR_HDB_COUNT=N INDEX_PER_HDB=0|1                      # Q6 (with query-scaling; -m N on startup.sh)
export INGEST_PORT= INGEST_TOKENIZE=1|0 INGEST_PYTHON=           # Q2/Q5 (with doc-ingest)
export CUVS_HDB_COUNT= CUVS_GPU_ID= CUVS_LIB_PATH= CAGRA_INDEX_HOME=   # Q7 (with gpu)
export MCP_HOST= MCP_PORT= MCP_TRANSPORT= EMBED_DEVICE=          # Q8 (with mcp)
# catalog: .catalog.roles[`vectors]:`<table>; .catalog.roles[`content]:`<table>   # Q1, only when renamed
# RAM line: <vectors> x <dims> x 4 B x ~1.3 (links) x VECTOR_HDB_COUNT (+ VRAM per CUVS_HDB_COUNT)
```
