# KDB-X Tick Reference Architecture: Core and Pluggable Components

Status: vision and inventory. No code in this repository has been changed to match
this document yet. [IMPLEMENTATION.md](IMPLEMENTATION.md) lists the concrete changes
needed to realise it.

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
| `src/rdb.q` | 122 → 271 lines | Role flip from "ingest + serve + EOD" to **writedown role**: periodic `.rdb.flush` writes rows older than `now - FLUSH_INTV_MIN` to `<IDB_DIR>/today/<i>/<table>/`, drops them, persists a watermark atomically, signals IDB; `.u.end` becomes final flush + sorted `p#sym` merge of int-partitions into the HDB date partition; `.rdb.applyWatermark` after replay prevents re-flush; UTC flush cutoff. |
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
| Tickerplant | `src/tick.q`, `src/u.q` | kdb-tick with `-noPersist`, `.u.RDB_CONNECTIONS` leader/follower failover in `.z.pc`, Prometheus collectors. |
| RDB | `src/r.q` (leader role, `MAIN_FLAG`) | Catalog-driven subscription list, tolerant `upd`, EOD restricted to tables with rows or missing partitions (`.rdb.i.eodTables`), trapped tplog replay, `-noPersist`. |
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
| Read replicas | `src/r.q` follower role (`RDB_N`), `src/hdb.q` data-only (`HDB_N`) | Followers register as non-leader in `.u.RDB_CONNECTIONS`; leader broadcasts `\l .` to every `-hdbPort` peer at EOD; `.rdb.addHdb` + `utils/add-hdb-peer.q` widen the list at runtime. |
| REST adapter pool | `src/rest-gw.q`, `samples/analytics/*.q` | N processes on `-p rp,PORT` (SO_REUSEPORT), kx.rest, each endpoint calls `.restgw.query` → GW sync IPC. Same `.endpoints` registration format as tick's GW. |
| Scripts | `scripts/scale.sh` (triplets and REST_GWs up/down/to/status), `restart.sh` (triplet names), `monitor.sh` (topology from `-m`), `utils/wait-ready.q` | Port scheme `PARALLEL_PORT_RANGE_START + 3i (+1, +2)`. |
| Tests | `tests/api-test.q` (72 checks), `tests/load-test.sh`, `tests/client.q`, `tests/rest-test.q` | |
| Env | `QR_PORT`, `GW_PORT`, `REST_PORT`, `REST_GW_COUNT`, `PARALLEL_PORT_RANGE_START`, `QUERY_TIMEOUT`, `REQ_TIMEOUT`, `MAX_QUEUE_DEPTH` | |

### 3.3 Structured query API and deployment catalog

| Piece | Files | Mechanics |
| --- | --- | --- |
| API layer | `src/api.q` (1010 lines), `src/api-cmp.q` | `.api.query` builds validated functional selects from `table/target/where/by/aggs/cols`; `.api.qsql` parse-tree allowlist (`.api.qsqlCheck`); `.api.meta`; virtual `date` column for partitioned tables; heavy-column exclusion; `.api.castFilterValues`. Loaded by the GW after schemas. `.api.compareWindows` exists but is never loaded (see defect D3). |
| Catalog | `config/catalog.q`, `utils/catalog.q` | `.catalog.placement` (table → allowed tiers), `.catalog.partitioned`, `.catalog.streaming`, `.catalog.contentTable/vectorTable` roles, `.catalog.allowed[t;target]`; validated at load, read by `api.q`, `r.q`, `hdb.q`, `batch.q`, `enrich-load.q`, `ingest.q` and the MCP server. |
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
├── arch/                        # one sketch diagram per core and per component
├── samples/                     # shared schemas, analytics, enrichments, data, sample_env fragments
│   ├── env/                     # core.env + one <component>.env fragment each
│   └── ...
├── core/                        # the hardened basic tick architecture (today's tick/)
│   ├── README.md
│   ├── src/        tick.q u.q rdb.q hdb.q fh.q rte.q gw.q client.q
│   ├── utils/      main.q logging.q timer.q metrics.q tls.q hooks.q
│   ├── scripts/    startup.sh shutdown.sh restart.sh monitor.sh rotate-logs.sh fh-timer.sh lib/
│   └── tests/      api-test.q rest-test.q e2e-test.q
└── components/
    ├── intraday-writedown/      # tick-x: writedown RDB role, CHAINED_RDB, IDB, idb tier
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
`tests/`, optionally `utils/`, plus a `component.env` fragment and a `component.q`
manifest. `tick/` and `tick-x/` are retained during the transition and removed when
`core/` + `components/intraday-writedown/` reproduce `tick-x/` end to end.

## 5. The component contract

A component is attachable when it satisfies all of the following.

### 5.1 Manifest

`components/<name>/component.q` declares, as data:

