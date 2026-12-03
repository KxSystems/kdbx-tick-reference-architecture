# KDB-X Tick Reference Architecture: Core and Pluggable Components

Status: the vision and inventory written on 2026-10-14 and the decisions of 2026-10-22. The
core and the nine components have since been built (core 1.2.0; every component harness green
on macOS, the Linux pass and CAGRA on the L4 recorded in `reports/`); the progress log in
[IMPLEMENTATION.md](IMPLEMENTATION.md) records what landed and when, and §5.2 and §7 below are
kept current. The inventories in §2 and §3 describe the sources as they were measured and are
left as written.

## 1. The pivot

The repository was built as a ladder of ever-larger stacks: `tick/` (the base), then
`tick-x/` (base plus intraday writedown), with a third rung (query scaling, dual-mode
search) maintained as its own repository. Each rung copied the one below it and edited
the copies. That gave readers a complete, runnable system at every rung, but it meant
every fix had to be made in several places, every rung had to carry every feature of the
rung below, and a user who wanted intraday writedown without query scaling, or vector
search without intraday writedown, had no path.

The new model has one core and a set of **pluggable components**:

- **Core** is a hardened, bulletproof basic tick architecture: TP, RDB, HDB, FH, RTE and a
  synchronous GW, with the shared runtime utilities, lifecycle scripts, tests and
  diagram. It is complete and useful on its own and is the only thing a component may
  assume exists.
- **A component** is a self-contained directory that attaches to the core and extends it
  along one axis. It owns its own processes, its own additions to core processes, its own
  env fragment, scripts, tests, README and diagram. A component never requires another
  component to function unless the dependency is declared, and the declared dependency
  graph is a tree with the core at the root.
- **The dual-mode repository** (`~/Git/reference-architectures/dual-mode-reference-architecture`)
  is left untouched and becomes the worked example of the fully composed system: core
  plus every component attached at once. Nothing in it is edited; it is the target we
  are decomposing.

The user-visible promise is: start the core, then attach the components you need, in any
supported combination, and the result behaves as the corresponding slice of the
dual-mode reference.

## 2. Inventory A: what `tick-x/` adds to `tick/`

Measured by `diff` between the two directories (2026-10-14, branch `main`):

| File | Delta | What changed |
| --- | --- | --- |
| `src/rdb.q` | 122 → 271 lines | Role flip from "ingest + serve + EOD" to **writedown role**: periodic `.rdb.flush` writes rows older than `now - FLUSH_INTV_MIN` to `<IDB_DIR>/today/<i>/<table>/`, drops them, persists a watermark atomically, signals IDB; `.u.end` becomes final flush + sorted `p#sym` merge of int-partitions into the HDB date partition; `.rdb.applyWatermark` after replay prevents re-flush; flush cutoff on the TP's local clock (`.z.P` time of day, floored at midnight), never UTC. |
| `src/chainedrdb.q` | new, 165 lines | **Query-role RDB**: parallel TP subscriber, registers via `.u.regShed`, sheds `time < W` on `.rdb.shedTo` push and a periodic backstop, `.u.end` clears memory only. |
| `src/idb.q` | new, 76 lines | **Intraday DB**: loads schemas, `cd`s to HDB root for the sym domain, `.idb.reload[]` razes `today/<i>/<table>` slices into memory; called by the RDB after each flush and at EOD. |
| `src/u.q` | 60 → 78 lines | TP gains `shedSubs`, `.u.regShed`, `.u.broadcastWatermark` and `.z.pc` cleanup of shed subscribers. This is the only change to the tickerplant's pub/sub core. |
| `src/gw.q` | 129 → 150 lines | Third tier: `IDB_` target, `.kxgw.getIDB`, `` `idb `` target, `` `both `` replaced by `` `all `` returning `` `rdb`idb`hdb! ``. |
| `src/hdb.q`, `tick.q`, `fh.q`, `rte.q`, `client.q`, `utils/main.q` | path prefix only | Every `tick/` load path becomes `tick-x/`. No behavioural change. |
| `scripts/startup.sh`, `restart.sh` | +30, +23 lines | Launch IDB (before RDB), CHAINED_RDB, pass `-idbDir -idbPort -flushIntvMin`; GW's `-rdbPort` points at `CHAINED_RDB_PORT`. |
| `tests/*` | 2 to 22 lines | `` `both `` → `` `all ``, path prefixes. |
| `samples/sample_env` | shared | `IDB_DIR`, `IDB_PORT`, `CHAINED_RDB_PORT`, `FLUSH_INTV_MIN` already live there and are ignored by base tick. |
| `samples/analytics/*.q` | shared | Already carry `/<table>/idb` endpoints, which return an error dict on base tick. |

Two consequences for the decomposition:

1. The intraday writedown feature is **almost entirely additive**: two new processes, one
   RDB role change, 12 lines in the TP and 21 in the GW. It is a natural first component.
2. The `tick/` → `tick-x/` prefix churn (hard-coded `system"l tick/utils/main.q"` in every
   file) is the single biggest obstacle to pluggability and must be removed from the core
   before any component can load core files from its own directory.

## 3. Inventory B: what the dual-mode reference contains

The dual-mode repository carries the whole system in one `dual-mode/` configuration plus
optional top-level integrations. Its launch script already recognises three launch
modules (`realtime`, `query`, `ingest`), which is a partial precedent for the component
model, but the modules share one `src/` and one `utils/main.q`, and the GW, HDB and RDB
each contain the behaviour of every module behind flags. The table below groups every
file by the component it will belong to.

### 3.1 Core (maps onto today's `tick/`)

| Area | dual-mode files | Notes |
| --- | --- | --- |
| Tickerplant | `src/tick.q`, `src/u.q` | kdb-tick with `-noPersist`, the RDB registry `.u.RDB_CONNECTIONS` (role, end-of-day priority, readiness, leader flag; `.u.regRDB`, `.u.rdbReady`, `.u.eodAck` for an electing extension to wrap), Prometheus collectors. |
| RDB | `src/r.q` (leader role, `MAIN_FLAG`) | Catalog-driven subscription list, tolerant `upd`, EOD restricted to tables with rows or missing partitions (`.rdb.i.eodTables`), trapped tplog replay (`.rdb.replayOk`), `-noPersist`; the leader action `.rdb.eod`, the follower action `.rdb.eodClear`, and the fenced entry `.u.endAs` that holds the closing day (`.rdb.held`) until the leader confirms. |
| HDB | `src/hdb.q` lines 1–12 and 455–640 (no `-buildIndex`) | `.hdb.reload`/`.hdb.refresh`, `-T` disarm/restore with `.z.pc` safety net, `.db.execAsync`, metrics. |
| FH | `src/fh.q` + `samples/data/fh-analytics/publish-trade.q` | Loads a directory of `.fh.upsert.*` publishers; `.Q.trp`-protected timer; FH_TIMER default guard. |
| RTE | `src/rte.q` | `<X>Raw` → `<X>` convention with `.rte.enrich.<table>` hook from `RTE_ENRICH_FILE`. Tick's RTE instead has a registration API (`.rte.addEnrichment/.rte.addSubscription/.rte.pub`). Both are valid; see §6. |
| Utilities | `utils/main.q`, `logging.q`, `timer.q`, `metrics.q`, `wait-ready.q` (generic part) | `.tls.dial`/`TLS_MODE`/`TLS_HOST`, `.cli.host`, `.main.loadDir` fail-loud loader, protected `.z.ts`, `LOG_STDOUT`/`LOG_FILE`, `/metrics /health /ready` on the process port. |
| Scripts | `scripts/startup.sh` (verification passes), `shutdown.sh` (user-scoped, watchdog pause flag), `restart.sh`, `monitor.sh` (watchdog with lock and pause file), `rotate-logs.sh`, `fh-timer.sh`, `makeCerts.sh` | All currently Linux-only (`/proc`, `grep -P`). |
| Tests | `tests/run_smoke.py` (isolated ephemeral stack), `tests/qa/*` | Harness pattern is generic; its checks are dual-mode specific. |

### 3.2 Query scaling (the `query` launch module)

