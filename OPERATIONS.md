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
| gpu | dual-mode's prerequisites; the `kx.cuvs` and `kx.gpu` modules (the manifest declares them, so `startup.sh` refuses `-c gpu`, and `-c all`, on a host where they are not installed unless `RA_SKIP_MODULE_CHECK=1` is set); for a live `cagra0` an NVIDIA GPU host with `libcuvs` (`CUVS_LIB_PATH`), see [components/gpu/README.md](components/gpu/README.md#packaging-the-gpu-stack-what-a-server-needs). With the skip and no GPU the stack starts and `cagra0` is reported unavailable |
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
./core/scripts/startup.sh -e /srv/tick/stack.env -c <name>[,<name>...] [-m N] [-s secondaries] [-n]
./core/scripts/startup.sh -e /srv/tick/stack.env -c all -m 2       # every component except deploy
./core/scripts/startup.sh -e /srv/tick/stack.env -c all,mcp -n     # dry run: validate and print, start nothing
```

The header lists the config (the absolute path of the `-e` file), the scale, one summary line
per attached component (flush interval, worker count, model, ports), then one `Started` line
per process and a two-pass `[OK]`/`[DEAD]` verification. Components then print their own
readiness lines ("Waiting for 2 worker(s) to register with the QR... ready.", "Waiting for a
vector-capable HDB... ready.", "GPU index on HDB: ...", "Waiting for the MCP server /health...
ready."). Exit status is non-zero if any process died during initialisation; the reason is in
`$PROCESS_LOG_DIR/startup.log` and the process's own `<NAME>_<timestamp>.log`. When a process
dies during initialisation the others are left running (no rollback): the output lists them as
`[UP] NAME port P` together with the `monitor.sh -e` command that relaunches the dead ones and
the `shutdown.sh -e` command that stops everything.

`startup.sh` exits 1 and starts nothing when `-m` is not a positive integer; when a `-c` name is
unknown, a template (`_*`), `deploy`, or part of a `requires` cycle (the path is printed); when
a process of this stack, meaning the same checkout on the same configured port, is already
running (the `[UP]` list and the way out are printed); or when a stack port is held by another
process (`[BUSY]`). `-m` with no attached component that scales is a warning, not an error.
`-n` runs every one of these checks, prints the header and `Would start: [...]`, and exits 0
without starting anything.

The attached set, scale, REST adapter count and env file are recorded in
`$PROCESS_LOG_DIR/.topology`, so `restart.sh`, `monitor.sh`, `shutdown.sh` and `scale.sh` only
need the same `-e`. The record describes the running stack: `scale.sh` keeps it current, and
the next `startup.sh` does not read it. A fresh start sizes itself from its own `-m` (or 1) and
from `REST_GW_COUNT` in the env every time.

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

`restart.sh` and `scale.sh` take their options in any position (`restart.sh -e E RDB` works).
A relative `-e` is resolved against the directory you run the script from, in every script.

After restarting a database process (RDB, HDB, IDB, CHAINED_RDB) the GW reconnects on its next
timer tick (60 s); `h ".kxgw.reconnect[]"` does it at once. Until then that tier answers
`` `error`msg!("No available RDB";"") `` inside the `all` dictionary. Query-scaling workers
and the MCP server reconnect on their own. Shutdown kills only q processes launched from this
checkout by this user whose `-procName` and configured port match the recorded topology, stops
the MCP server, and leaves a watchdog pause flag that the next `startup.sh` clears.

After `restart.sh TP` the RDB, RTE and FH reconnect on their own. The RDB and RTE lower their
housekeeping timer to `TP_RECONNECT_MS` (default 2000 ms, floor 250) while the tickerplant is
unreachable and restore it on reconnect, so both are resubscribed within a few seconds; the RDB
replays the day's log on reconnect and comes back complete. The RTE does not replay: raw rows
the TP received while the RTE was disconnected are never enriched, so the final tables
(`energy` from `energyRaw`, `weatherHeatIndex` from `weather`) miss them for good while the raw
tables in the TP log are complete. Keep TP restarts to quiet periods. After one, compare
`count energyRaw` in the TP log with `count energy` on the RDB and re-enrich from the log if the
difference matters. The fix is the subscriber helper's replay mode
(`reports/2026-11-04-subscriber-helper-spec.md`), not built yet.

Under query-scaling `restart.sh RDB` does not hand end of day back to the core RDB. The TP's
registry is authoritative: when the leader's connection dropped the TP promoted a follower and
gave it every announced HDB reload list, and the returning `-role leader` RDB rejoins as a
follower. There is always exactly one leader; the next end of day is saved once and reloads the
core HDB and every worker HDB. Which follower is promoted is whichever connected to the TP first
(RDB_0 and RDB_1 start together, so either). A failed save on any RDB logs
`END OF DAY SAVE FAILED`, keeps the rows in memory, and sets `.rdb.eodFailed` (metric
`rdb_eod_failed`); fix the cause and run `.u.end[date]` on that RDB.

`restart.sh MCP` returns once `/health` answers again (up to 180 s on a first start while the
venv syncs and the model loads); `NOT READY` is exit 1 from the hook. `mcp.sh stop|status` act
on this stack's server only: the pid in `$PROCESS_LOG_DIR/MCP.pid`, else the process listening
on this stack's `MCP_PORT` when it is this checkout's server binary. `mcp.sh` with no action
defaults to `start`.

## Components: processes, ports, settings

Ports are the shipped defaults; every one is an env variable. Nothing below collides, so any
combination can run on one host with no port changes.

| Component | Processes it adds | Ports (variable) | Settings most often changed | What to check after startup |
| --- | --- | --- | --- | --- |
| core | TP, RDB, HDB, FH, RTE, GW | 5010 TP (`TICK_PORT`), 5011 RDB, 5012 HDB, 5013 GW q-IPC + REST (`GW_PORT`), 5014 FH, 5016 RTE | `HDB_DIR TPLOG_DIR PROCESS_LOG_DIR FH_TIMER LOG_LEVEL QUERY_TIMEOUT`; `TP_RECONNECT_MS` (default 2000: RDB/RTE reconnect cadence while the TP is down; the housekeeping period is lowered to it and restored on reconnect, floor 250) | `monitor.sh status` 6/6 OK; `.kxgw.query[`all;"count energy"]` |
| intraday-writedown | IDB (before the core RDB), CHAINED_RDB; the core RDB runs `-role writedown` | 5015 IDB (`IDB_PORT`), 5017 CHAINED_RDB (`CHAINED_RDB_PORT`); the GW's `rdb` tier points at 5017 | `IDB_DIR FLUSH_INTV_MIN` (default 5 min) | `.kxgw.tiers[]` is `` `rdb`hdb`idb ``; after the first flush `IDB_DIR/today/<i>/` and `IDB_DIR/.watermark` exist |
| query-scaling | QR (before the core), per worker i: RDB_i, HDB_i, QP_i; REST_GW_j adapters | 5018 QR (`QR_PORT`), 5019 REST adapters (`REST_PORT`, shared), workers from 5040 (`PARALLEL_PORT_RANGE_START`): RDB_i = base+3i, HDB_i = +1, QP_i = +2 | `-m N` workers, `REST_GW_COUNT`, `REQ_TIMEOUT`, `MAX_QUEUE_DEPTH` | "Waiting for N worker(s) ... ready."; `scale.sh status -e`; REST on 5019 (the GW's REST is off); `(hopen `::5018) "select from WORKERS"` all `alive` |
| query-api | none (extends the GW) | — | — | `h ".api.tables[]"`; `.api.qsql[`rdb;"exec .q.system from energy"]` is rejected |
| batch-ingest | none persistent (`BATCH` one-shot loader) | — | `RELOAD_CONCURRENCY` | `batch-load.sh -e ... -f <csv> -t <table> -d <date>` then the date appears on the `hdb` tier without a restart |
| dual-mode | none (extends HDB and GW; adds the `content`/`vectors` tables) | — | `EMBED_MODEL EMBED_DIMS EMBED_METRIC`, with query-scaling `VECTOR_HDB_COUNT` | "Waiting for a vector-capable HDB... ready."; `.api.listIndexes[]`; `(hopen `::5012) ".hdb.capabilityFlags[]"`; index files under `<parent of HDB_DIR>/aiu/HDB/` |
| doc-ingest | INGEST | 5020 (`INGEST_PORT`) | `INGEST_TOKENIZE INGEST_PYTHON` | "Waiting for INGEST to answer .rag.ping... ready."; `tokenizer ready` in the INGEST log (or the dense-only warning) |
| gpu | none (extends the designated HDB and the GW) | — | `CUVS_ENABLE CUVS_LIB_PATH CUVS_HDB_COUNT CAGRA_INDEX_HOME` | the startup line "GPU index on HDB: ..." — a live index, or `kx.cuvs unavailable — cagra0 not served (hnsw0/bm25 unaffected)`; `(hopen `::5012) ".hdb.cuvs.status[]"` |
| mcp | the Python MCP server (not a q process; `mcp.sh`, pid file in `PROCESS_LOG_DIR`) | 8000 (`MCP_PORT`, HTTP) | `MCP_HOST MCP_PORT MCP_AUTOSTART EMBED_DEVICE` | `curl localhost:8000/health` → `ok`; `/ready` JSON; `mcp.sh status -e`; search tools appear in the tool list only with dual-mode; `kdbx_run_sql_query` is never listed against the gateway (no SQL interface there), clients use `kdbx_run_q_sql_query` or `kdbx_query` |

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
| `gpu` (macOS, no kx.cuvs, `RA_SKIP_MODULE_CHECK=1`) | 6 | 3 s | starts; reports `kx.cuvs unavailable — cagra0 not served`; `cuvsCapable` false; `cagra0` request returns a clear error while `hnsw0` serves | HDB |
| `mcp` | 6 + server | 6 s | `/health` `ok`, `/ready`; tool list (structured tools only); `kdbx_query` call; `mcp.sh status`; server stopped by `shutdown.sh` | MCP |
| `all -m 2` | 17 + server | 15 s | every readiness line; `all` keyed `rdb`hdb`idb` through the router; `.api.searchVec`; `searchVecGpu` rejected with "No QP workers available" (no GPU); `.rag.ping`; `/ready`; REST 5019 | CHAINED_RDB, QP_0 |
| `intraday-writedown,query-scaling -m 2` | 16 | 4 s | `all` keyed `rdb`hdb`idb` through the workers; REST `/energy/idb`; see the caveat below | RDB_1, IDB |

On a host without `kx.cuvs` and `kx.gpu` the `gpu` and `all` rows need `RA_SKIP_MODULE_CHECK=1`
(the 2026-11-04 bug hunt reran both that way). On the Linux L4 host with both modules installed
the gpu harness proved `cagra0` live: 61/61 plain, 66/66 with query-scaling
(`reports/2026-10-30-cagra.md`).

Also proven by the component harnesses (free ports, generated env): `query-api,query-scaling`,
`dual-mode,query-scaling` (`VECTOR_HDB_COUNT=2`), `doc-ingest,query-scaling`,
`gpu,query-scaling`, `mcp,dual-mode`. The 2026-11-05 counts are in
`reports/2026-11-05-e2e-verification.md`: core 69, query-scaling 79, routing 55 and 62,
query-api 60 plain and scaled, intraday-writedown 60, batch-ingest 57, dual-mode 84 plain, 84
strict, 87 scaled, doc-ingest 69 and 71 scaled; mcp 73 and 79 with dual-mode
(`reports/2026-11-05-fix-mcp.md`).

### Known limits

- **`intraday-writedown` + `query-scaling`: `all` double counts after the first flush.** The
  worker replicas (RDB_i) are followers that keep the whole day; only the CHAINED_RDB sheds
  flushed rows. A query through the router therefore sees the flushed rows on both `rdb`
  (RDB_i) and `idb`. Measured with `FLUSH_INTV_MIN=1`: CHAINED_RDB 68 rows, RDB_0 69, IDB 1,
  `all` → `` `rdb`hdb`idb!69 0 1 ``. Query one tier at a time in this composition, or do not
  attach both, until replicas shed on the watermark (ARCHITECTURE.md §7).
- **`gpu` without `kx.cuvs` and `kx.gpu`** (macOS, any host without the modules): `startup.sh`
  refuses `-c gpu` and `-c all` before anything starts, naming the module and the module roots
  it searched. `RA_SKIP_MODULE_CHECK=1` starts the stack anyway; it then degrades: `cagra0` is
  unavailable with the reason in the startup output, `.hdb.cuvs.status[]` and the HDB log, and
  `hnsw0`/`bm25` are unaffected.
- **`deploy` and the templates** are not attachable: `-c deploy` and `-c _template` (any `_*`)
  are rejected with a message saying why, and `all` skips them. `all` may be combined with
  names (`-c all,mcp` is the same as `-c all`).
- **Partitions are completed at end of day.** Every end of day (core and intraday-writedown)
  runs `.rdb.fillPartitions` before the HDBs reload: each date partition under `HDB_DIR` gets an
  empty splay for every catalog-partitioned table it lacks, so a one-table batch load, a
  document-ingest date or an EOD that skipped an empty table no longer makes `hdb` queries fail
  with `./<date>/<table>. OS reports: No such file`. The loaders (`batch-load.sh`, `enrich.sh`,
  doc-ingest) run `.Q.chk` after their own writes. If a query does fail that way (a partition
  written by hand), run `.Q.chk[`:$HDB_DIR]` once and `reload-hdb.sh`.
- **A TP restart loses enrichment.** The RTE never replays, so rows published while it was
  disconnected (a few seconds with `TP_RECONNECT_MS`) are missing from the enriched tables for
  good; see §5.
- **`query-scaling` leader choice is not configurable.** On leader loss the TP promotes the
  first alive follower in connection order; which replica that is depends on startup timing.
  End of day is correct either way.
- **More than one REST adapter on macOS** is demonstrative: SO_REUSEPORT load-balancing is a
  Linux kernel behaviour.
- **`mcp`** is not watched by `monitor.sh` (not a q process); use `mcp.sh status` or a
  supervisor. Its first start needs `uv` and network access for `uv sync`. `kdbx_run_sql_query`
  is not offered against the gateway (no SQL interface there).
- **Two stacks of one checkout on one host** need different ports and `PROCESS_LOG_DIR` in
  their env files. `shutdown.sh` scopes q processes by `-procName` and port, and `mcp.sh
  stop|status` act on the stack's own server (the pid in `$PROCESS_LOG_DIR/MCP.pid`, else the
  process listening on that stack's `MCP_PORT` when it is this checkout's server binary), so a
  stack never kills the other's processes. With `MCP_TRANSPORT=stdio` there is no port, so keep
  the pid file. A second `startup.sh` of the same stack is refused; a second stack on other
  ports is allowed.
- **The sample feed** publishes one `energyRaw` and one `weather` row per `FH_TIMER`; the first
  `rdb` count after startup is 0 until the first tick.

## Troubleshooting

| Symptom | Where to look |
| --- | --- |
| `[DEAD] <NAME>` at startup | `$PROCESS_LOG_DIR/startup.log` (q's stdout/stderr at launch), then `$PROCESS_LOG_DIR/<NAME>_<timestamp>.log`; the other processes are left running (`[UP]` list) |
| `Unknown component: x` | the name must be a directory under `components/` with a `component.q` |
| `Component x is not attachable` | `_*` directories are templates and `deploy` is the packaging layer; drop the name (`all` skips both) |
| `Component requires cycle: a -> b -> a` | fix `.comp.requires` in the named `component.q` files |
| `Invalid -m` | `-m` takes a positive integer (`1`, `2`, ...) |
| `-m N has no effect` | no attached component scales; attach `query-scaling` or drop `-m` |
| `this stack is already running` from `startup.sh` | the stack (or part of it) is up on these ports: `monitor.sh -e` to fill in dead members, `restart.sh NAME -e` for one, `shutdown.sh -e` first to start over |
| `port P is already in use by another process` | a foreign process holds a stack port: `lsof -nP -i :P`, or change the port in the env file |
| `Config file not found: x (looked for /abs/x)` | a relative `-e` is resolved against your current directory, not the checkout |
| `./<date>/<table>. OS reports: No such file` from the hdb tier | a partition lacks a table: `q -q <<< '.Q.chk[`:'$HDB_DIR']'` then `reload-hdb.sh -e <env>`; the next end of day does this itself |
| dual-mode: log says `vectors index DEGRADED`, `.hdb.capability[`vectorIndexDegraded]` is 1b | the live `vectors` rows could not be read or verified (usually the row above); the persisted index is still served. Fix the partitions, then `reload-hdb.sh --rebuild -e <env>`; `rm -r <parent of HDB_DIR>/aiu/<HDB procName>` forces a rebuild |
| dual-mode: `searchVec` succeeds with no results after a restart | before 2026-11-04 an empty rebuild over the good index; now impossible without `vectorIndexDegraded`. Check `.hdb.aiu.status[]` on the writer HDB |
| `END OF DAY SAVE FAILED` in an RDB log, `rdb_eod_failed` 1 | that RDB kept the day's rows in memory; fix the cause (usually `HDB_DIR` or the sym file) and run `.u.end[date]` on it |
| `No available RDB` in a tier slot | that process is down or was just restarted: `monitor.sh status`, then `.kxgw.reconnect[]` on the GW |
| `Waiting for ... NOT READY` | the component's process log (QP_i, HDB, INGEST, `MCP_<timestamp>.log`) |
| `No topology record` from `monitor.sh` | the stack was never started with this `PROCESS_LOG_DIR`; pass the same `-e` as `startup.sh` |
| A tier missing from `.kxgw.tiers[]` | the component was not attached (`cat $PROCESS_LOG_DIR/.topology`) |
| `cagra0` errors | expected without `kx.cuvs`; `.hdb.cuvs.status[]` gives the reason |
| MCP `/health` never answers | `$PROCESS_LOG_DIR/MCP_<timestamp>.log`; `uv` missing, venv sync failed, or the model is not cached |