```q
.comp.name:`intraday-writedown;
.comp.requires:`$();                              / other components it needs (tree, rooted at core)
.comp.processes:`IDB`CHAINED_RDB;                  / processes it launches
.comp.overrides:`RDB;                              / core processes whose script it replaces
.comp.extends:`TP`GW;                              / core processes it adds code to (via hooks)
.comp.env:`IDB_DIR`IDB_PORT`CHAINED_RDB_PORT`FLUSH_INTV_MIN;
.comp.tiers:enlist `idb;                           / GW query tiers it registers
```

The manifest is read by the core launcher to order startup, by the core GW to register
tiers, and by the docs/test tooling to check that nothing undeclared is touched.

### 5.2 Attachment points in the core

The core exposes a small number of **hooks**. A component only ever attaches through
them; it never edits a core file.

| Core process | Hook | Used by |
| --- | --- | --- |
| All | `-ext <file> [<file> ...]` CLI arg: extension files loaded after the core script's definitions, before the final `system"t"` | every component |
| All | `.timer.funcs[`name]` (exists today), protected `.z.ts` | every component |
| All | `.hooks.pc[`name]:{[h] ...}` chain so `.z.pc` can be extended without being replaced | TP shed subscribers, TP RDB failover, HDB `-T` restore |
| All | `.metrics.collectors[`name]` (exists in dual-mode) | every component |
| TP (`u.q`) | `.u.hooks.sub`, `.u.hooks.pc`, generic `.u.broadcast[fn;args;handles]` | intraday-writedown (`regShed/broadcastWatermark`), query-scaling (`RDB_CONNECTIONS`) |
| RDB | role flag `-role leader|follower|writedown`; `.rdb.hooks.afterReplay`, `.rdb.hooks.eod` | intraday-writedown (flush/merge EOD), query-scaling (follower, EOD peer broadcast) |
| HDB | `.hdb.reload[]`/`.hdb.refresh[]` (exist), `.hdb.hooks.afterLoad`, `.hdb.capabilities` dictionary (`vectorCapable`, `cuvsCapable`, ...), `.hdb.indexList` default empty | dual-mode, gpu, batch-ingest |
| GW | **tier registry** `.kxgw.tiers` (`` `rdb`hdb `` by default; a component adds `` `idb ``), **dispatch strategy** `.kxgw.dispatch` (sync default; query-scaling replaces it with the deferred-sync/QR path), `.kxgw.targets` allowlist | intraday-writedown, query-scaling, query-api, dual-mode |
| FH | `.fh.upsert.*` namespace loaded from `FH_ANALYTIC_DIR` | samples only |
| RTE | registration API (`.rte.addEnrichment/.rte.addSubscription/.rte.pub`) and the `<X>Raw` → `.rte.enrich.<X>` convention, both supported | samples only |
| Scripts | `core/scripts/lib/launch.sh` functions (`launch_q`, `proc_alive`, `kill_proc`, `wait_ready`), component `scripts/hooks.sh` providing `component_start`, `component_stop`, `component_restart`, `component_status` | every component |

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
- A component ships its own `arch/<name>.drawio.png` in the repo's sketch style, showing
  only the processes it adds and the core processes it touches.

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
- **Leader/follower RDB registration** in the TP (`.u.RDB_CONNECTIONS`): the data
  structure is cheap and generic; the failover action stays with query-scaling.
- **Query tiers**: `` `rdb `` and `` `hdb `` plus `` `all `` (renamed from `` `both ``;
  returns a dictionary keyed by every registered tier so components can add tiers
  without breaking callers).
- **RTE**: supports both the registration API (tick) and the raw/final convention
  (dual-mode). The registration API is the primary interface; the convention is a
  thin default that registers `.rte.enrich.<X>` for every `<X>Raw/<X>` pair found.

The core must pass the full core e2e suite on macOS and Linux before any component work
begins. It is also the home of the "reference-architecture reasoning" documentation:
error contract, reconnection and fallback table, runbook, capacity method.

### 6.2 Component: intraday-writedown (from `tick-x/`)

Purpose: bound the data-loss window and the RDB memory footprint, and keep queries off
the writedown path.

