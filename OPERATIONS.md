# Operations guide

How to run the core tick stack with any set of components on one host, as an operator: what
each component needs installed, the attach recipe, every process and port, what to check after
startup, and which compositions have been run end to end through this exact path. Everything
below was executed on macOS with the lifecycle scripts and the shipped sample data; the Linux
path is the same scripts.

The design is in [ARCHITECTURE.md](ARCHITECTURE.md); the core's own settings and hooks are in
[core/README.md](core/README.md); each component's internals are in its
`components/<name>/README.md`.

## Prerequisites

### Everything

- A licensed KDB-X runtime with `q` on `PATH` and these modules under `$QPATH` (default
  `~/.kx/mod`): `kx.log`, `kx.printf`, `kx.rest` (install steps in
  [core/README.md](core/README.md#prerequisites)). Check once:

  ```bash
  q -q <<'EOF'
  .l:use`kx.log; .r:use`kx.rest; .p:use`kx.printf; -1 "modules ok"; exit 0
  EOF
  ```

- Bash 3.2 or later (macOS `/bin/bash` is enough), `curl`, `lsof` or equivalent to check ports.
- Python 3 for the test harnesses and for the Python-side components below.
- Free ports. The shipped defaults are listed in the [component table](#components-processes-ports-settings);
  check before the first start:

  ```bash
  lsof -nP -i :5010-5060 -i :8000      # must print nothing
  pgrep -fl -- '-procName'             # must print nothing (no stack of this checkout running)
  ```

### Per component

| Component | Needs beyond the core |
| --- | --- |
| intraday-writedown | nothing |
| query-scaling | nothing (`-m N` chooses the worker count) |
| query-api | nothing |
| batch-ingest | nothing; a delimited file to load |
| dual-mode | `kx.ai` module (HNSW/BM25; `use\`kx.ai` must succeed on the HDB host); a Python venv for the pipeline: `python3 -m venv components/dual-mode/.venv && components/dual-mode/.venv/bin/pip install -r components/dual-mode/requirements.txt`; the embedding model cached offline once: `./components/dual-mode/scripts/prestage-models.sh -e .env` (needs internet that one time; `HF_HUB_OFFLINE=1` afterwards) |
| doc-ingest | dual-mode's prerequisites; for tokenize-on-write (`INGEST_TOKENIZE=1`, the default) `pip install pykx` into the dual-mode venv so q can load `pykx.q`; without it the listener runs dense-only and says so in its log |
| gpu | dual-mode's prerequisites; for a live `cagra0` an NVIDIA GPU host with the `kx.cuvs` module and `libcuvs` (`CUVS_LIB_PATH`), see [components/gpu/README.md](components/gpu/README.md#packaging-the-gpu-stack-what-a-server-needs). Without them the stack starts and `cagra0` is reported unavailable |
| mcp | query-api; [`uv`](https://docs.astral.sh/uv/) on `PATH` (the first start runs `uv sync --frozen` in `components/mcp/kdb-x-mcp-server/`, several hundred MB with torch); with dual-mode also the cached embedding model |
| deploy | not attachable; Docker / Helm / Terraform tooling, see its README |

## The attach recipe

Every composition is the same five steps. Components are attached by name; dependencies are
added automatically (`-c doc-ingest` brings `dual-mode`, `query-api` and `batch-ingest`).

### 1. Write an env file

Only what you change; `samples/env/core.env` and each attached `component.env` fill the gaps.
Paths must be absolute. A minimal file that keeps runtime state out of the checkout:

```bash
cat > /srv/tick/stack.env <<'EOF'
export TPLOG_DIR=/srv/tick/tplogs
export HDB_DIR=/srv/tick/hdb
export IDB_DIR=/srv/tick/idb              # intraday-writedown staging
export PROCESS_LOG_DIR=/srv/tick/proclogs
export FH_TIMER=5000                      # sample feed every 5 s (default 60 s)
EOF
```

Component data that is not the database itself lands beside `HDB_DIR`: dual-mode indexes in
`<parent of HDB_DIR>/aiu/<procName>/`, enrichment CSVs in `<parent>/embeddings/`, the GPU
artifact in `<parent>/cagra/`. Point `HDB_DIR` at a directory of its own, as above.

Running with no `-e` uses the checkout's `app/` directory and the default ports.

### 2. Start

```bash
./core/scripts/startup.sh -e /srv/tick/stack.env -c <name>[,<name>...] [-m N] [-s secondaries]
./core/scripts/startup.sh -e /srv/tick/stack.env -c all -m 2       # every component except deploy
```

The header lists the config, the scale, one summary line per attached component (flush
interval, worker count, model, ports), then one `Started` line per process and a two-pass
`[OK]`/`[DEAD]` verification. Components then print their own readiness lines ("Waiting for 2
worker(s) to register with the QR... ready.", "Waiting for a vector-capable HDB... ready.",
"GPU index on HDB: ...", "Waiting for the MCP server /health... ready."). Exit status is
non-zero if any process died during initialisation; the reason is in
`$PROCESS_LOG_DIR/startup.log` and the process's own `<NAME>_<timestamp>.log`.

The attached set, scale and env file are recorded in `$PROCESS_LOG_DIR/.topology`, so the
other scripts only need the same `-e`.

### 3. Verify

```bash
./core/scripts/monitor.sh status -e /srv/tick/stack.env     # [OK]/[DEAD] per q process, exit 1 if any is down
./components/mcp/scripts/mcp.sh status -e /srv/tick/stack.env   # the MCP server (not a q process)
```

### 4. Smoke query

Through the gateway, from any q client:

```q
h:hopen `::5013
h ".kxgw.tiers[]"                              / `rdb`hdb, plus `idb with intraday-writedown
h (`.kxgw.query; `all; "count energy")         / one count per tier
```

The sample feed publishes its first rows one `FH_TIMER` after the FH starts, so the first
`rdb` count may be 0. With query-api attached, `.api.qsql[`rdb;"select count i by sym from
energy"]`; with dual-mode, `.api.listIndexes[]` and `.api.searchVec`; with doc-ingest,
`(hopen `::5020) (`.rag.ping;`)` answers `` `pong ``; with mcp, `curl localhost:8000/health`
answers `ok`. REST: `curl "localhost:5013/energy/meta"` on the core GW, or port 5019 when
query-scaling is attached (the GW's own REST listener is then off).

### 5. Restart one process, stop everything

```bash
./core/scripts/restart.sh <PROC> -e /srv/tick/stack.env    # TP RDB HDB FH RTE GW or any component process
./core/scripts/shutdown.sh -e /srv/tick/stack.env
pgrep -fl -- '-procName'                                   # nothing left
```

After restarting a database process (RDB, HDB, IDB, CHAINED_RDB) the GW reconnects on its next
timer tick (60 s); `h ".kxgw.reconnect[]"` does it at once. Until then that tier answers
`` `error`msg!("No available RDB";"") `` inside the `all` dictionary. Query-scaling workers
and the MCP server reconnect on their own. Shutdown kills only q processes launched from this
checkout by this user whose `-procName` and configured port match the recorded topology, stops
the MCP server, and leaves a watchdog pause flag that the next `startup.sh` clears.

## Components: processes, ports, settings

Ports are the shipped defaults; every one is an env variable. Nothing below collides, so any
combination can run on one host with no port changes.

| Component | Processes it adds | Ports (variable) | Settings most often changed | What to check after startup |
| --- | --- | --- | --- | --- |
| core | TP, RDB, HDB, FH, RTE, GW | 5010 TP (`TICK_PORT`), 5011 RDB, 5012 HDB, 5013 GW q-IPC + REST (`GW_PORT`), 5014 FH, 5016 RTE | `HDB_DIR TPLOG_DIR PROCESS_LOG_DIR FH_TIMER LOG_LEVEL QUERY_TIMEOUT` | `monitor.sh status` 6/6 OK; `.kxgw.query[`all;"count energy"]` |
| intraday-writedown | IDB (before the core RDB), CHAINED_RDB; the core RDB runs `-role writedown` | 5015 IDB (`IDB_PORT`), 5017 CHAINED_RDB (`CHAINED_RDB_PORT`); the GW's `rdb` tier points at 5017 | `IDB_DIR FLUSH_INTV_MIN` (default 5 min) | `.kxgw.tiers[]` is `` `rdb`hdb`idb ``; after the first flush `IDB_DIR/today/<i>/` and `IDB_DIR/.watermark` exist |
| query-scaling | QR (before the core), per worker i: RDB_i, HDB_i, QP_i; REST_GW_j adapters | 5018 QR (`QR_PORT`), 5019 REST adapters (`REST_PORT`, shared), workers from 5040 (`PARALLEL_PORT_RANGE_START`): RDB_i = base+3i, HDB_i = +1, QP_i = +2 | `-m N` workers, `REST_GW_COUNT`, `REQ_TIMEOUT`, `MAX_QUEUE_DEPTH` | "Waiting for N worker(s) ... ready."; `scale.sh status -e`; REST on 5019 (the GW's REST is off); `(hopen `::5018) "select from WORKERS"` all `alive` |
| query-api | none (extends the GW) | — | — | `h ".api.tables[]"`; `.api.qsql[`rdb;"exec .q.system from energy"]` is rejected |
| batch-ingest | none persistent (`BATCH` one-shot loader) | — | `RELOAD_CONCURRENCY` | `batch-load.sh -e ... -f <csv> -t <table> -d <date>` then the date appears on the `hdb` tier without a restart |
| dual-mode | none (extends HDB and GW; adds the `content`/`vectors` tables) | — | `EMBED_MODEL EMBED_DIMS EMBED_METRIC`, with query-scaling `VECTOR_HDB_COUNT` | "Waiting for a vector-capable HDB... ready."; `.api.listIndexes[]`; `(hopen `::5012) ".hdb.capabilityFlags[]"`; index files under `<parent of HDB_DIR>/aiu/HDB/` |
| doc-ingest | INGEST | 5020 (`INGEST_PORT`) | `INGEST_TOKENIZE INGEST_PYTHON` | "Waiting for INGEST to answer .rag.ping... ready."; `tokenizer ready` in the INGEST log (or the dense-only warning) |
| gpu | none (extends the designated HDB and the GW) | — | `CUVS_ENABLE CUVS_LIB_PATH CUVS_HDB_COUNT CAGRA_INDEX_HOME` | the startup line "GPU index on HDB: ..." — a live index, or `kx.cuvs unavailable — cagra0 not served (hnsw0/bm25 unaffected)`; `(hopen `::5012) ".hdb.cuvs.status[]"` |
| mcp | the Python MCP server (not a q process; `mcp.sh`, pid file in `PROCESS_LOG_DIR`) | 8000 (`MCP_PORT`, HTTP) | `MCP_HOST MCP_PORT MCP_AUTOSTART EMBED_DEVICE` | `curl localhost:8000/health` → `ok`; `/ready` JSON; `mcp.sh status -e`; search tools appear in the tool list only with dual-mode |

`monitor.sh` watches q processes only; the MCP server is reported by `mcp.sh status` and
`/health`.

## Compositions run through this path

Each row was started from an empty data directory with the recipe above, verified with
`monitor.sh status`, smoke-queried through the GW, had one process restarted with
`restart.sh`, and was stopped with `shutdown.sh` leaving no process behind. Startup time is
wall-clock from `startup.sh` to "Stack started" on a laptop.

| `-c` | Processes | Startup | Smoke and checks that passed | Restarted |
| --- | --- | --- | --- | --- |
| (core only) | 6 | 3 s | `` `rdb`hdb!5 0 ``; `/energy/meta` REST | RDB |
| `intraday-writedown` | 8 | 2 s | `` `rdb`hdb`idb!1 0 0 ``; tiers disjoint after a flush | IDB, RDB |
| `query-scaling -m 2` | 14 | 3 s | `all` through the router; REST on 5019; `scale.sh status`; both workers alive | QP_1 |
| `query-api` | 6 | 3 s | `.api.query`, `.api.qsql`, `.api.tables`; `.q.system` rejected | GW |
| `batch-ingest` | 6 | 2 s | sample energy CSV → `2022.01.01`, 1228 rows on `hdb` without restart; `reload-hdb.sh` | HDB |
| `dual-mode` | 6 | 3 s | DUKES PDF → 17 chunks → `batch-load.sh -t content` → `enrich.sh` with the real MiniLM model (6 s) → `.api.searchVec` returns the chapter's pages; `.api.listIndexes[]` shows `hnsw0`, `bm25`; index reloaded from disk after an HDB restart | HDB |
| `doc-ingest` | 7 | 6 s | `.rag.ping/createCollection/insert/listCollections/search`; today's `content`/`vectors` partitions written; tokens present (pykx tokenizer) | INGEST |
| `gpu` (macOS, no kx.cuvs) | 6 | 3 s | starts; reports `kx.cuvs unavailable — cagra0 not served`; `cuvsCapable` false; `cagra0` request returns a clear error while `hnsw0` serves | HDB |
| `mcp` | 6 + server | 6 s | `/health` `ok`, `/ready`; tool list (structured tools only); `kdbx_query` call; `mcp.sh status`; server stopped by `shutdown.sh` | MCP |
| `all -m 2` | 17 + server | 15 s | every readiness line; `all` keyed `rdb`hdb`idb` through the router; `.api.searchVec`; `searchVecGpu` rejected with "No QP workers available" (no GPU); `.rag.ping`; `/ready`; REST 5019 | CHAINED_RDB, QP_0 |
| `intraday-writedown,query-scaling -m 2` | 16 | 4 s | `all` keyed `rdb`hdb`idb` through the workers; REST `/energy/idb`; see the caveat below | RDB_1, IDB |

Also proven by the component harnesses (free ports, generated env): `query-api,query-scaling`,
`dual-mode,query-scaling` (`VECTOR_HDB_COUNT=2`), `doc-ingest,query-scaling`,
`gpu,query-scaling`, `mcp,dual-mode`.

### Known limits

- **`intraday-writedown` + `query-scaling`: `all` double counts after the first flush.** The
  worker replicas (RDB_i) are followers that keep the whole day; only the CHAINED_RDB sheds
  flushed rows. A query through the router therefore sees the flushed rows on both `rdb`
  (RDB_i) and `idb`. Measured with `FLUSH_INTV_MIN=1`: CHAINED_RDB 68 rows, RDB_0 69, IDB 1,
  `all` → `` `rdb`hdb`idb!69 0 1 ``. Query one tier at a time in this composition, or do not
  attach both, until replicas shed on the watermark (ARCHITECTURE.md §7).
- **`gpu` without `kx.cuvs`** (macOS, any host without the module and `libcuvs`): starts and
  degrades; `cagra0` is unavailable with the reason in the startup output, `.hdb.cuvs.status[]`
  and the HDB log. `hnsw0`/`bm25` are unaffected.
- **`deploy`** is a packaging layer, not a runtime component: `-c deploy` is rejected and
  `-c all` skips it.
- **More than one REST adapter on macOS** is demonstrative: SO_REUSEPORT load-balancing is a
  Linux kernel behaviour.
- **`mcp`** is not watched by `monitor.sh` (not a q process); use `mcp.sh status` or a
  supervisor. Its first start needs `uv` and network access for `uv sync`.
- **Two stacks of one checkout on one host** need different ports in their env files; shutdown
  scopes by `-procName` and port, so a stack never kills the other's processes.
- **The sample feed** publishes one `energyRaw` and one `weather` row per `FH_TIMER`; the first
  `rdb` count after startup is 0 until the first tick.

## Troubleshooting

| Symptom | Where to look |
| --- | --- |
| `[DEAD] <NAME>` at startup | `$PROCESS_LOG_DIR/startup.log` (q's stdout/stderr at launch), then `$PROCESS_LOG_DIR/<NAME>_<timestamp>.log` |
| `Unknown component: x` | the name must be a directory under `components/` with a `component.q` |
| `No available RDB` in a tier slot | that process is down or was just restarted: `monitor.sh status`, then `.kxgw.reconnect[]` on the GW |
| `Waiting for ... NOT READY` | the component's process log (QP_i, HDB, INGEST, `MCP_<timestamp>.log`) |
| `No topology record` from `monitor.sh` | the stack was never started with this `PROCESS_LOG_DIR`; pass the same `-e` as `startup.sh` |
| A tier missing from `.kxgw.tiers[]` | the component was not attached (`cat $PROCESS_LOG_DIR/.topology`) |
| `cagra0` errors | expected without `kx.cuvs`; `.hdb.cuvs.status[]` gives the reason |
| MCP `/health` never answers | `$PROCESS_LOG_DIR/MCP_<timestamp>.log`; `uv` missing, venv sync failed, or the model is not cached |