| Piece | Files | Mechanics |
| --- | --- | --- |
| Query router | `src/qr.q` | `WORKERS` registry keyed by handle, FIFO `QUEUE`, `MAX_PER_WORKER=1`, `MAX_QUEUE_DEPTH` backpressure, round-robin over eligible workers, `.qr.canServe[target;vc;cc]` capability routing, `.qr.complete` drains the queue, 60 s inflight reset, `.qr.dequeue` on timeout or cancel. |
| Deferred-sync gateway | `src/gw.q` | `REQUESTS` table, `-30!` suspend/resume, `.kxgw.query/.kxgw.callback/.kxgw.cancel`, `REQ_TIMEOUT` sweep, fail-all-inflight on QR loss, QR reconnect timer, `.kxgw.targets` allowlist. |
| Query processor | `src/qp.q` | Registers with QR, opens its paired RDB and HDB, executes `` `rdb/`hdb `` or fans out `` `both `` via `.db.execAsync` + `.qp.collectResult`, callbacks to GW with `.qp.sendResult`, 5 s capability re-probe and re-register. |
| Read replicas | `src/r.q` follower role (`RDB_N`), `src/hdb.q` data-only (`HDB_N`) | Followers register at end-of-day priority 100 (the core RDB at 0) in `.u.RDB_CONNECTIONS`; the TP elects the leader by priority among the replayed RDBs and fences end of day (`.u.endAs`, confirmed by `.u.eodAck`); the leader broadcasts `\l .` to every `-hdbPort` peer at EOD; `.rdb.addHdb` + `utils/add-hdb-peer.q` widen the list at runtime. |
| REST adapter pool | `src/rest-gw.q`, `samples/analytics/*.q` | N processes on `-p rp,PORT` (SO_REUSEPORT), kx.rest, each endpoint calls `.restgw.query` → GW sync IPC. Same `.endpoints` registration format as tick's GW. |
| Scripts | `scripts/scale.sh` (triplets and REST_GWs up/down/to/status), `restart.sh` (triplet names), `monitor.sh` (topology from `-m`), `utils/wait-ready.q` | Port scheme `PARALLEL_PORT_RANGE_START + 3i (+1, +2)`. |
| Tests | `tests/api-test.q` (72 checks), `tests/load-test.sh`, `tests/client.q`, `tests/rest-test.q` | |
| Env | `QR_PORT`, `GW_PORT`, `REST_PORT`, `REST_GW_COUNT`, `PARALLEL_PORT_RANGE_START`, `QUERY_TIMEOUT`, `REQ_TIMEOUT`, `MAX_QUEUE_DEPTH` | |

### 3.3 Structured query API and deployment catalog

| Piece | Files | Mechanics |
| --- | --- | --- |
| API layer | `src/api.q` (1010 lines), `src/api-cmp.q` | `.api.query` builds validated functional selects from `table/target/where/by/aggs/cols`; `.api.qsql` parse-tree allowlist (`.api.qsqlCheck`); `.api.meta`; virtual `date` column for partitioned tables; heavy-column exclusion; `.api.castFilterValues`. Loaded by the GW after schemas. `.api.compareWindows` exists but is never loaded (see defect D3). |
| Catalog | `config/catalog.q`, `utils/catalog.q` | `.catalog.placement` (table → allowed tiers), `.catalog.partitioned`, `.catalog.streaming`, `.catalog.contentTable/vectorTable` roles, `.catalog.allowed[t;target]`; validated at load, read by `api.q`, `r.q`, `hdb.q`, `batch.q`, `enrich-load.q`, `ingest.q` and the MCP server. **Moves to the core** as a mandatory file (§9.4); the content/vector roles become `.catalog.roles` keys required by the dual-mode component. |
| Tests | `tests/qsql-security-test.q` (standalone), `tests/test_catalog.py` | |

The API layer is what MCP talks to (`.api.query`, `.api.qsql`, `.api.meta`,
`.api.listIndexes`, `.api.searchVec`, `.api.searchTokens`, `.api.tables`, `.api.schema`,
`.api.partitionedTables`). It is independent of query scaling: every function ends in
`.kxgw.query[...]`, which the core sync GW also provides.

### 3.4 Batch ingest

| Piece | Files | Mechanics |
| --- | --- | --- |
| Loader | `src/batch.q`, `utils/hdbwrite.q` | One-shot q process: schema-driven CSV/TXT/Parquet typing, `-colMap`, `-sym`/`-symCol`, append/overwrite, chunked reads, shared splay primitives (`.Q.en`, `sym xasc`, `p#`) matching the EOD layout. |
| Scripts | `scripts/batch-load.sh`, `gen-and-load.sh`, `reload-hdb.sh` + `utils/reload-hdb-helper.q`, `houseclean-data.sh`, `src/gen-sample-data.q` + `samples/data/sample-generators.q` | `reload-hdb.sh` is writer-first and `-T`-aware; `batch-load.sh` reloads every running HDB. |
| Container | `containerization/scripts/batch-entrypoint.sh`, compose profile `batch`, Helm `jobs/batch-load.yaml` | |

Depends only on the core HDB's `.hdb.reload`.

### 3.5 Dual-mode (structured and unstructured data in one database)

| Piece | Files | Mechanics |
| --- | --- | --- |
| Content contract | `samples/schemas/sample-schemas.q` (`content`, `vectors`, `annotations`), `docs/source-contracts.md` | Opaque string `sourceID/recordID/vectorID`, `denseVector` + sparse `tokens`, `sourceType`, provenance. |
| Index build and serve | `src/hdb.q` lines 13–454 (gated by `-buildIndex 1`), `utils/ai_utilities.q` (6485 lines, vendored, `kx.ai`) | HNSW `hnsw0` via `.aiu` (M/efC/efSearch env), BM25 via `.ai.bm25`, writer/reader split (`-vectorWriter 1`, `AIUROOT` sibling dir, readers symlink `default/`), `.hdb.aiu.loadOrBuild/loadShared/addIncremental`, `.hdb.vectorCapable[]`, `.hdb.indexList[]`, incremental vs full refresh. |
| Search API | `src/api.q` `.api.searchVec/.api.searchTokens/.api.listIndexes` | Validate `vector`/`tokens`/`table`/`index`/`k`/`where`; dispatch with target `` `searchVec/`searchTokens ``. |
| Capability routing | `qr.q` `vectorCapable`, `qp.q` `.qp.probeCapability`, `utils/wait-ready.q` | Only when query scaling is also attached. |
| Embedding pipeline | `scripts/embed_text.py` (536 lines), `embed_query.py`, `enrich.sh`, `enrich-batch.sh`, `src/enrich-load.q`, `prestage-models.sh`, `pyproject.toml`/`uv.lock` | sentence-transformers, `--fake`, `--group-col`, Matryoshka dims, manifest mode for one model load across dates, `(sourceID,recordID,vectorID)` map and positional backfill. |
| Tests | `tests/vector-search.q`, `hnsw-verify.q`, `recall-eval.q`, `vbench/` (HNSW), `test_embed_text.py`, `benchmark-samples.q` | |
| Env | `AIU_LIB`, `EMBED_MODEL/DIMS/METRIC`, `EMBED_HNSW_*`, `VECTOR_HDB_COUNT`, `INDEX_PER_HDB`, `RELOAD_CONCURRENCY`, `RELOAD_STAGGER_SECS`, `EMBED_PASSAGE_PREFIX`, `XDG_CACHE_HOME` | |

Depends on batch ingest for the content partitions and on the structured API for the
search entry points. Does **not** depend on query scaling: with the core GW, a
`` `searchVec `` target dispatches straight to the single HDB.

### 3.6 Document ingest listener (RAG protocol adapter)

| Piece | Files | Mechanics |
| --- | --- | --- |
| Listener | `src/ingest.q` (409 lines) | NVIDIA `.rag.*` q-IPC protocol (`createCollection`, `insert`, `search`, `listCollections`, explicit errors for unsupported ops), tokenize-on-write via `pykx.q` + transformers, writes content then vectors through `hdbwrite.q`, fans `.hdb.ingestRefresh` to every `-hdbPort`. |
| Tests | `tests/ingest-test.q` (19 checks), `tests/ingest-parity.py` | |
| Container | `Dockerfile.ingest`, compose profile `ingest`, Helm `ingest.yaml`, `ingestCron` | |
| Env | `INGEST_PORT`, `INGEST_TOKENIZE` | |

Depends on dual-mode (content and vector roles, index refresh).

### 3.7 GPU acceleration

| Piece | Files | Mechanics |
| --- | --- | --- |
| CAGRA index | `src/hdb-cuvs.q` (443 lines) | Loaded only when `-buildIndex 1` and `-cuvsServe 1` and `CUVS_ENABLE=1`; second selectable dense index `cagra0`; build-once-persist to `CAGRA_INDEX_HOME`, lazy VRAM load, duplicate-vector collapse with posting lists, `.hdb.cuvsCapable[]`. |
| Routing | `qr.q` `cuvsCapable`, `qp.q` `CUVS_INDEX_NAME`, `api.q` `.api.cuvsIndexName` retargets `` `searchVec `` to `` `searchVecGpu `` | Only when query scaling is attached. |
| Scripts | `scripts/cuvs-env.sh` (per-process `LD_LIBRARY_PATH`), startup OMP pinning for the designated HDB | |
| Tests | `tests/cuvs-*.q`, `gpu-benchmark.q` (kx.gpu), `cpu-vs-gpu/`, `vbench/bench-cagra.q` | |
| Container | `Dockerfile.gpu`, `docker-compose.gpu.yaml`, `k8s/gpu/`, Helm `values-gpu-*.yaml`, `cuvs` values block | |
| Env | `CUVS_ENABLE`, `CUVS_HDB_COUNT`, `CAGRA_INDEX_HOME`, `CUVS_LIB_PATH`, `CUVS_GPU_ID`, `CUVS_INDEX_NAME`, `CUVS_BUILD_ALGO`, `CUVS_INS_BATCH`, `CUVS_GRAPH_DEGREE`, `CUVS_INT_GRAPH_DEGREE`, `CUVS_NN_DESCENT_NITER`, `CUVS_OMP_*` | |

Depends on dual-mode. The `kx.gpu` benchmarks under `cpu-vs-gpu/` are structured-query
GPU acceleration and stand on their own against the core HDB.

### 3.8 MCP interface

| Piece | Files | Mechanics |
| --- | --- | --- |
| Server | `kdb-x-mcp-server/` (10 `kdbx_*` tools, `kdbx://schemas` live resource, query guidance, TOON output, NIM bridge) | Python, `uv`, pykx IPC to the GW port; embeds query text locally with the same model as ingestion. |
| Scripts | `scripts/mcp.sh` start/status/stop | |
| Tests | `mcp-tests/test_client.py` | |
| Container | `Dockerfile.mcp`, compose `mcp`, Helm `mcp` block | |

Depends on the structured API for `kdbx_query/meta/run_q_sql_query`; the search tools
additionally depend on dual-mode.

### 3.9 Deployment templates (cross-cutting)

`containerization/`: Dockerfiles (CPU, GPU, enrich, ingest, MCP), Compose with `ingest`,
`batch`, `enrich` profiles and a GPU overlay, flat k8s manifests, Helm chart (17
templates, 6 values overlays, `tripletCount`, `vectorHdbCount`, `cuvs`, `ingest`,
`batchLoad`, `enrichJob`, `mcp`, `restGw`, observability dashboard and rules), AWS
Terraform. These compose per component and are treated as an optional top-level layer,
not a component in their own right.

### 3.10 Documentation

`docs/api.md`, `ingestion.md`, `operations.md`, `source-contracts.md`, `validation.md`,
`portability.md`, `functionality-report.md`, two ADRs; `arch/dual-mode.drawio(.png)`.
About 9,100 words. The bmo-ai origin's 186,000-word design and operations corpus (error
contract, reconnection table, runbook, DR, capacity method) was not carried; see the
comparison report in the dual-mode repository's `app/analysis-2026-10-13/`.

## 4. Target repository layout

```
kdbx-tick-reference-architecture/
├── ARCHITECTURE.md              # this document
├── IMPLEMENTATION.md            # change list to realise it
├── CLAUDE.md                    # working rules (diagram style, repo rules)
├── README.md                    # entry point: pick core, attach components
├── arch/                        # rendered .drawio.png per core, per component, composed; base/core.drawio + compose.sh
├── config/                      # catalog.q (required deployment catalog) for the shipped samples
├── samples/                     # shared schemas, analytics, enrichments, data, sample_env fragments
│   ├── env/                     # core.env + one <component>.env fragment each
│   └── ...
├── core/                        # the hardened basic tick architecture (today's tick/)
│   ├── README.md
│   ├── src/        tick.q u.q rdb.q hdb.q fh.q rte.q gw.q client.q
│   ├── utils/      main.q catalog.q catalog-gen.q part.q logging.q timer.q metrics.q tls.q hooks.q sub.q
│   ├── scripts/    startup.sh shutdown.sh restart.sh monitor.sh rotate-logs.sh fh-timer.sh lib/
│   └── tests/      api-test.q rest-test.q e2e-test.q
└── components/
    ├── intraday-writedown/      # WDB (the standalone saver), IDB, idb tier, query-role RDB
    ├── query-scaling/           # QR, QP, deferred-sync GW, read replicas, REST_GW pool
    ├── query-api/               # .api.* structured/qsql API + deployment catalog
    ├── batch-ingest/            # batch.q, hdbwrite.q, loaders, reload-hdb
    ├── dual-mode/               # content/vectors contract, HNSW/BM25 indexes, embedding pipeline, search API
    ├── doc-ingest/              # .rag.* listener
    ├── gpu/                     # cuVS CAGRA index + capability routing + kx.gpu benchmarks
    ├── mcp/                     # kdb-x-mcp-server + mcp.sh
    └── deploy/                  # Docker, Compose, Helm, k8s, Terraform, composed per component
```

Every component directory has the same shape as the core: `README.md`, `src/`, `scripts/`,
`tests/`, `arch/fragment.drawio`, optionally `utils/`, plus a `component.env` fragment
and a `component.q` manifest. `tick/` and `tick-x/` are retained during the transition and removed when
`core/` + `components/intraday-writedown/` reproduce `tick-x/` end to end.

## 5. The component contract

A component is attachable when it satisfies all of the following.

### 5.1 Manifest

`components/<name>/component.q` declares, as data:

```q
.comp.name:`intraday-writedown;
.comp.requires:`symbol$();                         / other components it needs (tree, rooted at core)
.comp.processes:`IDB`WDB;                          / processes it launches
.comp.overrides:`symbol$();                        / core processes whose script it replaces
.comp.extends:`TP`RDB`GW;                          / core processes it adds code to (via hooks)
.comp.env:`IDB_DIR`IDB_PORT`WDB_PORT`FLUSH_INTV_MIN`RDB_EOD_HOLD_MAX_MB`WDB_SAVER_TIMEOUT_MS`WDB_SAVER_BUSY_TIMEOUT_MS`WDB_REPLAY_CHUNK_ROWS;
.comp.tiers:enlist `idb;                           / GW query tiers it registers
.comp.version:"0.4.0";                             / the component's own semver
.comp.core:"1.5.0";                                / minimum core/VERSION; MAJOR must match
.comp.modules:`symbol$();                          / KDB-X modules it loads beyond the core's
.comp.writers:enlist `wdb;                         / writer roles it brings (core 1.5)
.comp.owns:enlist `wdb.persisted;                  / the tables those roles own, <role>.<selector>
```

Twelve fields in all. The last two (core 1.5) declare storage ownership: `writers` lists the
roles of the component's processes that write HDB partitions, and `owns` lists what each role
owns as `<role>.<selector>`, where a selector is `persisted` (the streamed and partitioned
tables), `rest` (every partitioned table no other claim covers), a key of `.catalog.roles` or
a table name. Both are `` `symbol$() `` for a component that brings no writer. They are
declarations for readers and tests: the claim that takes effect is the matching
`.catalog.claim[role;selector;by]` line in the component's `src/catalog-ext.q`, loaded early in
every process (`ra_add_ext ALL`), and `tests/unit/manifests-test.q` asserts the two agree. See
§9.6.

The manifest is data, not a q script: a hyphenated name (`` `batch-ingest ``) is a bare symbol literal
that q would parse as a subtraction, so it is never loaded with `\l`. It is read line by line by the
launcher (`ra_manifest_field`, sed; it reads only `core`, `requires` and `modules`), by
`tests/test_components.py` and by `tests/unit/manifests-test.q` (which rewrites `` `a-b `` to `` `$"a-b" `` before evaluating a value). Decision of 2026-11-17: keep this form.

The manifest is read by the core launcher to order startup, by the core GW to register
tiers, and by the docs/test tooling to check that nothing undeclared is touched.

`version`, `core` and `modules` version the contract. `core/VERSION` (semver, exposed to every process
as `.ra.coreVersion`) is bumped on a MAJOR when a hook, manifest field or launcher function
in §5.2 changes incompatibly, on a MINOR when one is added. `.comp.core` is the minimum core a
component was built against: the launcher (`ra_add_component`) refuses to attach a component
whose `.comp.core` MAJOR differs from `core/VERSION`, before any process starts. `.comp.version`
is the component's own release number. `.comp.modules` lists the KDB-X modules the component
`use`s or loads itself (`kx.ai`, `kx.rest`, `kx.gpu`, `kx.cuvs`, ...; empty when it needs only
what the core loads, `kx.log` and `kx.rest`). Only KX-shipped `kx.*` modules may be declared:
the dependency rule is that a component depends on the KDB-X runtime and the core, never on a
third-party module tree. The launcher checks each declared module is installed under the
module roots q searches (`$QPATH`, `$QHOME/mod/kx`, `~/.kx/mod/kx`) as a `<name>/` directory
or a bare `<name>.*` file (`gpu.li64.so`) and fails fast otherwise; `RA_SKIP_MODULE_CHECK=1`
skips that check on hosts that will not run the module. `tests/test_components.py` asserts the
fields are well-formed and that every `use\`kx.*` in a component's sources is declared.

### 5.2 Attachment points in the core

The core exposes a small number of **hooks**. A component only ever attaches through
them; it never edits a core file.

| Core process | Hook | Used by |
| --- | --- | --- |
| All | `-ext <file> [<file> ...]` CLI arg: extension files loaded after the core script's definitions, before the final `system"t"` | every component |
| All | `.timer.funcs[`name]` (exists today), protected `.z.ts` | every component |
| All | `.hooks.pc[`name]:{[h] ...}` chain so `.z.pc` can be extended without being replaced | TP shed subscribers, TP RDB election on close, HDB `-T` restore |
| All | `.metrics.collectors[`name]` (exists in dual-mode) | every component |
| All (`sub.q`) | the shared TP subscriber (core 1.4.0): `.sub.add[name;opts]` (tables, syms, handler, replay `log`/`none`/`custom`, reset, onEnd, onConnect/onDisconnect, required, maxRetries, connect), `.sub.extend[name;table;syms]`, `.sub.remove[name]`, `.sub.status[]`, `.sub.h[name]`, `.sub.connect` / `.sub.reconnect`; one `.hooks.pc` and one `.timer.funcs` entry for every subscription, the root `upd` routed by subscription, `.u.end` chained to each `onEnd`, the `sub_*` metrics | RTE (replay `none`); a component's stateful process (`core/tests/fixtures/sub-fixture.q` is the model). The RDB roles keep their own connect and `.u.rep` for now |
| TP (`u.q`) | `.u.hooks.sub`, `.u.hooks.pc`, generic `.u.broadcast[fn;args;handles]`; `.u.eodOwner` (core 1.5: `` `rdb `` by default, `` `saver `` when a component's saver process owns the end-of-day save, read as ``@[value;`.u.eodOwner;`rdb]``); `.u.subInfo[procName;spec]`, which a TP extension may define to answer inside every RDB's connect handshake | intraday-writedown (sets `` `saver ``; the saver registry `.u.wdb.*`, the cut relay, `.u.subInfo`), query-scaling (`RDB_CONNECTIONS`; elects nobody in saver mode) |
| RDB | role flag `-role leader|follower|query|<component-defined>` (`query`, core 1.5: a query-only RDB under a standalone saver, never elected); end-of-day priority `-eodPriority` / `.rdb.eodPriority` (core 1.3.0); `.rdb.eod` (the leader action, replaceable), `.rdb.eodClear` (the follower action), `.rdb.eodHold` (the hold under a fencing TP, wrappable), `.rdb.eodPast` (a closed day this RDB never held), `.rdb.hooks.afterReplay`, `.rdb.hooks.eod`, `.rdb.addHdb` (any role, announced to the TP), `.rdb.fillPartitions[root]` (core 1.2.0: a replacement EOD completes every partition before the reload signals), `.rdb.eodFailed`, `.rdb.tpDate`, `.rdb.held` / `.rdb.eodConfirmed`, `.u.endAs`; `.rdb.tpInfo` (core 1.5: the handshake's sixth element, what the TP's `.u.subInfo` returned, set before the replay) and a wrappable `.u.rep` | intraday-writedown (`rdb-query.q`: counting replay, shed on the saver's cuts, capped hold, refusing `.rdb.eod`), query-scaling (follower at 100, the election and the fenced end of day on the TP, HDB-list union on promotion) |
| HDB | `.hdb.reload[]`/`.hdb.refresh[]` (exist), `.hdb.hooks.afterLoad`, `.hdb.capabilities` dictionary (`vectorCapable`, `cuvsCapable`, ...), `.hdb.indexList` default empty | dual-mode, gpu, batch-ingest |
| GW | **tier registry** `.kxgw.tiers` (`` `rdb`hdb `` by default; a component adds `` `idb ``), `` `all `` fan-out over every registered tier (see §9.3), **target registry** `.kxgw.addTarget[target;handler]` (GW-local: the handler runs in the GW under every dispatch strategy) and `.kxgw.addRoutedTarget[target;handler]` (routed: the synchronous strategy runs the handler; a dispatch-replacing component sends the target to its workers, which must hold an executor — query-scaling's `.qp.handlers`), **dispatch strategy** `.kxgw.dispatch` (sync default; query-scaling replaces it with the deferred-sync/QR path and keeps GW-local handlers running in the GW), **continuation** `.kxgw.queryThen[target;query;cb]` with its strategy `.kxgw.dispatchThen` and marker `.kxgw.deferred` / `.kxgw.isDeferred` (core 1.2.0: a GW-local handler composes on a tier result without blocking a deferring GW), **entry-point registry** `.kxgw.addEntryPoint[name]` / `.kxgw.entryPoints` (a deferring strategy suspends a client's sync message only when it is a direct call of a registered entry point; everything else runs synchronously so it keeps its own value), `.kxgw.targets` allowlist | intraday-writedown, query-scaling, query-api, dual-mode, gpu, mcp (direct entry-point calls) |
| Catalog | `config/catalog.q` (mandatory, see §9.4): `.catalog.tiers` appended by tier-adding components, `.catalog.validators` for component rules, `.catalog.roles` for component table roles; `.catalog.claim[role;selector;by]`, `.catalog.owner[table]`, `.catalog.owned[role]`, `.catalog.owners` (core 1.5: one owning writer role per partitioned table, §9.6) | intraday-writedown, dual-mode, doc-ingest |
| Writers (`part.q`) | the partition primitives every writer shares (core 1.5, loaded in every process): `.part.setRole`, `.part.check`, `.part.begin` / `.part.touch` / `.part.end` / `.part.abort` / `.part.write` (build aside, commit by rename), `.part.stub` / `.part.fill` / `.part.sweep`, `.part.close` / `.part.closure` / `.part.closed` / `.part.complete` / `.part.closedDates` (the closure record), `.part.isOpen`, `.part.owner` / `.part.isStub` (the markers), `.part.ensureSym`, `.part.migrate` | the core RDB, intraday-writedown (WDB), batch-ingest (`hdbwrite.q`, and through it doc-ingest and dual-mode's loader) |
| FH | `.fh.upsert.*` namespace loaded from `FH_ANALYTIC_DIR` | samples only |
| RTE | registration API (`.rte.addEnrichment/.rte.addSubscription/.rte.pub`) and the `<X>Raw` → `.rte.enrich.<X>` convention, both supported | samples only |
| Scripts | `core/scripts/lib/launch.sh` functions (`launch_q`, `ra_add_ext`, `ra_proc_pids`, `ra_kill`, `ra_wait_port`, `ra_read_topology`), component `scripts/hooks.sh` providing `comp_<name>_env`, `pre_core`, `core_args`, `core_env`, `start`, `processes`, `port`, `owns`, `restart`, `verify`, `stop`, `scales`, `topology` (CONTRIBUTING.md §2.6) | every component |

### 5.3 Self-containment rules

- Every q load path is resolved from `$RA_HOME` (the repository root, exported by the
  env file and defaulting to the launch directory) and the component's own directory,
  never from a hard-coded `tick/` or `dual-mode/` prefix.
- A component's env fragment declares only its own variables, with defaults, and is
  composed by the launcher after `core.env`.
- A component's tests run against **core + this component + its declared dependencies**
  and nothing else. They must pass in that configuration.
- A component's README documents: what it adds, which hooks it uses, how to attach it,
  how to detach it, and what its trade-offs are (the `tick-x/README.md` "Trade-offs"
  section is the model).
- A component ships `arch/fragment.drawio` (its added cells and edges to core cell IDs)
  from which `arch/compose.sh` renders its `arch/<name>.drawio.png` in the repo's sketch
  style and composes it into any custom-stack diagram (see §9.5).
- A component that adds a query tier appends it to `.catalog.tiers`; a component that
  needs named table roles declares the required keys of `.catalog.roles` and registers a
  validator in `.catalog.validators` (see §9.4).
- A component whose process writes HDB partitions states a writer role (`.part.setRole`),
  claims the tables that role owns (`.catalog.claim` in `src/catalog-ext.q`, mirrored in the
  manifest's `writers` and `owns`) and writes only through `core/utils/part.q`: built aside,
  committed by rename, never a table directory created at a live path (see §9.6).

### 5.4 Composition

```
./core/scripts/startup.sh -e .env                                  # core only
./core/scripts/startup.sh -e .env -c intraday-writedown            # tick-x equivalent
./core/scripts/startup.sh -e .env -c query-scaling -m 2            # core + QR/QP triplets
./core/scripts/startup.sh -e .env -c query-api,batch-ingest,dual-mode,mcp
./core/scripts/startup.sh -e .env -c all -m 2                      # the dual-mode reference
```

The launcher reads each manifest, checks `requires`, orders processes (core first, then
components in dependency order, within a component in declared order), starts them with
the composed env and the right `-ext` lists, and runs the two-pass verification that
dual-mode's `startup.sh` already performs. `-c` is remembered in the run directory so
`shutdown.sh`, `restart.sh`, `monitor.sh` and `scale.sh` know the topology without being
told again.

## 6. The components

Each section states the purpose, the processes, the mechanics, how it attaches, what it
depends on, and what the composed system looks like.

### 6.1 Core: the hardened basic tick

Processes: TP, RDB, HDB, FH, RTE, GW. Exactly today's `tick/`, plus the hardening that
dual-mode proved out and that belongs to every deployment regardless of component:

- **Loading**: `.main.loadDir` fail-loud directory loader (a bad `SCHEMA_DIR` or
  `ANALYTIC_DIR` is fatal, never a silent empty stack); `$RA_HOME`-relative paths.
- **Resilience**: protected `.z.ts` so one failing timer cannot starve the rest;
  trapped tplog replay; EOD that never truncates a partition written by another writer
  (`.rdb.i.eodTables`); `-T` query timeout on RDB/HDB with the disarm/restore safety
  net; GW `-reqTimeout`/`-fhTimer` argument parsing that warns instead of failing.
- **Observability**: `LOG_STDOUT`/`LOG_FILE`, log-file-open-before-sink-removal,
  Prometheus `/metrics /health /ready` on the process port behind `METRICS_ENABLED`.
- **Transport**: `.tls.dial`, `TLS_MODE`, `TLS_HOST`, `.cli.host` so every peer address
  is host-aware (bare metal, Compose and Kubernetes without code changes).
- **Lifecycle**: startup verification (appear, settle, re-check), user-scoped shutdown,
  watchdog with lock and pause file, log rotation, restart by process name, and
  **macOS and Linux portability** (`ps -o comm=`, `grep -E`, no `/proc`).
- **Persistence**: `-noPersist` for ephemeral demos.
- **Storage** (core 1.5, `core/utils/part.q`, §9.6): one owning writer role per partitioned
  table; every write built aside under `<HDB_DIR>/stage$` and committed by rename; a per-date
  closure record (`<HDB_DIR>/closed$/<date>`, with a `complete` flag) as the commit point of
  "this day is saved", read by log rotation and by the batch delegate rule; `<HDB_DIR>/sym`
  created once, atomically, before any writer starts (`ra_ensure_sym`).
- **RDB registration** in the TP (`.u.RDB_CONNECTIONS`: role, end-of-day priority,
  readiness, leader flag, plus the `.u.rdbReady` / `.u.eodAck` messages): the data structure
  and the protocol are cheap and generic; the election and the fenced end of day stay with
  query-scaling.
- **Query tiers**: `` `rdb `` and `` `hdb `` plus `` `all `` (replaces `` `both ``, no
  alias; returns a dictionary keyed by every registered tier so components can add tiers
  without breaking callers; see §9.3).
- **Deployment catalog**: `config/catalog.q` is required and validated fail-loud in every
  process; it is the one place placement, partitioning, streaming and staging are stated
  (see §9.4). `catalog-gen.q` produces it from `SCHEMA_DIR` for the simplest deployment.
- **RTE**: supports both the registration API (tick) and the raw/final convention
  (dual-mode). The registration API is the primitive; the convention is a thin default
  (`.rte.autoPairRaw`) that registers `.rte.enrich.<X>` for every `<X>Raw/<X>` pair found
  (see §9.2).

The core must pass the full core e2e suite on macOS and Linux before any component work
begins. It is also the home of the "reference-architecture reasoning" documentation:
error contract, reconnection and fallback table, runbook, capacity method.

### 6.2 Component: intraday-writedown (from `tick-x/`)

Purpose: bound the RDB memory footprint, keep the save off the query path, and make the save
recoverable: a day the saver was down for is rebuilt from its TP log.

Processes added: `IDB`, `WDB`. Core process overridden: none. Core processes extended: `TP`
(saver registry, cut relay, confirmation relay), `RDB` (the `query` role with `rdb-query.q`),
`GW` (`` `idb `` tier).

| Process | File | Role |
| --- | --- | --- |
| TP | `core/src/tick.q` + `src/tp-ext.q` | saver registry, cut relay, confirmation relay |
| RDB | `core/src/rdb.q -role query` + `src/rdb-query.q` | serves `rdb`; holds only un-flushed rows; never saves |
| WDB | `src/wdb.q`, `WDB_PORT` 5017 | the only saver: flushes, merges, recovers; serves no queries |
| IDB | `src/idb.q`, `IDB_PORT` 5015 | serves the current day's flushed rows on `idb` |

This replaces the tick-x design (a writedown role on the core RDB plus a chained query RDB)
as of core 1.5; §2 still describes tick-x as it was. The WDB is a standalone process inside
the component, resurfaced from the former `rdb-writedown.q`. It is not an RDB role and takes
no part in the RDB election; it keeps its own TP connection.

Mechanics:

- **Cuts by message index.** Every `FLUSH_INTV_MIN` minutes the WDB asks the TP for a cut.
  The TP stamps it with the index its publish stream has reached and sends it in-stream to
  every query RDB and then to the WDB, so each has received exactly the messages below it.
  The WDB writes what it holds as one int-partition, the IDB loads it, and only then are the
  RDBs told to drop those rows. A row is on `rdb` or on `idb`, never on neither. The tick-x
  time watermark (and its out-of-order row loss) is gone.
- **State in names.** An int-partition is `<IDB_DIR>/stage/<date>/<seq>_<lo>_<hi>[_end]`,
  built aside and renamed in. The watermark of a date is the largest `hi`; the day is sealed
  when an `_end` partition exists. There is no watermark file.
- **End of day.** The TP tells the RDBs to hold their un-flushed tail and gives the WDB the
  day's message count. The WDB seals the day, merges the int-partitions into the HDB date
  partition (sorted, `` `p#sym ``, built aside, one rename for a new date), writes the closure
  record, reloads the HDBs and acknowledges; the TP relays the confirmation and the RDBs
  release the hold. The hold is capped (`RDB_EOD_HOLD_MAX_MB`, default 1024); there is no
  second copy of the tail anywhere else.
- **Recovery of state.** On every start and reconnect the WDB finds, from disk alone, the past
  dates that have staging or a TP log and no closure record, and rebuilds each from its log
  before it goes live. A day whose log is missing is written as the partial day with
  `complete=0`, never reported as complete.
- **The IDB serves the current day only.** From midnight until the merge is done and the HDBs
  have reloaded, the closed day is in no query tier.
- **Supervision.** Restarting a dead WDB process is not built here. `monitor.sh` relaunches it
  when run; unattended restart on bare metal depends on the systemd units of a later change.

Attachment: `hooks.sh` sets `RDB_ROLE=query` and adds `src/rdb-query.q` to the RDB,
`src/tp-ext.q` to the TP (it sets `.u.eodOwner` to `` `saver `` and replaces `.u.end`),
`src/gw-ext.q` to the GW (tier `` `idb ``) and `src/catalog-ext.q` to every process (the tier,
the placement, and `.catalog.claim[`wdb;`persisted;...]`). The launcher starts the IDB before
the core and the WDB after it. The GW's `` `rdb `` tier stays on the core RDB.

Depends on: core only.

Composed picture: 8 processes, the `` `all `` fan-out returning `` `rdb`idb`hdb ``, and the
`/<table>/idb` sample endpoints, as tick-x had; the processes behind them differ.

Interaction notes: with query-scaling attached, every replica `RDB_i` also runs
`rdb-query.q`, the IDB is a third peer of every QP, the TP elects nobody, and the WDB's HDB
reload list is the base HDB plus every worker HDB (`scale.sh up` adds a new one with
`.wdb.addHdb`). With batch-ingest, the loader may write a persisted table only for a closed
date, as a delegate (§9.6).

### 6.3 Component: query-scaling (from dual-mode `query` module)

Purpose: concurrency and read isolation for the query path without changing the
streaming path.

Processes added: `QR`, `QP_N`, `RDB_N` (follower), `HDB_N` (data-only), `REST_GW_N`.
Core processes extended: `GW` (dispatch strategy replaced by deferred-sync through QR),
`RDB` (leader broadcasts EOD reload to every peer HDB; `.rdb.addHdb`), `TP` (the priority
election over `.u.RDB_CONNECTIONS` and the fenced end of day).

Mechanics: as inventoried in §3.2. The REST adapter pool replaces the core GW's
in-process kx.rest listener: when this component is attached the GW stops serving HTTP
and the REST_GWs serve `REST_PORT` via SO_REUSEPORT; the `.endpoints` analytics format is
unchanged, so `samples/analytics/*.q` load in either place.

Attachment: `-ext .../gw-ext.q` replaces `.kxgw.dispatch` with the QR path and installs
`REQUESTS`, `.kxgw.callback/.kxgw.cancel`, the timeout sweep and the QR reconnect timer;
`-ext .../rdb-ext.q` adds the follower role and EOD peer broadcast; `-ext .../tp-ext.q`
wraps `.u.regRDB` / `.u.rdbReady` with the election (`.u.qs.elect` / `.u.qs.settle`: alive,
replayed, non-null priority; priority then shortlex name then handle; a sitting leader is
displaced only by a strictly lower priority), adds `.u.failoverRDB` to the `.z.pc` hook chain
and replaces `.u.end` / `.u.eodAck` with the fenced end of day (every RDB gets
`.u.endAs[date;isLeader]`, the followers hold the day until the leader's ack is relayed as
`.u.eodConfirmed`, a dead or failed saver is replaced and the day re-issued to the next
leader; when `.u.eodOwner` is `` `saver `` (intraday-writedown attached) none of that applies:
nobody is elected, promoted or demoted and `.u.end` is the saver component's);
`scripts/hooks.sh` contributes triplet
and REST_GW launch, `scale.sh`, `wait-ready.q`, topology-aware `monitor.sh` and
`restart.sh` names.

Depends on: core only.

Composed picture: dual-mode's `startup.sh -p realtime,query -m N` without the vector
features: the arch diagram's GW → QR → QP → RDB_N/HDB_N path with the leader RDB separate.

### 6.4 Component: query-api (from `api.q`, `api-cmp.q`, `config/catalog.q`)

Purpose: a validated, schema-aware query surface that is safe to expose to non-q callers
(REST adapters, MCP, applications).

Processes added: none. Core process extended: `GW` (loads schemas, `api.q`, runs
`.api.init`).

Mechanics: as inventoried in §3.3, minus the catalog, which is part of the core (§9.4).
`.api.query` validates targets with `.catalog.allowed`, adds the virtual `date` column
for `.catalog.partitioned`, and takes its table inventory from the schemas the catalog
has already validated. Placement applies to every entry point (`.api.qsql` on every table
a query reads, `.api.meta`, `.api.compareWindows`), and `all` fans out to the placed tiers
only. Error contract: an entry point never signals; a validation failure is returned as
`` `error`msg!(text;"") `` (the shape `.kxgw.query` uses for an unknown target) and a tier
failure as `` `error`msg!("RDB query failed";"type") ``, so a direct caller checks
`` `error in key r `` and the MCP server classifies the text. The guarantee is one trap at the
entry-point boundary (`.api.i.guard`); the validation helpers keep signalling internally.

Attachment: `-ext .../gw-ext.q` only.

Depends on: core only. Works with the sync GW and with query-scaling's deferred GW
because it ends in `.kxgw.query`.

### 6.5 Component: batch-ingest

Purpose: load historical structured data straight into date partitions, outside the
tickerplant, and make it visible to readers.

Processes added: `BATCH` (one-shot). Core process extended: none (uses `.hdb.reload`).

Mechanics: as inventoried in §3.4.

Attachment: `scripts/batch-load.sh`, `gen-and-load.sh`, `reload-hdb.sh` discover running
HDBs by `-procName` (core HDB; plus `HDB_N` when query-scaling is attached); `-T` disarm
and writer-first sequencing only matter when dual-mode is attached and are no-ops
otherwise.

Depends on: core only.

### 6.6 Component: dual-mode

Purpose: store unstructured text and its embeddings beside structured tables in the same
KDB-X database and search them with dense (HNSW), lexical (BM25) and hybrid retrieval
through the same gateway.

Processes added: none (the embedding jobs are offline Python). Core process extended:
`HDB` (index build/load/refresh, capabilities, `indexList`), `GW` (search API). With
query-scaling: `QR`/`QP` capability routing, `wait-ready.q`.

Mechanics: as inventoried in §3.5. The writer/reader shared-index design depends on
`VECTOR_HDB_COUNT`, which only has meaning with query-scaling; with the core alone there
is exactly one HDB and it is the writer.

Attachment: `-ext .../hdb-ext.q` on the HDB when `-buildIndex 1`; `-ext .../gw-ext.q`
adds `.api.searchVec/searchTokens/listIndexes` and registers targets
`` `searchVec`searchTokens ``; `scripts/hooks.sh` computes the writer/reader flags and
`AIUROOT` symlinks per HDB; `enrich.sh`/`enrich-batch.sh`/`prestage-models.sh` are
component scripts; `samples/schemas` gains the content contract.

Depends on: query-api (search entry points live in `.api`), batch-ingest (content
partitions and `hdbwrite.q`).

### 6.7 Component: doc-ingest

Purpose: accept documents from an external RAG pipeline over the NVIDIA `.rag.*` q-IPC
protocol and write them into the dual-mode content and vector tables with incremental
index refresh.

Processes added: `INGEST`. Depends on: dual-mode. Attachment: a standalone process plus
`hooks.sh` launch; discovers HDBs by `-procName` for `.hdb.ingestRefresh`. Carries the
`pykx.q` prerequisite for tokenize-on-write.

### 6.8 Component: gpu

Purpose: GPU-resident CAGRA dense index as a second selectable backend, and `kx.gpu`
acceleration of structured analytics.

Processes added: none. Core process extended: `HDB` (`hdb-cuvs.q` loaded behind the
three gates), `GW` (`.api.cuvsIndexName` retarget), with query-scaling `QR`/`QP`
(`cuvsCapable`). Scripts: `cuvs-env.sh` per-process library path, OMP pinning.

Depends on: dual-mode (vectors and `.aiu`). The `cpu-vs-gpu/` benchmarks depend only on
the core HDB and `kx.gpu`.

### 6.9 Component: mcp

Purpose: expose the gateway to LLM clients as MCP tools with live schema discovery.

Processes added: the Python MCP server (not a q process). Depends on: query-api; search
tools additionally depend on dual-mode. Attachment: `mcp.sh` lifecycle wrapper,
`kdb-x-mcp-server/` package; nothing in q changes.

### 6.10 Component: deploy

Dockerfiles, Compose profiles, Helm values blocks and Terraform grouped by the component
they package. The chart's `tripletCount`, `vectorHdbCount`, `cuvs`, `ingest`, `mcp`,
`restGw` and `batchLoad` blocks already map one-to-one onto components; the work is to
make each block conditional on the component being enabled and to add the core-only and
intraday-writedown shapes.

## 7. Composition matrix

| Combination | Equivalent to | Status |
| --- | --- | --- |
| core | `tick/` | built and hardened; `core/tests/run_e2e.py` 83/83 (macOS, 2026-11-16) |
| core + intraday-writedown | `tick-x/`'s topology and tiers, with a standalone WDB as the saver in place of the writedown and chained RDBs (core 1.5) | component rebuilt on the WDB, 2026-12-02; development run of `components/intraday-writedown/tests/run_e2e.py` 106/106 on macOS, regression pass and Linux owed; `tick-x/` kept until the deletion decision |
| core + query-scaling | dual-mode `-p realtime,query` with `VECTOR_HDB_COUNT=0` | component built; harness 98/98, routing 55/62 (macOS, 2026-11-16) |
| core + query-api + batch-ingest + dual-mode | dual-mode without triplets | built; dual-mode harness 85/85 plain and 85/85 strict (macOS, 2026-11-16), query-api 86/86 plain and scaled, batch 57, the single HDB is the writer |
| core + query-scaling + query-api + batch-ingest + dual-mode (+ doc-ingest, gpu, mcp) | the dual-mode reference | built; dual-mode 85/85 plain, 85/85 strict, 88/88 scaled (macOS, 2026-11-16), doc-ingest 79/81, mcp 73/79, gpu 50 (macOS, `RA_SKIP_MODULE_CHECK`), oracle 163/163 (`tests/oracle/`), lifecycle 35; unit 2232 assertions in 37 suites, 5 skipped; unittest 37 |
| core + intraday-writedown + query-scaling | IDB as a third peer of every QP (`-idbPort` from the intraday hooks); the core RDB and every replica `RDB_i` run `rdb-query.q` (`-ext` from the intraday hooks): they shed on the WDB's cuts and nobody is elected; the WDB reloads every worker HDB; `all` through the router keyed `rdb idb hdb` and exact | rebuilt on the WDB, 2026-12-02; development run of `components/query-scaling/tests/run_composition_e2e.py` 81/81 on macOS, regression pass and Linux owed: `all` counts every row once after a flush, after an end of day and after a replica restart; a day closed while the WDB was down is rebuilt complete on its return from the day's TP log |
| core + intraday-writedown + dual-mode | vectors on HDB, text streaming through IDB | future |

Rule: a combination is supported only when its e2e suite exists and passes. The matrix
is the test plan.

## 8. How the dual-mode reference fits

The dual-mode repository is the proof that every component can coexist. It is not
modified. Its role going forward is:

- the **source** from which component code is extracted (file mapping in §3);
- the **oracle** for behaviour: the composed `core + all components` stack must pass the
  dual-mode suites (`api-test.q` 72/72, `ingest-test.q` 19/19, `qsql-security-test.q`,
  `run_smoke.py`, `run_e2e.py` 147 checks) with only path changes to the tests;
- the home of the known defects to fix during extraction rather than copy (D1 QR phantom
  inflight, D2 qsql `exec col` false positive, D3 `api-cmp.q` never loaded, D4 stale
  `rest-test.q`, D5 reader HDB startup race, D6 Linux-only scripts, D7 REST null-date
  handling, D8 QP result delivery on lost GW handle, D9 `gpu-benchmark.q` load path).
  These are cached as patches in the dual-mode repository's
  `app/e2e-results-2026-10-12/PROPOSED-PATCHES.md` and must not be applied there without
  instruction; they are applied in the component copies.

## 9. Decisions (resolved 2026-10-22)

### 9.1 Component granularity

`query-api` stays separate from `dual-mode`. MCP attaches to a structured-only stack
(core + query-api + mcp) or to a dual-mode stack (plus batch-ingest + dual-mode); the
server registers its search tools only when `.api.searchVec` exists on the GW.

### 9.2 RTE: the two conventions, and why the core keeps both

The two code bases enrich data in two different shapes.

**tick's registration API** (`tick/src/rte.q`, `samples/enrichments/enrich-sample.q`). The
RTE starts idle. An enrichment file, or an IPC caller, registers a global function
against a source table and subscribes to that table:

```q
addHeatIndex:{[data] .rte.pub[`weatherHeatIndex; select time, sym, dateTime, heatIndex:calcHeatIndex'[temp;humidity] from data]};
.rte.addEnrichment[`addHeatIndex; `weather];
.rte.addSubscription[`weather; `];
```

The source table (`weather`) is published by the FH straight to its final name and is
persisted as is. The enrichment **adds** a derived table (`weatherHeatIndex`) beside it.
Many functions can hang off one source; a function can publish to any table.

**dual-mode's raw/final convention** (`dual-mode/src/rte.q`, `publish-trade.q`). The FH
publishes to a **staging** table named `<X>Raw`. The RTE discovers every `<X>Raw` whose
sibling `<X>` exists in the schemas, subscribes to the raw table, applies
`.rte.enrich.<X>` if the deployment defined one (identity otherwise), and republishes the
rows to `<X>`. The RDB subscribes only to the final tables, so raw rows are never
persisted. The enrichment **transforms in flight**: one raw table, one final table, one
optional function, no registration call.

They differ in three ways: additive derived tables versus in-place transformation;
discovery by explicit registration versus by naming convention; and persistence (tick
persists everything the TP carries, dual-mode persists only final tables). Each has a
constituency: tick's samples and README use the API; dual-mode's feed, schemas, e2e
suite and the `tradeRaw`/`trade` pair use the convention.

Decision: the registration API is the primitive, and the convention is a thin default
built on it. At startup, after the enrichment file is loaded, the RTE runs
`.rte.autoPairRaw[]`, which for every `<X>Raw`/`<X>` pair in the loaded schemas registers
an enrichment that calls `.rte.enrich.<X>` (identity when undefined) and publishes to
`<X>`, and subscribes to `<X>Raw`. That is about fifteen lines on top of the API. Staging
tables are excluded from RDB subscription and EOD through the catalog (their placement is
the empty tier list, see 9.4), not by name matching inside the RDB. Both tick's heat-index
sample and dual-mode's trade feed then run unchanged on the same core RTE.

Confirmed 2026-10-22, with one addition: **the sample schemas are normalised away from
the bmo-ai shapes.** The dual-mode reference's `trade`/`tradeRaw` columns mirror the
original client's trade feed, `content` carries chat-derived provenance columns, and
`annotations` is the descendant of the client's summary tables. In this repository:

- `annotations` (the summary-table descendant) is dropped entirely.
- The structured samples are the repository's existing energy and weather tables. The
  core demonstrates both RTE conventions on them: the FH publishes `energyRaw` (readings
  without a `timeWindow`) and `.rte.enrich.energy` derives the window in flight to produce
  `energy` (transform in flight, no registration); `weather` is published final and the
  heat-index enrichment adds `weatherHeatIndex` beside it (additive, registered).
- The unstructured sample is the DUKES energy-statistics PDF already under
  `samples/data/unstructured/`, chunked into `content` rows with `sourceType=pdf`,
  `sourceID` = document, `recordID` = page/chunk. `content` and `vectors` keep their
  role names and their source-neutral columns (opaque string IDs, text, vector IDs,
  provenance), because those are the internal contract that every adapter maps into, not a
  client schema. Nothing trade- or chat-shaped survives.

The dual-mode repository itself is not changed; the normalisation applies to the
component samples extracted into this repository.

### 9.3 `` `both `` becomes `` `all ``, with no alias

Every caller of `` `both `` is inside this repository: the core GW, `tick/tests/api-test.q`,
`tick/tests/e2e-test.q`, `tick/src/client.q` comments, `samples/endpoints-examples.q` and
`tick/README.md`. There are no external callers of a reference architecture, so the rename
is done in one commit and `` `both `` is simply removed.

`` `all `` is defined so that the number of attached tiers is irrelevant:

- `.kxgw.query[`all; q]` with `q` a string or parse tree evaluates `q` on **every
  registered tier** and returns a dictionary keyed by tier name, in registration order.
  With the core alone that is `` `rdb`hdb! ``; with intraday-writedown attached it is
  `` `rdb`idb`hdb! ``. Callers that want "all of today" do `raze value` or pick keys.
- `.kxgw.query[`all; tier!query]` with a dictionary evaluates each tier's own query. Keys
  must be registered tiers (unknown keys are an error); tiers not named are omitted from
  the result. This replaces the positional 2-list and 3-list forms, which could never
  survive a variable tier count.
- A tier with no live connection contributes `` `error`msg!("No available <TIER>";"") `` in
  its slot instead of failing the whole call. This is a change from `` `both ``, which
  returned a single error when either side was down; with a variable tier set a partial
  answer is more useful than none, and the caller can still test each slot for `` `error ``.
- `.kxgw.tiers[]` returns the registered tier names so a client can discover the shape
  before asking.

The tests change their expectations from `` `rdb`hdb~key res `` to
`(key res)~.kxgw.tiers[]`, which is exactly the property we want them to assert.

### 9.4 The catalog is mandatory in the core

The deployment catalog moves from query-api into the core and becomes a required file,
`config/catalog.q`, alongside `SCHEMA_DIR`. It is trusted executable configuration, like
the schema files. The core needs only four definitions:

```q
// config/catalog.q — deployment catalog (required). One line per table in SCHEMA_DIR.
//
// placement    table -> tiers that may serve it. `symbol$() marks a staging table that
//              rides the TP only (the RTE consumes it; no RDB subscription, no EOD save).
// partitioned  tables written as date partitions by EOD or batch (must include `hdb).
// streaming    tables the RDB subscribes to and holds in memory (must include `rdb).
// tiers        tiers this deployment knows about. Core defines `rdb`hdb; a component
//              appends its own (intraday-writedown adds `idb) before validation runs.
.catalog.tiers:`rdb`hdb;
.catalog.placement:(!) . flip (
    (`energy;           `rdb`hdb);
    (`weather;          `rdb`hdb);
    (`weatherHeatIndex; `rdb`hdb));
.catalog.partitioned:`energy`weather`weatherHeatIndex;
.catalog.streaming:  `energy`weather`weatherHeatIndex;
```

For the dual-mode samples the same file reads:

```q
.catalog.tiers:`rdb`hdb;
.catalog.placement:(!) . flip (
    (`tradeRaw;    `symbol$());        / staging: FH -> TP -> RTE only
    (`trade;       `rdb`hdb);
    (`content;     enlist `hdb);
    (`vectors;     enlist `hdb);
    (`annotations; enlist `hdb));
.catalog.partitioned:`trade`content`vectors`annotations;
.catalog.streaming:enlist `trade;
// Roles are component extensions. The dual-mode component requires these two keys.
.catalog.roles:`content`vectors!`content`vectors;
```

Validation in `core/utils/catalog.q` runs in every process before it changes directory,
and is fail-loud like `.main.loadDir`: the file exists; every key of `placement` has a
schema in `SCHEMA_DIR` and every schema table appears in `placement`; every tier used is
in `.catalog.tiers`; `partitioned` and `streaming` are subsets of the placement keys;
every partitioned table includes `` `hdb `` and every streaming table includes `` `rdb ``;
a staging table (empty tiers) is in neither list. Components register extra validators
in `.catalog.validators` (dual-mode: `roles` has `content` and `vectors`, both
partitioned on `hdb`). `.catalog.allowed[t;target]` is the single placement predicate,
with `` `all `` meaning "any registered tier serves it".

What the core uses it for: the RDB subscribes to `streaming` and writes down
`streaming inter partitioned` at EOD (when the role `rdb` owns those tables: since core 1.5 the
catalog also resolves one owning writer role per partitioned table, §9.6); the HDB adds the virtual `date` column for
`partitioned`; the GW rejects a target the table is not placed on; the RTE treats
empty-placement tables as staging. That is the set of rules the three `tick`/`tick-x`
variants and dual-mode currently express in four different ways.

Because the file is mandatory, the core also ships `core/utils/catalog-gen.q`, which reads
`SCHEMA_DIR` and emits a catalog placing every table on every tier, with any `*Raw` table
marked staging, so the simplest deployment creates its catalog with one command.

### 9.5 Diagrams: one per component, one composed, and a composer for custom stacks

Committed artefacts stay `.drawio.png` in the sketch style, one per component plus the
composed diagram. To make a correct diagram for an arbitrary `-c` combination without
hand-drawing it each time, the diagram set is **generated from fragments**:

- `arch/base/core.drawio` is the core diagram with **stable cell IDs** (`core.tp`,
  `core.rdb`, `core.hdb`, `core.fh`, `core.rte`, `core.gw`, `core.tplog`, `core.hdbdisk`)
  and a declared layout grid: the core occupies the middle band; each component has a
  reserved zone (intraday-writedown below the RDB, query-scaling to the right of the GW,
  batch-ingest and doc-ingest bottom-left into the HDB disk, dual-mode and gpu as
  annotations on the HDB stack, mcp and REST adapters top-right of the GW).
- Each component ships `components/<name>/arch/fragment.drawio`: only the cells it adds,
  edges that reference core cell IDs, and `replaces`/`extends` attributes for core cells
  it overrides (so the composer can relabel a core cell or restack
  `core.hdb` as `HDB_0..N-1`).
- `arch/compose.sh -c <list> [-m N] -o <name>` merges the base and the fragments, applies
  the stack-of-N pattern from `CLAUDE.md` for scaled processes, exports with the draw.io
  CLI already used by this repo, and writes `arch/<name>.drawio.png`. The per-component
  and composed diagrams in the repo are themselves produced by this script, which keeps
  every diagram's style identical.
- `arch/compose.sh --mermaid -c <list>` prints the same topology as a Mermaid flowchart
  for READMEs and quick review, as the dual-mode `arch/README.md` already does by hand.

This requires one amendment to `CLAUDE.md`: fragment and base `.drawio` XML files are
committed as **sources** that the composer consumes, as an exception to the
"`.drawio.png` only" rule, and are never edited by hand after export without re-running
the composer.

### 9.6 Storage ownership and the standalone saver (resolved 2026-12-02)

Core 1.5 settles who writes what under `HDB_DIR`. The decisions, in the owner's numbering:

| | Decision | Where |
| --- | --- | --- |
| D1 | The WDB is a standalone process inside intraday-writedown, not an RDB role. It recovers its own state on every start. Restarting a dead WDB process is left to supervision: `monitor.sh` when run, systemd in a later change | `components/intraday-writedown/src/wdb.q` |
| D2 | The end-of-day hold on a query RDB is capped (`RDB_EOD_HOLD_MAX_MB`, 1024). No second process keeps a copy of the tail. The closing day's TP log is assumed to exist, so shedding held rows over the cap loses nothing | `src/rdb-query.q` |
| D3 | With no TP log (`-noPersist`), rows that arrive while the WDB is down are lost: one flush interval plus the downtime | `wdb.q` |
| D4 | The batch loader may write a table it does not own for closed dates only, as a delegate; never for the current day | `.part.check`, `.part.isOpen` |
| D5 | A closed day whose TP log is missing is written as the partial day with `complete=0`, visible in the closure record and the logs | `.wdb.recoverDay`, `.part.close` |
| D6 | The IDB serves the current day only | `src/idb.q` |
| D7 | `CHAINED_RDB_PORT`, the `CHAINED_RDB` process and the GW `rdb`-tier redirect are removed with no deprecation. Defaults: `RDB_EOD_HOLD_MAX_MB=1024`, `WDB_SAVER_TIMEOUT_MS=30000` | `component.env` |

**One owner per table.** Every partitioned table has exactly one owning writer role, resolved
by `.catalog.validate` into `.catalog.owners`. The core's defaults are `rdb` for the persisted
tables and `batch` for the rest; a component's `.catalog.claim` outranks them
(intraday-writedown gives the persisted tables to `wdb`; doc-ingest gives `content` and
`vectors` to `ingest`). Two roles claiming one table is fatal in every process at start-up.
A role that owns no table never writes it: `.part.check` refuses at each write, and a commit
refuses to replace a directory whose `.owner` marker names another role. The launcher itself
refuses nothing: the q processes do.

**Build aside, commit by rename.** No writer creates a table directory at a live path. A date
is built under `<HDB_DIR>/stage$/<op>/` and renamed in: one rename for a new date (with empty
stubs of the other partitioned tables inside it), table by table for an existing one. Empty
tables "where missing" are stubs made the same way and never touch an existing directory.
`.Q.chk` and in-place `.Q.dpft` are gone from every writer (the core RDB keeps `.Q.dpft` only
for a segmented root). The directory names end in `$` because q's `\l` skips such entries and
does not skip dot-directories.

**The closure record.** `<HDB_DIR>/closed$/<date>` is written last and is what "this day is
saved" means. `complete=1` is a whole day; `complete=0` a partial one with a `reason`. The
WDB's recovery, the batch delegate rule and `rotate-logs.sh` all key on it, and an empty day
gets one too.

**The sym file.** `<HDB_DIR>/sym` is created once, before any writer enumerates against it:
the 8-byte empty symbol list written to a unique temp file and hard-linked into place
(`ra_ensure_sym` on every launch path, `ensure-sym.sh` in containers, `.part.ensureSym` in
each writer). Never `mv -n`, never q `set`, never a zero-byte file. One shared file, plain
`.Q.en`, no owner process.

Where the code departs from the design spec (`reports/2026-11-30-wdb-ownership-spec.md` and
its v2):

- the TP's flush point is `.u.wdb.flushedTo`, because `.u.wdb.flushed` is the function the
  WDB calls;
- `.part.end` and `.part.write` take `opts`, not `meta` (a q keyword);
- `RDB_EOD_HOLD_MAX_MB` is a component setting, not a core one: under query-scaling alone a
  follower's hold is the failover copy of a whole day and must not be shed;
- `tp_wdb_flush_age_seconds` keeps growing while no saver is registered (it is the alert for
  a WDB that is down) and is 0 only while the saver reports merging or recovering;
- the WDB checks the `.saver` fence before it has registered only against a live `wdb.q` on
  the same host, and loads the IDB before it registers;
- a corrupt TP log's valid prefix is committed without the `_end` seal;
- an empty day writes a closure record and no date directory;
- `.catalog.claim` with selector `rest` at level 1 does not take the persisted tables from
  `rdb`;
- batch-ingest's `savePart` commits through `.hdbw.write` rather than `.part.write` (same
  `.part.begin` / `.part.end`), and an ownership refusal exits 3.

**The launcher stays.** `startup.sh` and its siblings remain the orchestrator in 1.5. The
stack resolver proposed in PR #2 is a later, separate change; the plan is to keep the launcher
alongside it (`reports/2026-11-30-launcher-coexistence.md`), and nothing in 1.5 depends on it.

Not built: an on-disk merge (the WDB holds one whole table in memory while it merges), a
launcher preflight for two owners, recovery of a missed day by a core RDB without the
component, and the Kubernetes mounts the WDB needs (HDB and IDB read-write, the TP log
read-only).

## 10. Documentation site

The repository hosts a documentation site that explains the core, each component, what
it does and how it adds value to the whole, built with **mkdocs-material** from the
markdown that already lives next to the code. The pattern is the one bmo-ai adopted in
commit `fe8c2756` (2026-09-30): no second copy of the docs, a gitignored `docs/` tree of
**symlinks** regenerated by a script from every `*.md` in the repository plus the images
they embed, `mkdocs.yml` whose nav paths are simply the repository layout, and a GitLab
Pages `pages` CI job that runs on the default branch only.

What this repository adds to that pattern:

- the symlink generator also links every `arch/*.drawio.png` and every
  `components/*/arch/*.png` automatically, so no hand-maintained image list;
- the nav has a fixed skeleton (Home, Architecture, Core, Operations, Contributing,
  Components, Samples, Reference); the Components section is generated at build time by
  `scripts/mkdocs_hooks.py` (a MkDocs `hooks:` entry) from `components/*/README.md`, titled
  by each README's H1 and ordered by the catalogue table in `components/README.md`, so
  adding a component never edits `mkdocs.yml`; `tests/test_components.py` fails when a
  component README would not be picked up (missing file or title);
- every component README has a required **"Value to the system"** section, written for a
  reader deciding whether to attach the component, and a **"Composed with"** section that
  states what changes when it is combined with each other component;
- `ARCHITECTURE.md` and `IMPLEMENTATION.md` appear under Architecture, so the site is also
  where the design rationale lives.

Local preview is `pip install -r requirements-docs.txt && ./scripts/gen-docs-symlinks.sh
&& mkdocs serve`.