Processes added: `IDB`, `CHAINED_RDB`. Core process overridden: `RDB` (writedown role).
Core processes extended: `TP` (shed-subscriber registry and watermark relay), `GW`
(`` `idb `` tier).

Mechanics (unchanged from tick-x): periodic flush to `<IDB_DIR>/today/<i>/`, atomic
watermark file, watermark relayed through the TP so shedding is ordered after data
delivery, periodic backstop, EOD merge into a sorted `p#sym` date partition, replay
safety through `.rdb.applyWatermark`, UTC cutoff.

Attachment: `-ext components/intraday-writedown/src/tp-ext.q` on the TP adds
`shedSubs/regShed/broadcastWatermark` through `.u.hooks`; `-ext .../gw-ext.q` registers
tier `` `idb `` with `IDB_PORT`; the launcher starts IDB before the RDB, launches
`CHAINED_RDB`, and points the GW's `` `rdb `` tier at `CHAINED_RDB_PORT`.

Depends on: core only.

Composed picture: today's `tick-x/` exactly, including the 8-process topology, the
`` `all `` fan-out returning `` `rdb`idb`hdb ``, and the `/<table>/idb` sample endpoints.

Interaction notes: with query-scaling attached as well, read replicas would become
chained RDBs that shed on the watermark, and the IDB becomes a fourth peer type for the
QP. That combination is a stated goal but not part of the first implementation;
dual-mode's ADR 002 records that it currently has no IDB.

### 6.3 Component: query-scaling (from dual-mode `query` module)

Purpose: concurrency and read isolation for the query path without changing the
streaming path.

Processes added: `QR`, `QP_N`, `RDB_N` (follower), `HDB_N` (data-only), `REST_GW_N`.
Core processes extended: `GW` (dispatch strategy replaced by deferred-sync through QR),
`RDB` (leader broadcasts EOD reload to every peer HDB; `.rdb.addHdb`), `TP` (leader
failover action in `.u.RDB_CONNECTIONS`).

Mechanics: as inventoried in §3.2. The REST adapter pool replaces the core GW's
in-process kx.rest listener: when this component is attached the GW stops serving HTTP
and the REST_GWs serve `REST_PORT` via SO_REUSEPORT; the `.endpoints` analytics format is
unchanged, so `samples/analytics/*.q` load in either place.

Attachment: `-ext .../gw-ext.q` replaces `.kxgw.dispatch` with the QR path and installs
`REQUESTS`, `.kxgw.callback/.kxgw.cancel`, the timeout sweep and the QR reconnect timer;
`-ext .../rdb-ext.q` adds the follower role and EOD peer broadcast; `-ext .../tp-ext.q`
adds `.u.failoverRDB` to the `.z.pc` hook chain; `scripts/hooks.sh` contributes triplet
and REST_GW launch, `scale.sh`, `wait-ready.q`, topology-aware `monitor.sh` and
`restart.sh` names.

Depends on: core only.

Composed picture: dual-mode's `startup.sh -p realtime,query -m N` without the vector
features: the arch diagram's GW → QR → QP → RDB_N/HDB_N path with the leader RDB separate.

### 6.4 Component: query-api (from `api.q`, `api-cmp.q`, `config/catalog.q`)

Purpose: a validated, schema-aware query surface that is safe to expose to non-q callers
(REST adapters, MCP, applications) and a deployment catalog that states which tables live
on which tiers.

Processes added: none. Core process extended: `GW` (loads schemas, `api.q`, runs
`.api.init`); any process that wants placement information loads `utils/catalog.q`.

Mechanics: as inventoried in §3.3. The catalog stays optional for the core: when
`CATALOG_FILE` is unset the core behaves as today (every table on every tier, RDB
subscribes to everything); when set, `.catalog.placement` validates `.api.query`
targets and `.catalog.streaming` restricts RDB subscription and EOD.

Attachment: `-ext .../gw-ext.q`; `utils/catalog.q` loaded by `core/utils/main.q` only
when `CATALOG_FILE` is set.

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
| core | `tick/` | exists (needs hardening backports) |
| core + intraday-writedown | `tick-x/` | exists as a copy; to be re-expressed as a component |
| core + query-scaling | dual-mode `-p realtime,query` with `VECTOR_HDB_COUNT=0` | exists inside dual-mode; to be extracted |
| core + query-api + batch-ingest + dual-mode | dual-mode without triplets | new combination; dual-mode code supports it in principle (single HDB is the writer) |
| core + query-scaling + query-api + batch-ingest + dual-mode (+ doc-ingest, gpu, mcp) | the dual-mode reference | exists in the dual-mode repository |
| core + intraday-writedown + query-scaling | chained replicas that shed; IDB as a QP peer | future; not implemented anywhere today |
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

## 9. Open decisions

1. **Component granularity**: query-api is separated from dual-mode so MCP can attach to a
   structured-only stack. If that use case is not wanted, query-api folds into
   query-scaling and the component count drops to seven.
2. **RTE convention**: keep both the registration API and the raw/final convention
   (recommended), or standardise on one and provide a shim.
3. **`` `both `` → `` `all ``**: renaming in the core breaks `tick/` callers but removes a
   special case for every tier-adding component. Recommended: accept `` `both `` as an
   alias for one release.
4. **Catalog in core**: optional (recommended) or mandatory. Mandatory simplifies
   components but adds a required file to the simplest deployment.
5. **Diagram set**: one per component plus one composed diagram, or per combination in
   the matrix. Recommended: per component, with the composed one being the existing
   dual-mode diagram re-drawn in the repo's sketch style.
