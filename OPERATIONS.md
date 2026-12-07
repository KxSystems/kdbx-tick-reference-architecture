# Operations guide

How to run, observe and recover the Tick-X stack on one host: the core tick processes plus any
set of components. It covers what to install, how to start and check a stack, every process
and port, what the storage layer guarantees, how the intraday writedown's saver (the WDB)
recovers, the CI jobs that test all of it, the known limits and a troubleshooting table.

The fastest way to see the system work, from the repository root, with `q` on `PATH`:

```bash
./core/scripts/startup.sh                      # core only: TP RDB HDB FH RTE GW on ports 5010-5016
./core/scripts/monitor.sh status               # [OK] per process
q -q <<< 'h:hopen `::5013; show h(`.kxgw.query;`all;"count energy"); exit 0'
curl "localhost:5013/energy/meta"              # the same gateway over REST
./core/scripts/shutdown.sh
```

That stack keeps its data under `app/` in the checkout. Everything after this section is the
same five steps with an env file of your own and components attached with `-c`.

| To do this | Read |
| --- | --- |
| Install what a component needs | [Prerequisites](#prerequisites) |
| Start, verify, query, restart and stop a stack | [Run a stack](#run-a-stack) |
| See every process, port and setting | [Components: processes, ports, settings](#components-processes-ports-settings) |
| Restart, scale, rotate logs, read metrics | [Day-to-day operation](#day-to-day-operation) |
| Understand who writes the HDB and when a day counts as saved | [Storage](#storage-who-writes-what-and-when-a-day-is-saved) |
| Operate the intraday writedown and its saver | [Intraday writedown: the WDB](#intraday-writedown-the-wdb) |
| See which compositions are tested, and by which CI job | [Compositions](#compositions-and-the-tests-that-cover-them), [CI](#ci) |
| Know what the system does not do | [Known limits](#known-limits) |
| Work from a symptom | [Troubleshooting](#troubleshooting) |

The design is in [ARCHITECTURE.md](ARCHITECTURE.md), where each behaviour lives in the code is
in [IMPLEMENTATION.md](IMPLEMENTATION.md), the core's own settings and hooks are in
[core/README.md](core/README.md), and each component's internals are in its
`components/<name>/README.md`.

## Prerequisites

### Everything

- A licensed KDB-X runtime with `q` on `PATH` and these modules where `use` finds them
  (`$QPATH`, `$QHOME/mod`, `~/.kx/mod`): `kx.log`, `kx.printf`, `kx.rest`. Check once:

  ```bash
  q -q <<'EOF'
  .l:use`kx.log; .r:use`kx.rest; .p:use`kx.printf; -1 "modules ok"; exit 0
  EOF
  ```

- Bash 3.2 or later (macOS `/bin/bash` is enough), `curl`, and `lsof` or an equivalent to
  check ports.
- Python 3 for the test harnesses and for the Python-side components below.
- Free ports. The shipped defaults are listed in the
  [component table](#components-processes-ports-settings); check before the first start:

  ```bash
  lsof -nP -i :5010-5060 -i :8000      # must print nothing
  pgrep -fl -- '-procName'             # must print nothing (no stack of this checkout running)
  ```

### Per component

| Component | Needs beyond the core |
| --- | --- |
| intraday-writedown | nothing to install; `HDB_DIR` on a filesystem with hard links (the saver lease) |
| query-scaling | nothing (`-m N` chooses the worker count) |
| query-api | nothing |
| batch-ingest | nothing; a delimited file to load |
| dual-mode | the `kx.ai` module (HNSW and BM25); a Python venv for the pipeline: `python3 -m venv components/dual-mode/.venv && components/dual-mode/.venv/bin/pip install -r components/dual-mode/requirements.txt`; the embedding model cached once: `./components/dual-mode/scripts/prestage-models.sh -e <env>` (needs internet that one time; the stack runs with `HF_HUB_OFFLINE=1`) |
| doc-ingest | dual-mode's prerequisites; for tokenize-on-write (`INGEST_TOKENIZE=1`, the default) `pip install pykx` into the dual-mode venv so q can load `pykx.q`; without it the listener runs dense-only and says so in its log |
| gpu | dual-mode's prerequisites; the `kx.cuvs` and `kx.gpu` modules; for a live `cagra0` index an NVIDIA GPU host with `libcuvs` (`CUVS_LIB_PATH`), see [components/gpu/README.md](components/gpu/README.md). `startup.sh` refuses `-c gpu` (and `-c all`) on a host without the two modules unless `RA_SKIP_MODULE_CHECK=1` is set; with the skip and no GPU the stack starts and `cagra0` is reported unavailable |
| mcp | query-api; [`uv`](https://docs.astral.sh/uv/) on `PATH` (the first start runs `uv sync --frozen --no-dev` in `components/mcp/kdb-x-mcp-server/`, which downloads torch); with dual-mode also the cached embedding model |
| deploy | not attachable; Docker, Helm and Terraform tooling, see [components/deploy/README.md](components/deploy/README.md) |

The launcher checks each attached component's manifest before it starts anything: the
component's `.comp.core` major must equal the major of `core/VERSION` (1.5.0), and every module
in `.comp.modules` must be installed.

## Run a stack

Every composition is the same five steps. Components are attached by name and their
dependencies are added automatically (`-c doc-ingest` brings `dual-mode`, `query-api` and
`batch-ingest`).

### 1. Write an env file

Write only what you change: `samples/env/core.env` and each attached component's
`component.env` fill the gaps. The file is plain `export X=value` lines and paths must be
absolute. A minimal file that keeps runtime state out of the checkout:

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

To run your own tables, point `SCHEMA_DIR` at your schema files and `CATALOG_FILE` at a catalog
that names each table (`q core/utils/catalog-gen.q -schemaDir <dir>` prints a starting one);
[samples/README.md](samples/README.md) describes the shipped ones. With no `-e` the stack uses
the checkout's `app/` directory and the default ports.

### 2. Start

```bash
./core/scripts/startup.sh -e /srv/tick/stack.env -c <name>[,<name>...] [-m N] [-s secondaries] [-n]
./core/scripts/startup.sh -e /srv/tick/stack.env -c all -m 2       # every component except deploy
./core/scripts/startup.sh -e /srv/tick/stack.env -c all,mcp -n     # dry run: validate and print, start nothing
```

`-c all` attaches `gpu`. On a host without the `kx.cuvs` and `kx.gpu` modules a `-c all`
command, the dry run included, exits 1 before anything is validated or started; put
`RA_SKIP_MODULE_CHECK=1` in front of it to run every component without the GPU index
([Known limits](#known-limits)).

The header lists the config (the absolute path of the `-e` file), the scale, one summary line
per attached component, the schema directory and the catalog. One `Started` line per process
follows, then a two-pass `[OK]`/`[DEAD]` verification, then each component's readiness line:

```
Waiting for 2 worker(s) to register with the QR... ready.
Waiting for a vector-capable HDB... ready.
Waiting for INGEST to answer .rag.ping... ready.
GPU index on HDB:     <the result of .hdb.cuvs.status[]>
Waiting for the MCP server /health... ready.
```

The exit status is non-zero if any process died during initialisation; the reason is in
`$PROCESS_LOG_DIR/startup.log` and in the process's own `<NAME>_<timestamp>.log`. The other
processes are left running (there is no rollback): the output lists them as `[UP] NAME port P`
with the `monitor.sh -e` command that relaunches the dead ones and the `shutdown.sh -e` command
that stops everything.

`startup.sh` exits 1 and starts nothing when:

- `-m` is not a positive integer;
- a `-c` name is unknown, a template (`_*`), `deploy`, or part of a `requires` cycle (the path
  is printed);
- a component's core major or a required module does not match the host;
- a process of this stack (the same checkout on the same configured port) is already running:
  the `[UP]` list and the way out are printed;
- a stack port is held by another process (`[BUSY]`).

`-m` with no attached component that scales is a warning. `-n` runs every one of these checks,
prints the header and `Would start: [...]`, and exits 0.

The attached set, the scale, the REST adapter count and the env file are recorded in
`$PROCESS_LOG_DIR/.topology`, so `restart.sh`, `monitor.sh`, `shutdown.sh` and `scale.sh` only
need the same `-e`. The record describes the running stack: `scale.sh` keeps it current, and
the next `startup.sh` does not read it. A fresh start sizes itself from its own `-m` (or 1) and
from `REST_GW_COUNT` in the env every time.

**Starting without a TP log.** With `REALTIME_PERSIST=0` nothing replays what a subscriber
missed, so `startup.sh` holds the feed back until the subscribers are on the TP. It waits for
the core RDB through `core/scripts/lib/wait-sub.q` (a probe that polls the TP's RDB registry)
and prints `RDB is subscribed to the TP` before it starts the FH and the RTE. With
intraday-writedown attached it starts the WDB right after the TP and prints `WDB registered as
the saver before the feed starts`. Each wait gives up with a `WARN` after `RDB_START_WAIT_S` or
`WDB_START_WAIT_S` seconds (30 each) and the start carries on. With a TP log neither wait runs.

### 3. Verify

```bash
./core/scripts/monitor.sh status -e /srv/tick/stack.env         # [OK]/[DEAD] per q process, exit 1 if any is down
./components/mcp/scripts/mcp.sh status -e /srv/tick/stack.env   # the MCP server (not a q process)
```

### 4. Smoke query

Through the gateway, from any q client:

```q
h:hopen `::5013
h ".kxgw.tiers[]"                              / `rdb`hdb, plus `idb with intraday-writedown
h (`.kxgw.query; `all; "count energy")         / one count per tier
```

The sample feed publishes one `energyRaw` and one `weather` row per `FH_TIMER`, starting one
interval after the FH starts, so the first `rdb` count may be 0.

| Attached | Check |
| --- | --- |
| query-api | ``h (`.api.qsql; `rdb; "select count i by sym from energy")`` |
| dual-mode | `h ".api.listIndexes[]"`, `.api.searchVec` |
| doc-ingest | ``(hopen `::5020) (`.rag.ping;`)`` answers `` `pong `` |
| mcp | `curl localhost:8000/health` answers `ok` |
| REST | `curl "localhost:5013/energy/meta"` on the core GW, or port 5019 when query-scaling is attached (the GW's own REST listener is then off) |

**Errors over q-IPC.** The gateway and every `.api.*` entry point return an error as a
dictionary and never signal, so test for the `` `error `` key:

| What went wrong | Result |
| --- | --- |
| a query the API rejects | `` `error`msg!("Only select/exec queries allowed; got head: !";"") `` |
| a table the catalog does not place on the target | `` `error`msg!("Table is not available on requested target: x";"") `` |
| the query failed on a tier | `` `error`msg!("RDB query failed";"type") `` |
| a tier with no live connection | `` `error`msg!("No available RDB";"") ``, as the whole result or in that tier's slot of an `all` result |

**Errors over REST.** REST errors never come back as a 200. Both servers (the core GW's
listener and the query-scaling adapters) map the gateway's error dictionary and a handler's own
rejection through `core/utils/rest.q` to one JSON body, `{"code","text","details"}`, with the
class tag at the start of `details`:

| What went wrong | HTTP | `text` | `details` starts with |
| --- | --- | --- | --- |
| validation: unknown target or tier (`/energy/idb` without intraday-writedown), unknown table or column, a malformed typed parameter (`?d=notadate`, `?t1=garbage`) | 400 | `bad_request` | `BAD_REQUEST:` |
| no live connection for the tier, router or gateway not connected, no workers | 503 | `service_unavailable` | `UNAVAIL:` |
| queue full (query-scaling backpressure) | 503 | `busy` | `BUSY:` |
| request or database timeout | 504 | `gateway_timeout` | `TIMEOUT:` |
| the query failed on the tier (`HDB query failed: nosuchtable`) | 500 | `query_failed` | `QUERY:` |
| the client went away mid-request | 500 | `cancelled` | `CANCEL:` |

A missing required parameter is rejected by `kx.rest` itself:
`{"code":"400","text":"missing","details":"d"}`. An `all` result in
which every tier failed is signalled as an error; one in which only some tiers failed is a 200
whose JSON carries the error dictionary in the failed tier's slot, so the rows that did come
back are not lost. Unknown paths are 404.

### 5. Restart one process, stop everything

```bash
./core/scripts/restart.sh <PROC> -e /srv/tick/stack.env    # TP RDB HDB FH RTE GW or any component process
./core/scripts/shutdown.sh -e /srv/tick/stack.env
pgrep -fl -- '-procName'                                   # nothing left
```

`restart.sh` and `scale.sh` take their options in any position (`restart.sh -e E RDB` works).
A relative `-e` is resolved against the directory you run the script from, in every script.

`shutdown.sh` kills only q processes launched from this checkout by this user whose
`-procName` and configured port match the recorded topology, stops the MCP server, and leaves a
watchdog pause flag that the next `startup.sh` clears. A process of another stack in the same
checkout is listed as skipped and left running.

## Components: processes, ports, settings

Ports are the shipped defaults; every one is an env variable. Nothing below collides, so any
combination can run on one host with no port changes.

| Component | Processes it adds | Ports (variable) | Settings most often changed | What to check after startup |
| --- | --- | --- | --- | --- |
| core | TP, RDB, HDB, FH, RTE, GW | 5010 TP (`TICK_PORT`), 5011 RDB (`RDB_PORT`), 5012 HDB (`HDB_PORT`), 5013 GW q-IPC and REST (`GW_PORT`), 5014 FH (`FH_PORT`), 5016 RTE (`RTE_PORT`) | `HDB_DIR TPLOG_DIR PROCESS_LOG_DIR SCHEMA_DIR CATALOG_FILE FH_TIMER LOG_LEVEL QUERY_TIMEOUT REALTIME_PERSIST`; the rest in [Settings](#settings) | `monitor.sh status` 6/6 OK; ``.kxgw.query[`all;"count energy"]`` |
| intraday-writedown | IDB (before the core), WDB (after it, or right after the TP when there is no TP log); the core RDB runs `-role query` | 5015 IDB (`IDB_PORT`), 5017 WDB (`WDB_PORT`: health, metrics and operator calls, no queries); the GW's `rdb` tier stays on the core RDB, 5011 | `IDB_DIR`, `FLUSH_INTV_MIN` (5 min), `RDB_EOD_HOLD_MAX_MB` (1024), `WDB_SAVER_TIMEOUT_MS` (30000) | `.kxgw.tiers[]` is `` `rdb`hdb`idb ``; ``(hopen `::5017) ".wdb.status[]"`` shows `registered` 1b and `state` `` `idle ``; after the first flush `IDB_DIR/stage/<date>/0000000000_0_<n>/` exists |
| query-scaling | QR (before the core); per worker i: RDB_i, HDB_i, QP_i; REST_GW_j adapters | 5018 QR (`QR_PORT`), 5019 REST adapters (`REST_PORT`, shared), workers from 5040 (`PARALLEL_PORT_RANGE_START`): RDB_i = base+3i, HDB_i = +1, QP_i = +2 | `-m N` workers, `REST_GW_COUNT` (1), `REQ_TIMEOUT` (90 s), `MAX_QUEUE_DEPTH` (100) | "Waiting for N worker(s) ... ready."; `scale.sh status -e`; REST on 5019 (the GW's REST is off); ``(hopen `::5018) "select from WORKERS"`` all `alive` |
| query-api | none (extends the GW) | | | `h ".api.tables"`; ``.api.qsql[`rdb;"exec .q.system from energy"]`` is rejected |
| batch-ingest | none persistent (`BATCH` is a one-shot loader) | | `RELOAD_CONCURRENCY` (2), `RELOAD_STAGGER_SECS` (0) | `batch-load.sh -e ... -f <csv> -t <table> -d <date>`, then the date appears on the `hdb` tier without a restart |
| dual-mode | none (extends the HDB and the GW; adds the `content` and `vectors` tables) | | `EMBED_MODEL EMBED_DIMS EMBED_METRIC SEARCH_PARAM_MODE`; with query-scaling `VECTOR_HDB_COUNT` | "Waiting for a vector-capable HDB... ready."; `.api.listIndexes[]`; ``(hopen `::5012) ".hdb.capabilityFlags[]"``; index files under `<parent of HDB_DIR>/aiu/HDB/` |
| doc-ingest | INGEST | 5020 (`INGEST_PORT`) | `INGEST_TOKENIZE INGEST_PYTHON` | "Waiting for INGEST to answer .rag.ping... ready."; `tokenizer ready` in the INGEST log (or the dense-only warning) |
| gpu | none (extends the designated HDB and the GW) | | `CUVS_ENABLE CUVS_LIB_PATH CUVS_HDB_COUNT CAGRA_INDEX_HOME` | the startup line `GPU index on HDB: ...`: a live index, or `kx.cuvs unavailable — cagra0 not served (hnsw0/bm25 unaffected)`; ``(hopen `::5012) ".hdb.cuvs.status[]"`` |
| mcp | the Python MCP server (not a q process; `mcp.sh`, pid file in `PROCESS_LOG_DIR`) | 8000 (`MCP_PORT`, HTTP) | `MCP_HOST MCP_PORT MCP_AUTOSTART EMBED_DEVICE` | `curl localhost:8000/health` answers `ok`; `mcp.sh status -e`; the search tools appear in the tool list only with dual-mode |

`monitor.sh` watches q processes only; the MCP server is reported by `mcp.sh status` and
`/health`. Each component's full setting list is in its `component.env`, with one comment per
variable.

## Day-to-day operation

### Restarting a database process

After `restart.sh RDB`, `HDB` or `IDB` the GW reconnects on its own within `GW_RECONNECT_MS`
(default 5000 ms, floor 250): when a tier's handle drops the GW lowers its timer to that
cadence, and it restores the 60 s housekeeping period once every tier answers again.
`h ".kxgw.reconnect[]"` does it at once. Until then that tier answers
`` `error`msg!("No available RDB";"") `` (over REST: 503 for a single-tier route, 200 with the
error slot for an `all` result). Query-scaling workers and the MCP server reconnect on their
own.

`restart.sh MCP` returns once `/health` answers again (up to 180 s on a first start, while the
venv syncs and the model loads); `NOT READY` is exit 1 from the hook. `mcp.sh stop|status` act
on this stack's server only: the pid in `$PROCESS_LOG_DIR/MCP.pid`, else the process listening
on this stack's `MCP_PORT` when it is this checkout's server binary. `mcp.sh` needs an action
(`start|stop|restart|status`); with none, or an unknown one, it prints the usage and exits 1.

### Restarting the tickerplant

After `restart.sh TP` the RDB, the RTE and the FH reconnect on their own. The RDB and the RTE
lower their housekeeping timer to `TP_RECONNECT_MS` (default 2000 ms, floor 250) while the
tickerplant is unreachable and restore it on reconnect, so both are resubscribed within a few
seconds. The RDB replays the day's log on reconnect and comes back complete. With
intraday-writedown the WDB reconnects on the same cadence, recovers any day it has not closed
and replays the current day's log from its watermark
(see [the WDB](#intraday-writedown-the-wdb)).

The restarted TP resumes the day it was on. It takes its date from the newest
`<TPLOG_NAME><yyyy.mm.dd>` log in `TPLOG_DIR` when that log is dated today or later, otherwise
today. A forced `.u.endofday[]` leaves the TP a day ahead of the calendar, and a restart keeps
it there: it never reopens a day the RDB has already saved. To return a TP to the calendar date
after a forced end of day, stop it and move the later-dated log out of `TPLOG_DIR` before
restarting.

**A TP restart loses enrichment for the rows published while the RTE was away.** The RTE runs
on the shared subscriber helper (`core/utils/sub.q`) with replay `none`: it is stateless and
republishes what it enriches, so replaying the day's log would publish every enriched row a
second time. Raw rows the TP received while the RTE was disconnected are therefore never
enriched, and the final tables (`energy` from `energyRaw`, `weatherHeatIndex` from `weather`)
miss them, while the raw tables in the TP log are complete. Keep TP restarts to quiet periods.
After one, compare `count energyRaw` in the TP log with `count energy` on the RDB and re-enrich
from the log if the difference matters. `.sub.status[]` on the RTE (and on any process built on
the helper) shows the subscription's state, handle, replay status and reconnect count; the
`sub_*` metrics carry the same figures.

### Watchdog

`monitor.sh -e <env>` checks every process of the recorded topology and relaunches the dead
ones; `monitor.sh status -e <env>` only reports and exits 1 if any is down. It is a script, not
a daemon: run it by hand or from cron (for example every minute). A lock makes concurrent runs
exit instead of double-launching, and the pause flag `shutdown.sh` leaves
(`$PROCESS_LOG_DIR/.monitor-paused`) stops it resurrecting a stack that was stopped on purpose.
The repository ships no systemd units; unattended supervision on bare metal is cron plus
`monitor.sh`, or a supervisor of your own.

### Scaling the query path

With query-scaling attached, `components/query-scaling/scripts/scale.sh` changes the worker and
REST adapter counts of a running stack:

```bash
./components/query-scaling/scripts/scale.sh up 1 -e /srv/tick/stack.env        # add one RDB_i + HDB_i + QP_i
./components/query-scaling/scripts/scale.sh to 3 -e /srv/tick/stack.env        # exactly three workers
./components/query-scaling/scripts/scale.sh rest-to 2 -e /srv/tick/stack.env   # two REST adapters
./components/query-scaling/scripts/scale.sh status -e /srv/tick/stack.env
```

A new worker HDB is registered with the saver for end-of-day reloads: the leader RDB
(`.rdb.addHdb`), or the WDB (`.wdb.addHdb`) when intraday-writedown is attached. The counts are
written to the topology record, so `monitor.sh` and `restart.sh` follow them.

### End of day

Who saves the day depends on what is attached.

**Core only.** The TP sends `.u.end[date]`. The RDB (`-role leader`) builds the day aside,
commits it by rename, writes the closure record and tells the HDB to reload
([Storage](#storage-who-writes-what-and-when-a-day-is-saved)). A failed save keeps the rows in
the live tables: fix the cause and run `.u.end[date]` on that RDB.

**With query-scaling.** The TP elects the RDB that owns end of day by priority among the RDBs
that have replayed: the core RDB at 0, replicas at 100, component roles never (null) unless
they set one. Within a class the order is by name (`RDB_0` before `RDB_1`, `RDB_9` before
`RDB_10`). When the leader's connection drops the TP promotes the next in order and gives it
every announced HDB reload list; when a higher-priority RDB returns and replays
(`restart.sh RDB`) it reclaims the role, and `restart.sh TP` re-derives the same leader because
the priorities are static configuration. To pin the order, set `RDB_EOD_PRIORITY` (every RDB of
the stack, so the order is then by name), `RDB_EOD_PRIORITY_<procName>` (one process, for
example `RDB_EOD_PRIORITY_RDB_1=5`) or `-eodPriority n` on the q line; a null or non-numeric
value means ineligible. The TP log has one line per change
(`Leader RDB: old -> new (priority p) epoch n reason ...`) and `tp_leader_epoch` counts them.
`No eligible RDB` means `tp_leader_present` is 0: an error when a sitting leader was just lost,
a warning during start-up while the RDBs have registered and none has replayed yet.

End of day under query-scaling is fenced. The TP tells each RDB whether it saves
(`.u.endAs[date;isLeader]`); the leader saves and confirms (`.u.eodAck`), and every other RDB
holds the closing day in memory (`.rdb.held`, metrics `rdb_eod_held_days` and
`rdb_eod_held_rows`) until the TP relays the confirmation (`.u.eodConfirmed`). New rows keep
flowing into the emptied live tables, so a hold never blocks the next day. If the leader's
save fails (`END OF DAY SAVE FAILED`, `rdb_eod_failed`) or the leader dies before confirming,
the TP promotes the next eligible RDB and tells it to save the day from its held rows. A save
that is merely slow is never reissued. After `RDB_EOD_ACK_TIMEOUT_MS` (default 300000) an
unconfirmed day is an error on the TP (`tp_eod_unconfirmed`) and on every holder
(`rdb_eod_unconfirmed`), and the holders keep the rows: check the partition under `HDB_DIR`,
then either `.u.qs.resolveEod[date]` on the TP (every RDB releases the day) or
`.u.endAs[date;1b]` on one holder (it saves and confirms). A TP restarted during a save loses
the pending state; the leader re-sends its confirmation when it reconnects, and a holder whose
confirmation never arrives reports it after the timeout.

**With intraday-writedown.** There is no election: the WDB is the only saver, every RDB runs a
query role with a null priority, and the two paragraphs above do not apply. See
[End of day, in order](#end-of-day-in-order).

### Loading data outside the stream

```bash
./components/batch-ingest/scripts/batch-load.sh -e <env> -f <file> -t <table> -d <YYYY.MM.DD> [-m overwrite]
./components/dual-mode/scripts/enrich.sh -e <env> -i <content.csv> -d <YYYY.MM.DD>
./components/batch-ingest/scripts/reload-hdb.sh -e <env> [--rebuild]
```

`batch-load.sh` builds the partition aside, renames it into place and refreshes every running
HDB of the stack. `enrich.sh` embeds a date's content and loads the vectors. `reload-hdb.sh`
refreshes the HDBs by hand, the index writer first. Both loaders exit 3 when
[table ownership](#one-owner-per-table) refuses the write.

### Log rotation

```bash
./core/scripts/rotate-logs.sh -e <env> [--keep-days N] [--tp-keep-days N] [--clear-startup] [--force]
```

Process logs older than `--keep-days` (default 7) are deleted by file age. A TP log older than
`--tp-keep-days` (default 7, by the date in its name) is deleted only when its date's closure
record says `complete=1`; logs kept for that reason are listed on stderr
(`WARN: kept N tplog file(s)`). `--force` deletes by date alone. On an HDB that has no
`closed$` directory the date alone decides.

### Metrics and health

`METRICS_ENABLED=1` makes every q process serve `/metrics` (Prometheus text), `/health` and
`/ready` on its own port; it is off by default. Metric names carry the prefix `kdbx_tick_`
(`METRICS_PREFIX` changes it); this guide writes them without it. `LOG_LEVEL`
(`trace|debug|info|warn|error|fatal`) sets the log level of every process, `LOG_STDOUT=1` keeps
the console sinks beside the file and `LOG_FILE=0` is console-only.

## Storage: who writes what, and when a day is saved

Every table on disk has one writer, every date has a record that says whether it is saved, and
every write follows the same sequence. The code is `core/utils/part.q`, loaded in every
process.

### One owner per table

Each partitioned table has exactly one owning writer role. The owner is resolved at start-up
from the catalog and logged by every process (`Table ownership: energy=rdb (core), ...`).

| Writer | Role | Owns |
| --- | --- | --- |
| core RDB, no intraday-writedown | `rdb` | the persisted tables (streaming and partitioned) |
| core RDB, intraday-writedown attached | `rdb` | nothing: it refuses to save |
| WDB (intraday-writedown) | `wdb` | the persisted tables |
| INGEST (doc-ingest) | `ingest` | `content`, `vectors` |
| batch loader, `enrich.sh` | `batch` | every other partitioned table |

The defaults are the first and last rows. A component that brings a writer claims its tables
with `.catalog.claim[role;selector;by]` from an early extension; a deployment may do the same
in its catalog file. The rule is checked three times:

1. **At start-up.** Two roles claiming one table is fatal in every q process
   (`table X has two owners: A (from ...) and B (from ...)`). The launcher does not check this
   before it starts anything, so the stack comes up `[DEAD]` and the reason is in each process
   log. A writer that owns nothing it needs (the WDB, INGEST) also refuses to start.
2. **At each write.** A process that is not the owner is refused before it reads its input
   (`ownership: <role> may not write <table> for <date>: owned by <owner>`).
3. **On disk.** A commit never replaces a table directory whose `.owner` marker names another
   role.

**The delegate rule.** The `batch` role may write a table it does not own for a **closed**
date, as a delegate: a historical backfill, or the repair of a day closed partial. It may
never write one for an open date. A date is open when any of these holds:

- it is today or later;
- its TP log exists under `TPLOG_DIR` and the date has no closure record;
- it has intraday staging under `IDB_DIR/stage/<date>` and no closure record.

So the current day is always refused, and the closing day is refused until the saver has
written its record, however long the merge or an outage takes. A date the stack never saw has
no log and no staging and is allowed. The delegate's directory is marked `delegate=1`, and
the owner never overwrites it in a later recovery; the day's closure record lists such tables
under `skipped`. `batch-load.sh` and `enrich.sh` exit 3 on a refusal. Run them through the
scripts: a bare `q batch.q` has no `TPLOG_DIR` or `IDB_DIR` and knows only the calendar rule
and the closure record.

### What is under `HDB_DIR`

```
<HDB_DIR>/sym                       created once by the launcher
<HDB_DIR>/<date>/<table>/           a table, holding .d and one marker:
<HDB_DIR>/<date>/<table>/.owner       written by an owner or delegate commit
<HDB_DIR>/<date>/<table>/.stub        an empty table made by a fill
<HDB_DIR>/stage$/<op>/              builds in progress (never read by an HDB)
<HDB_DIR>/closed$/<yyyy.mm.dd>      the closure record of a date
<HDB_DIR>/closed$/.migrated         written once, when a saver first adopts the root
<HDB_DIR>/lease$/wdb.<generation>   the saver lease (intraday-writedown only)
```

`stage$`, `closed$` and `lease$` are permanent. Their names end in `$` because q's `\l` skips
such entries; a dot-directory is not skipped (a text file under one fails an HDB reload).
Backup jobs can skip `stage$` and `lease$`. A table directory with neither marker was written
by something other than this stack and belongs to the table's owner.

Every write is built aside under `stage$/<op>/` and renamed into place, so no reader sees a
half-written table. A new date is exposed by one rename, with empty stubs of the other
partitioned tables inside it. A table of an existing date is replaced by two renames (the old
directory aside, the new one in); the table is missing for an instant between them, and the
writer reloads the HDBs afterwards. The only in-place writes are an owner's append to its own
existing table (INGEST's later batches of a day) and the embedding loader's `vectorID` column
on `content`.

**Every partition carries every table.** Each commit of a date (the saver's end of day, a
batch load, a document ingest, an enrichment) ends with a fill: each date partition under
`HDB_DIR` gets an empty table for every catalog-partitioned table it lacks, so a one-table
batch load or an end of day that had no rows for a table does not make `hdb` queries fail with
`./<date>/<table>. OS reports: No such file`. The empty tables are built aside and renamed in
only where nothing exists, and carry a `.stub` marker. Do not run `.Q.chk` by hand while any
writer is active: it writes in place and can land on another writer's half-written table. To
fill by hand see [Troubleshooting](#troubleshooting).

**Known corruption window: `content/vectorID`.** The last step of
`components/dual-mode/src/enrich-load.q` rewrites the nested `vectorID` column of the live
`<HDB_DIR>/<date>/<content table>` in place. A nested column is two files (`vectorID` and
`vectorID#`), written one after the other, with no copy of the old column kept. If the loader
is killed, the host dies or the disk fills between the two files, the column of that date is
corrupt: queries that read `vectorID` for the date fail or return associations of other rows.
The other columns, the `vectors` table and the sym file are not affected. The loader runs as a
delegate when `ingest` owns the table, so it is refused on an open date, but nothing protects
a closed date against this window. Recovery: re-run `enrich-load.q` for the date with the same
vectors and map files (`-mode overwrite` when the vectors partition came from that one file),
check a query on `vectorID`, then reload the HDBs. Run enrichment for a date with no other
writer of its content partition. The full description is in
[components/dual-mode/README.md](components/dual-mode/README.md).

A build abandoned by a killed process is swept: at once when its process ran on this host and
is gone, otherwise after 60 minutes for a stub and after `PART_STAGE_MAX_AGE_HOURS` (24) for
a table build. Every writer runs the sweep when it starts and at every fill.

### The closure record

`<HDB_DIR>/closed$/<date>` is a text file written last, after every table of the date is
committed. It is the commit point of "this day is saved":

```
date=2026.12.01
complete=1
reason=
by=wdb
proc=WDB
epoch=7
msgs=1124
rows=energy:281,weather:281,weatherHeatIndex:281
skipped=
at=2026.12.02D00:00:07.000000000
```

- A date is **closed** when the file exists and **complete** when it says `complete=1`.
- `complete=0` is a day written partial, with the cause in `reason`: `missing-log`,
  `corrupt-log`, or under `REALTIME_PERSIST=0` `no-log` or `gap`. It is logged as an error and
  never reported as a complete day. A `complete=0` record can be replaced by a later, complete
  one; a `complete=1` record is never replaced.
- `reason=migration` marks a date that was already on disk when a saver adopted the root
  ([below](#adopting-an-existing-hdb-directory)).
- `by=rdb` records carry `epoch=-1` and `msgs=-1` (the core RDB has neither).
- A day with no rows still gets a record.

```bash
grep -L '^complete=1$' "$HDB_DIR"/closed\$/20*      # closed days that are not complete
```

Three things read it: the WDB's recovery (a past day with a log or staging and no record is
rebuilt), the batch delegate rule above, and log rotation.

### The sym file

The launcher creates `<HDB_DIR>/sym` before any process starts (`ra_ensure_sym`, called by
`ra_ensure_dirs` on every launch path): an 8-byte empty symbol list written to a private temp
file and hard-linked into place. q creates a missing sym file through a temp name every
process shares, so two first writers of a fresh HDB could wipe each other's symbols; with the
file in place q extends it under a lock and concurrent writers are safe. The step never touches
an existing non-empty file.

- A zero-byte `sym` in an HDB that holds no data is repaired.
- A zero-byte `sym` beside data stops the start with an error: restore it from a backup. An
  empty one would silently decode the symbol columns on disk to the wrong values.
- The HDB volume must support hard links. Where it does not, a warning is printed and q
  creates the file on first write, which is unsafe with concurrent first writers.
- A command that starts a writer outside the launcher runs
  `components/deploy/docker/entrypoints/ensure-sym.sh <HDB_DIR>` first. Every writer process
  also runs the same step itself at start (`.part.ensureSym`).

### Adopting an existing HDB directory

Nothing to run. An HDB root that has date partitions and no `closed$/.migrated` marker (data
saved by another tick system, or loaded by hand) is adopted on the saver's first connect. The
saver (the WDB, or the core RDB without intraday-writedown) writes a
`complete=1 reason=migration` record for every date directory already in the HDB that is before
the TP's current date, then the marker. No row is read. A retained TP log whose date already
has an HDB directory is never replayed, so earlier batch corrections survive. A day with a
retained TP log and no HDB directory gets no record and is rebuilt from its log.

With intraday-writedown, `IDB_DIR` holds only the saver's own staging. Intraday files of another
layout found there at adoption (`today/`, `.watermark`, `.today-date`, `.final-flushed`,
`stale-<date>`) are moved into `IDB_DIR/legacy-<stamp>/` and are not merged: the days they
belong to get no record and are rebuilt from their TP logs. Once the HDB has those dates,
delete the directory.

## Intraday writedown: the WDB

With `-c intraday-writedown` the save belongs to one standalone process, the WDB (writedown
database). The component's internals are in
[components/intraday-writedown/README.md](components/intraday-writedown/README.md); this
section is what an operator needs.

| Process | Port | What it does |
| --- | --- | --- |
| TP | 5010 | also keeps the saver registry (in memory) and relays the WDB's cuts and confirmations |
| RDB (`-role query`) | 5011 | serves the `rdb` tier; holds only the rows the WDB has not flushed; never saves |
| WDB | 5017 (`WDB_PORT`) | the only saver: flushes every `FLUSH_INTV_MIN`, merges at end of day, recovers. Serves no queries |
| IDB | 5015 (`IDB_PORT`) | serves the current day's flushed rows on the `idb` tier, and only the current day |

"All of today" is `rdb` + `idb`: a row is on one of the two tiers, never on both. The boundary
between them is a message index into the day's TP log, relayed in-stream by the TP, not a time.

### End of day, in order

1. The TP tells every RDB to hold (`.u.endAs[date;0b]`), tells the WDB the day's message count
   (`.wdb.end[date;n]`) and rotates its log.
2. Each RDB moves its un-flushed tail under the date (`.rdb.held[date]`), caps it at
   `RDB_EOD_HOLD_MAX_MB` and tells the IDB the new date. Held rows are not served to queries.
3. The WDB tells the IDB the new date, then writes the day's final int-partition (the seal,
   `<seq>_<lo>_<n>_end`). The IDB now serves the new day only.
4. The WDB merges the day's int-partitions into the HDB date partition, built aside and
   renamed into place, with stubs for the other partitioned tables.
5. The WDB writes the closure record, reloads every HDB on its list and deletes the day's
   staging.
6. The WDB acknowledges; the TP tells the RDBs to release the held tail.

From step 2 until step 5 the closed day answers on no tier (see
[Known limits](#known-limits)). New-day rows queue behind the merge in the WDB and are flushed
after it.

**The hold is capped.** Each query RDB keeps the closed-day tails it holds at or below
`RDB_EOD_HOLD_MAX_MB` (default 1024; 0 holds nothing). Over the cap, whole held days go first
(oldest first), then the oldest rows of the last one, with an error per shed
(`End-of-day hold over its cap`) and `rdb_eod_hold_shed_rows_total`. That loses nothing while
the day's TP log exists, because the WDB rebuilds the day from the log. Without a TP log the
RDBs clear at end of day instead of holding.

### Restarting it, and what it recovers

**Restarting a dead WDB is not automatic.** `monitor.sh -e <env>` relaunches it when it is run
by hand or from cron, and `restart.sh WDB -e <env>` does it on request. What is built in is the
recovery of its state: every time the WDB starts or reconnects it works out from disk what it
did not finish, before it goes live. An unclosed day is a past date that has staging or a TP
log and no closure record.

| What happened | What the WDB does on its return | Data |
| --- | --- | --- |
| killed mid-day | reads its watermark from the int-partition names, replays the day's log from there, registers (the RDBs shed to the watermark), flushes at once | none lost, none duplicated |
| killed while writing an int-partition | the half-built one is swept; its rows come back from the log | none lost |
| killed before the seal | replays the rest of the day's log, seals, merges | none lost |
| killed mid-merge | merges again; the abandoned build is swept | none lost |
| killed after the closure record, before the acknowledgement | deletes the leftover staging, reloads the HDBs, reports the date as closed so the RDBs release it | none lost |
| down across one or several ends of day | rebuilds each missed day from its own log, oldest first, then the current day | none lost |
| TP restarted | reconnects, claims again under its own lease, replays from its watermark | none lost |
| TP restarted while the WDB was down or hung, and the WDB comes back on another host or container | waits for the old lease: 30 s if the old holder was idle, 30 minutes if it was merging or recovering, not at all if it exited cleanly. `.wdb.breakLease[]` skips the wait | none lost; nothing is flushed during the wait |
| TP restarted (or moved) and the old WDB is alive but cannot reach it; another WDB starts at the new TP | the new WDB waits for as long as the old one runs: no timeout takes a live holder's lease. Stop the old WDB, or run `.wdb.breakLease[]` on the new one | none lost with a TP log; with `REALTIME_PERSIST=0` the rows published during the wait are lost |
| `HDB_DIR` cannot carry a lease (no hard links, read-only, no permission) | at start the WDB exits with the reason. Later it refuses the saver role (its connect ends `` `nolease ``), logs the reason once a minute and retries every `TP_RECONNECT_MS` | none lost with a TP log; with `REALTIME_PERSIST=0` the rows published meanwhile are lost |
| closed day, TP log missing | merges what was staged and writes the day as a partial day: record `complete=0 reason=missing-log`; staging kept, holds not released | the tail after the last flush, unless an RDB still holds it |
| closed day, TP log corrupt | replays the valid prefix; `complete=0 reason=corrupt-log` | the tail past the corruption |
| staging beyond the TP log | refuses (`wdb-ahead`): a past day stays unclosed; for the current day the WDB does not register and flushes nothing. Either lasts until `.wdb.resetDay[date]` | none skipped silently |
| a second WDB started | refused by the TP while the first is heard, and kept out by the first one's lease if the TP has restarted. It recovers and merges nothing | none |
| a WDB that hung, was replaced and resumes | finds a higher lease generation at its next check and exits, mid-merge included. The disk is as a crash leaves it and the new WDB recovers it | none |
| disk full at a flush | the rows stay in memory; the next flush covers them | none |
| disk full at the merge | the day stays unclosed and is retried every 300 s | none |
| IDB down | flushed rows are on no tier until the IDB starts (it loads the day on start) | none lost |
| IDB hung or slow | the WDB reports a flush without the IDB's confirmation after a sixth of `WDB_SAVER_TIMEOUT_MS` (5 s) and keeps flushing, beating and merging. Rows the RDBs shed are on no tier until the IDB answers | none lost |
| an HDB down at end of day | a warning and `wdb_hdb_reload_failures_total`; that HDB loads the date when it starts | none |

A `complete=0` day is not retried automatically. Restore its log and run
`.wdb.closeDay[date]`, which replays it and replaces the record with `complete=1`.

### One saver: the claim and the lease

A WDB takes the saver role before it recovers or merges anything, in two places.

- **The claim at the TP** (`.u.wdb.claim`). The TP refuses a second WDB while the first has
  been heard within `WDB_SAVER_TIMEOUT_MS` (`WDB_SAVER_BUSY_TIMEOUT_MS` while it merges or
  recovers). The TP holds this in memory, so a restarted TP has forgotten it.
- **The lease on disk**, `<HDB_DIR>/lease$/wdb.<generation>`. Each generation is a file created
  with a hard link, so of all WDBs that try a generation exactly one gets it, on a local disk
  and on NFS alike. The holder rewrites its file at a third of `WDB_SAVER_TIMEOUT_MS` for as
  long as it runs, with or without a TP. Another WDB takes a higher generation only when the
  holder is known to be gone.

```bash
cat "$HDB_DIR"/lease\$/wdb.*      # instance, host, pid, port, epoch, state, ttlMs, seq, at
```

**The fence.** A holder checks that the highest generation is still its own before every
rename into the staging or the HDB, before the closure record and before it removes staging.
One that finds a higher generation logs `was replaced as the saver` and exits. That is expected
after a hang or an eviction, and `monitor.sh` will relaunch it; the relaunched WDB is then
refused while the new one is heard.

**Immediate takeover.** A new WDB takes the lease at once when the lease says `state=released`
(the holder exited cleanly or got SIGTERM), when the holder ran on this host and is positively
gone, or when the TP has not restarted since it handed that lease to that WDB. `restart.sh
WDB`, `monitor.sh`, and `shutdown.sh` followed by `startup.sh` on one host are all in that
group.

**A dead or hung holder the TP cannot vouch for: a timed wait.** This is a restarted TP plus a
holder on another host or in another container that did not exit cleanly. The new WDB logs
`The saver lease (generation N) is held by ... claiming nothing`, sets `wdb_lease_waiting` to
1, and takes over once the lease text has not changed for 30 s (30 minutes if the holder's
last state was merging or recovering). If you know that holder is dead, run
`.wdb.breakLease[]` on the waiting WDB.

**A live holder the TP cannot vouch for: no timeout.** A holder that is alive keeps rewriting
its lease, so the timed wait never ends. This happens when the TP restarted or moved and the
old WDB cannot reach it (a partition, or it still dials the old address). The waiting WDB
claims nothing for as long as the old one runs. A TP outage is not the holder's death, and a
takeover on a timer would let two WDBs work on one HDB while the old one is mid-merge. The
cost is that the role does not move by itself: nothing is flushed at the new TP until you act,
and with `REALTIME_PERSIST=0` the rows published meanwhile are lost. You see it as:

- a warning in the waiting WDB's log, at once and then once a minute: `... held by <instance>
  on <host> and that WDB is ALIVE: it rewrote its lease while this WDB watched ...`, ending
  with the call to paste;
- `wdb_lease_waiting` 1 and `leaseWaiting` in `.wdb.status[]`;
- `seq` rising in the lease file.

To hand the role over, stop the old WDB (a clean stop releases the lease) or run
`.wdb.breakLease[]` on the waiting one:

```q
h:hopen `::5017          / the WAITING WDB
h ".wdb.breakLease[]"
```

The waiting WDB then takes a higher generation and waits `WDB_LEASE_SETTLE_MS` (2 s). The old
WDB finds the higher generation at its next check: it exits if it holds the role at a TP, and
stands down as a standby if it has none. The settle wait covers a step in flight, not a merge
that keeps going, so prefer stopping the old WDB when you can reach it.

**A holder on this host that cannot be examined is not dead.** "Gone" needs the kernel to
report no such pid, or `ps` to show that pid running something other than a `wdb.q`. Where
`ps` is absent or restricted (a minimal image, `hidepid`) the new WDB logs `its process cannot
be examined from here ...` and waits as it would for a holder on another host;
`wdb_refused_unknown` is 1 while a saver on record that cannot be examined, and that no lease
speaks for, keeps the role unclaimed.

**A root that cannot carry a lease.** The lease needs a writable `<HDB_DIR>/lease$` on a
filesystem with hard links (not SMB, Azure Files or some FUSE mounts). The WDB probes this at
start and exits with `wdb.q does not start: no saver lease can be created ...`. If it fails
later (the mount went read-only), the WDB refuses the saver role and logs `The saver lease
cannot be created under <HDB_DIR>: <reason>. This is NOT another WDB holding it` at once and
then once a minute. `wdb_lease_error` is 1 and `.wdb.status[]` has the reason in `leaseError`.
It becomes the saver again by itself once the directory can be written. There is no setting
that saves without a lease.

### Operator calls

| Call | On | Use |
| --- | --- | --- |
| `.wdb.status[]` | WDB | `registered`, `held` (the claim), `lease` (generation), `leaseWaiting`, `leaseError`, `refusedUnknown`, `epoch`, `state`, `date`, `watermark`, `rowsInMemory`, `lastFlush`, `ahead`, `eodFailed`, `unclosed` dates, `hdbs` (the reload list) |
| `.wdb.closeDay[date]` | WDB | recover a past date that is unclosed or closed `complete=0` |
| `.wdb.resetDay[date]` | WDB | after `wdb-ahead` or non-contiguous staging: move the date's staging to `IDB_DIR/quarantine/` so it is rebuilt from its log. It is fenced: run it on the saver. A WDB that is not the saver refuses (`resetDay: refused, nothing moved`) while another WDB holds the lease or may be alive |
| `.wdb.resetDayUnfenced[date]` | WDB | the override: the same move with no check of who the saver is. Under a live saver it takes that saver's flushed rows away mid-work. Only for a root whose lease or `.saver` record is wrong and cannot be put right |
| `.wdb.addHdb[host;port]` | WDB | add an HDB to the reload list (`scale.sh up` does it) |
| `.wdb.breakLease[]` | WDB | on a WDB waiting for another's lease: take it at the next connect. For a holder known to be dead, or a live one cut off from a restarted TP that must hand over. It also lets `.wdb.resetDay` through on that process |
| `.u.wdb.evict[]` | TP | drop the registered WDB so another can register at once |
| `.u.wdb.resolve[date]` | TP | release the RDB holds of a day the WDB cannot confirm; the code never does this itself |
| `.rdb.held[date]` | RDB | read the tail held for an unconfirmed day |
| `.idb.reload[]` | IDB | load everything committed for the day it serves |

What to alert on:

| Metric | Alert when |
| --- | --- |
| `tp_wdb_saver_present` | 0 |
| `tp_wdb_flush_age_seconds` | above a few flush intervals |
| `tp_wdb_eod_unacked_days` | above 0 for longer than a merge takes |
| `wdb_unclosed_days`, `wdb_incomplete_days`, `wdb_ahead`, `wdb_eod_failed` | above 0 |
| `rdb_eod_hold_shed_rows_total` | rising |
| `wdb_lease_waiting` | 1 for longer than the idle limit (a live holder is never timed out, so this one needs a person) |
| `wdb_lease_error`, `wdb_refused_unknown` | 1 |
| `rdb_idb_load_late_total`, `rdb_idb_stale` | rising, or staying at 1: the IDB is slow, hung or down |
| `rdb_unknown_cuts_total` | rising: a shed that no recorded cut and no chain of int-partitions covers; the rows go with the next cut |

### Without a TP log

With `REALTIME_PERSIST=0` and intraday-writedown attached, the WDB still flushes and merges:
the setting means "no TP log", not "nothing on disk" (without the component it means no
end-of-day save at all). Data that arrives while the WDB is down is accepted as lost, from
disk and, at the first flush after it returns, from the `rdb` tier. The window is one flush
interval plus the downtime. The RDBs clear at end of day instead of holding. A day on which the
WDB missed any message closes `complete=0 reason=gap`, including a day on which the WDB
registered after the TP had already published rows.

`startup.sh` orders a start so that this does not happen
([Starting without a TP log](#2-start)). Not covered:

- a publisher started outside `startup.sh`;
- query-scaling's replica `RDB_i`, which start after the feed and never hold its first rows
  (those rows reach the `idb` tier with the next flush);
- the docker and Kubernetes packaging, where each container starts on its own.

## Settings

The settings an operator tunes beyond ports and paths. Each reader carries the same default in
code, so a process started by hand behaves the same.

| Setting | Default | Set in | Meaning |
| --- | --- | --- | --- |
| `REALTIME_PERSIST` | 1 | `samples/env/core.env` | 0 runs without a TP log (`-noPersist 1` on the TP, the RDB and the WDB) |
| `QUERY_TIMEOUT` | 60 | `samples/env/core.env` | `-T` on the RDB, HDB and IDB: per-query timeout, seconds |
| `TP_RECONNECT_MS` | 2000 | code default | reconnect cadence of the RDB, RTE and WDB while the TP is down (floor 250) |
| `GW_RECONNECT_MS` | 5000 | code default | the GW's reconnect cadence while a tier is down (floor 250) |
| `RDB_EOD_PRIORITY`, `RDB_EOD_PRIORITY_<procName>` | by role | unset | end-of-day election order under query-scaling, lower wins. Pinning one on an RDB of a stack with intraday-writedown is fatal at its start |
| `RDB_EOD_ACK_TIMEOUT_MS` | 300000 | code default | how long an unconfirmed end of day waits quietly: for the leader's confirmation under query-scaling, for the WDB's acknowledgement under intraday-writedown |
| `PART_STAGE_MAX_AGE_HOURS` | 24 | `samples/env/core.env` | age at which an abandoned table build under `HDB_DIR/stage$` or `IDB_DIR/wip` is swept |
| `IDB_DIR`, `IDB_PORT`, `WDB_PORT` | `app/idb`, 5015, 5017 | intraday-writedown `component.env` | staging root, the IDB, the WDB |
| `FLUSH_INTV_MIN` | 5 | same | minutes between flushes |
| `RDB_EOD_HOLD_MAX_MB` | 1024 | same | cap, in MB, on the closed-day tails one query RDB holds until the WDB confirms; 0 holds nothing |
| `WDB_SAVER_TIMEOUT_MS` | 30000 | same | silence after which the TP lets another WDB replace an idle one; the WDB beats and rewrites its lease at a third of it. Also how long an idle holder's lease must stay unchanged before a WDB the TP cannot vouch for takes it over. A sixth of it bounds the wait for the IDB to confirm a load |
| `WDB_SAVER_BUSY_TIMEOUT_MS` | 1800000 | same | the same two limits while the WDB reports merging or recovering |
| `WDB_REPLAY_CHUNK_ROWS` | 1000000 | same | rows a recovery replay holds in memory before it commits an int-partition |
| `WDB_LEASE_SETTLE_MS` | 2000 | code default | wait after a WDB takes the lease from a holder that may still be alive, before it touches anything |
| `WDB_CLOSED_REPORT_DAYS` | 10 | code default | days of closed dates the WDB reports when it registers |
| `WDB_START_WAIT_S` | 30 | launcher default | with `REALTIME_PERSIST=0`: seconds `startup.sh` waits for the WDB to register before the RDB and the feed start |
| `RDB_START_WAIT_S` | 30 | launcher default | with `REALTIME_PERSIST=0`: seconds `startup.sh` waits for the core RDB to subscribe before the FH and the RTE start |

"Code default" and "launcher default" settings are not exported by any env fragment: set them
in your `-e` file to change them. The defaults for `RDB_EOD_HOLD_MAX_MB` and
`WDB_SAVER_TIMEOUT_MS` are starting values, not tuned ones: size the cap to the memory an RDB
can spare, and the timeout to how quickly a second WDB should be allowed to take over.

The shipped RDB roles are `leader`, `follower` and `query`. The GW's `rdb` tier is the core RDB
on `RDB_PORT`; the launch variable `GW_RDB_PORT` lets a component point the tier elsewhere, and
nothing shipped sets it.

## Compositions and the tests that cover them

Every row is started by its harness the way an operator starts it: a generated env file, free
ports, `startup.sh -c ...`, then checks through the gateway, restarts through `restart.sh` and
a `shutdown.sh` that must leave nothing behind. The process count is what `monitor.sh status`
reports for the composition.

| `-c` | q processes | Harness |
| --- | --- | --- |
| (core only) | 6 | `core/tests/run_e2e.py`; `core/tests/run_sub_e2e.py` (the subscriber helper, with and without a TP log) |
| `intraday-writedown` | 8 | `components/intraday-writedown/tests/run_e2e.py` |
| `query-scaling -m 2` | 14 | `components/query-scaling/tests/run_e2e.py`, `run_routing_e2e.py`, `run_lifecycle_e2e.py` |
| `query-api` | 6 | `components/query-api/tests/run_e2e.py` |
| `batch-ingest` | 6 | `components/batch-ingest/tests/run_e2e.py` |
| `dual-mode` | 6 | `components/dual-mode/tests/run_e2e.py` (also `--strict`) |
| `doc-ingest` | 7 | `components/doc-ingest/tests/run_e2e.py` |
| `gpu` | 6 | `components/gpu/tests/run_e2e.py` (needs `kx.cuvs` and a GPU for a live index; not in CI) |
| `mcp` | 6 + the server | `components/mcp/tests/run_e2e.py` |
| `intraday-writedown,query-scaling -m 2` | 16 | `components/query-scaling/tests/run_composition_e2e.py` |
| `query-api,query-scaling` | 14 | `components/query-api/tests/run_e2e.py --scaled` |
| `dual-mode,query-scaling` | 14 | `components/dual-mode/tests/run_e2e.py --scaled` |
| `doc-ingest,query-scaling` | 15 | `components/doc-ingest/tests/run_e2e.py --scaled` |
| `mcp,dual-mode` | 6 + the server | `components/mcp/tests/run_e2e.py --with-dual-mode` |
| `dual-mode,query-scaling,intraday-writedown,query-api,batch-ingest,doc-ingest,mcp -m 2` | 17 + the server | `tests/oracle/run_oracle.py --with-mcp` |

`-c all -m 2` is the last row plus `gpu`, which adds no process. Two harnesses on one host must
not run at the same time.

Below the stacks sit two layers that need no ports: the contract tests
(`python3 -m unittest discover -s tests`: manifests, env fragments, READMEs, hooks, the
launcher's dry-run behaviour, the Helm chart) and the q unit layer
(`q tests/unit/run-unit.q -q`: 51 suites, 3525 assertions, 4 of them skips of cases that need a
live stack, `kx.ai` or a GPU), described in
[tests/unit/README.md](tests/unit/README.md).

## CI

`.gitlab-ci.yml` runs the whole suite in stage `test` and publishes the documentation site in
stage `deploy`.

| Job | What it runs | Needs | When |
| --- | --- | --- | --- |
| `contract` | `python3 -m unittest discover -s tests -v` | `python:3.12-slim`, no KDB-X | every push and merge request |
| `unit` | `q tests/unit/run-unit.q -q`; JUnit report and `tests/unit/results/` as artifacts | a `kdbx` runner | every push and merge request |
| `e2e: [core]` | `core/tests/run_e2e.py`, `core/tests/run_sub_e2e.py` | a `kdbx` runner | merge requests and the default branch; manual on other branches |
| `e2e: [intraday-writedown]` | the component's `run_e2e.py` | same | same |
| `e2e: [query-scaling]` | `run_e2e.py`, `run_routing_e2e.py`, `run_lifecycle_e2e.py` | same | same |
| `e2e: [query-api]` | the component's `run_e2e.py` | same | same |
| `e2e: [batch-ingest]` | the component's `run_e2e.py` | same | same |
| `e2e: [composition]` | `run_composition_e2e.py` (intraday-writedown + query-scaling), query-api `--scaled` | same | same |
| `e2e-ai: [dual-mode]` | `run_e2e.py`, `run_e2e.py --strict` | a `kdbx` runner with `kx.ai`, `uv` and a Python environment | same |
| `e2e-ai: [doc-ingest]` | the component's `run_e2e.py` | same | same |
| `e2e-ai: [mcp]` | the component's `run_e2e.py` | same | same |
| `e2e-ai: [composition-ai]` | dual-mode `--scaled`, doc-ingest `--scaled`, mcp `--with-dual-mode` | same | same |
| `oracle` | `tests/oracle/run_oracle.py --with-mcp` | same | same |
| `pages` (stage `deploy`) | `scripts/gen-docs-symlinks.sh`, `mkdocs build --strict -d public` | `python:3.12-slim` | the default branch, after `contract` (and `unit`, where it exists) |

- **Runner.** Every job except `contract` and `pages` runs on a runner tagged `kdbx` and exists
  only when the CI/CD variable `KDBX_RUNNER` is `"1"`. Without it the pipeline is `contract`
  (and `pages`) alone. The runner provides bash, `q` on `PATH` with `kx.log`, `kx.printf` and
  `kx.rest`, `python3` and `curl`. The `e2e-ai` jobs and `oracle` also need `kx.ai`, `uv`, and
  network access the first time (package index and model hub); `KDBX_RUNNER_AI=0` leaves those
  out on a runner that cannot provide that.
- **Licence.** Installed on the runner, or the base64 of `kc.lic` in the variable
  `KDB_LICENSE_B64`.
- **Setup and cleanup.** `tests/ci/setup.sh` runs at the start of each KDB-X job: it checks the
  licence, `q` and the modules, gives the job a private `TMPDIR`, and for the `e2e-ai` jobs and
  `oracle` builds (and caches under `~/.cache/tickx-ci`) the Python venv, caches the embedding
  model and syncs the MCP server venv. Those extras are selected by the job variable
  `CI_SETUP` (`python mcp`), not by arguments, so the script behaves the same whether the
  runner executes job scripts with bash or with sh. It says what is missing and ends with a
  line naming what it prepared. `tests/ci/cleanup.sh` runs
  after each job and stops only the stacks left in that job's temp directory, through
  `core/scripts/shutdown.sh -e <that stack's env>`.
- **One pipeline per push.** A branch with an open merge request runs merge request pipelines
  only (`workflow:rules`); a branch without one runs branch pipelines.
- **One KDB-X job at a time.** `unit` and the `e2e`, `e2e-ai` and `oracle` jobs share the
  resource group `kdbx-stack`: the unit layer starts q processes of its own and gives every suite a time
  budget, so it does not share the host with a stack either. Each harness picks its own free
  ports.
- **Running a suite.** Each stack job runs `python3 tests/ci/run_suite.py <suite>`, which calls
  the harnesses of that suite one after another, exactly as a developer calls them, and writes
  `ci-results/<suite>/` and `ci-results/junit-<suite>.xml`. The same command works on a
  laptop; `python3 tests/ci/run_suite.py --list` prints the suites.
- **Timeouts and artifacts.** `unit` 15 minutes, every stack job 1 hour. Inside a stack job
  `run_suite.py` gives each harness run 25 minutes and the whole suite 45 (`CI_SUITE_BUDGET`,
  in seconds); the oracle run has 40 minutes. A run that outlives its budget is stopped and
  reported as failed, a run the suite has no time left for is reported as failed without
  being started, and the JUnit report is rewritten after every run, so a job that is cut
  short still shows the runs it finished. Results, process logs and the JUnit report are kept
  for two weeks whether the job passed or not.
- **Not in CI.** The gpu component's e2e (`kx.cuvs` and an NVIDIA GPU), image builds and
  cluster installs of the deploy component (a docker daemon, a cluster), and `tests/live`
  (drivers that observe a real UTC midnight on a long-running Linux stack). The gpu and deploy
  contract and unit suites do run, in `contract` and `unit`.

## Known limits

### Core

- **A core RDB without intraday-writedown loses a day it was down for at midnight.** No
  closure record is written for that date, so `rotate-logs.sh` keeps its TP log and the date
  stays refused to the batch delegate rule while the log is there. Nothing rebuilds it
  automatically.
- **A TP restart loses enrichment.** The RTE runs on the subscriber helper with replay `none`,
  so rows published while it was disconnected (a few seconds with `TP_RECONNECT_MS`) are
  missing from the enriched tables; see
  [Restarting the tickerplant](#restarting-the-tickerplant). Processes that hold state and
  replay the TP log at every connect come back complete; on a `REALTIME_PERSIST=0` stack there
  is no log and they are live-only (`.sub.status[]` reports `replayStatus` `skipped`, "no
  tplog").
- **A segmented HDB root (`par.txt`) is saved in place.** The core RDB saves it with `.Q.dpft`:
  no build aside, no `.owner` markers and no closure record, so the log-rotation guard and the
  batch delegate rule have nothing to read for those dates. intraday-writedown refuses a
  segmented root.
- **Nothing restarts a dead process unattended.** `monitor.sh` relaunches dead processes when
  it is run, by hand or from cron. No systemd units are shipped.
- **Two stacks of one checkout on one host** need different ports and `PROCESS_LOG_DIR` in
  their env files. `shutdown.sh` scopes q processes by `-procName` and port, and
  `mcp.sh stop|status` act on the stack's own server, so a stack never kills the other's
  processes. With `MCP_TRANSPORT=stdio` there is no port, so keep the pid file. A second
  `startup.sh` of the same stack is refused; a second stack on other ports is allowed.
- **`deploy` and the templates are not attachable.** `-c deploy` and `-c _template` (any `_*`)
  are rejected with a message saying why, and `all` skips them. `all` may be combined with
  names (`-c all,mcp` is the same as `-c all`).

### intraday-writedown

- **The closed day is in no query tier during the merge.** The IDB serves the current day
  only, so from midnight until the WDB has merged the day and the HDBs have reloaded, that
  day's rows answer on no tier. With a healthy WDB that is the length of the merge; with the
  WDB down it lasts until it returns.
- **A query RDB's memory is unbounded while the WDB is down during the day.** Only the
  end-of-day hold is capped. Alert on `tp_wdb_flush_age_seconds`.
- **Rows can be on no tier while the IDB is slow or hung.** Neither the WDB nor an RDB waits
  for the IDB. A flush is reported after 5 s without its confirmation, and an RDB that has just
  replayed serves before the IDB has loaded what the RDB left out. Nothing is lost; the rows
  answer again when the IDB does.
- **A WDB failover across hosts waits after a TP restart.** 30 s for an idle holder, 30
  minutes for one that was merging or recovering, unless it exited cleanly or the operator
  runs `.wdb.breakLease[]`. See [One saver](#one-saver-the-claim-and-the-lease).
- **A live WDB cut off from a restarted TP keeps the saver role.** No timeout moves it. A
  second WDB at the new TP waits until the old one stops or the operator runs
  `.wdb.breakLease[]` on the waiting one; nothing is flushed there meanwhile. This is the
  chosen side of a trade-off: a timed takeover would make every TP outage a failover on shared
  storage.
- **A holder that cannot be examined is not taken for dead.** On a host without `ps`, or
  where it is restricted, a restarted WDB waits for the old lease as it would across hosts
  unless the old one exited cleanly.
- **It needs hard links under `HDB_DIR`.** On SMB, Azure Files and some FUSE mounts the WDB
  does not start, and there is no mode that saves without a lease.
- **`REALTIME_PERSIST=0`: data that arrives while the WDB is down is lost, and the start order
  protects the core RDB and the WDB only.** Replica `RDB_i` under query-scaling, containers,
  and publishers outside `startup.sh` are not ordered. See
  [Without a TP log](#without-a-tp-log).
- **With query-scaling, the WDB is still the only saver.** The core RDB and every worker
  replica run `rdb-query.q`: they shed on the WDB's cuts (so `all` through the router counts
  every row once) and are never elected. `tp_leader_present` then means "a WDB is registered",
  `tp_eod_pending` and `tp_eod_unconfirmed` stay 0, `rdb_leader` is 0 on every RDB, and the
  `tp_wdb_*` metrics carry the state. A pinned `RDB_EOD_PRIORITY` on any RDB of such a stack is
  fatal at its start. While the WDB is down nothing is flushed and the query RDBs grow; an end
  of day in that window is held by every RDB (up to `RDB_EOD_HOLD_MAX_MB`) and the day is
  rebuilt from its TP log when the WDB returns.

### Other components

- **`query-scaling`: leadership within one priority class is first-ready.** Across classes the
  order is fixed (core RDB 0, replicas 100, pins), but among equal priorities a later-ready RDB
  never displaces a sitting leader, so after a TP restart with the core RDB down the replica
  that replayed first leads. End of day is correct either way. A TP restart during a fenced
  end of day loses the pending state: the leader's re-sent confirmation or the operator
  resolves it ([End of day](#end-of-day)).
- **`query-scaling`: more than one REST adapter on macOS is demonstrative.** The adapters share
  one port through `SO_REUSEPORT`, and load-balancing across them is a Linux kernel behaviour.
- **`dual-mode`: the `content/vectorID` column is rewritten in place.** A kill between its two
  files corrupts that column for the date. See
  [What is under `HDB_DIR`](#what-is-under-hdb_dir).
- **`gpu` needs `kx.cuvs` and `kx.gpu`.** On a host without them (macOS, for one) `startup.sh`
  refuses `-c gpu` and `-c all` before anything starts, naming the module and the module roots
  it searched. `RA_SKIP_MODULE_CHECK=1` starts the stack anyway; it then degrades: `cagra0` is
  unavailable with the reason in the startup output, `.hdb.cuvs.status[]` and the HDB log, and
  `hnsw0` and `bm25` are unaffected.
- **`mcp` is not watched by `monitor.sh`** (not a q process); use `mcp.sh status` or a
  supervisor. Its first start needs `uv` and network access for `uv sync`. The server offers
  no SQL tool against the gateway (the gateway has no SQL interface): clients use
  `kdbx_run_q_sql_query` or `kdbx_query`.
- **`deploy`: image builds are not tested here.** `docker compose config`, `helm lint` and
  `helm template` check the packaging and need only the CLIs. Building and running the images
  needs a docker daemon and a cluster, and no suite in this repository does either.

## Troubleshooting

### Starting and stopping

| Symptom | Where to look |
| --- | --- |
| `[DEAD] <NAME>` at startup | `$PROCESS_LOG_DIR/startup.log` (q's stdout and stderr at launch), then `$PROCESS_LOG_DIR/<NAME>_<timestamp>.log`; the other processes are left running (`[UP]` list) |
| `Unknown component: x` | the name must be a directory under `components/` with a `component.q` |
| `Component x is not attachable` | `_*` directories are templates and `deploy` is the packaging layer; drop the name (`all` skips both) |
| `Component requires cycle: a -> b -> a` | fix `.comp.requires` in the named `component.q` files |
| `Component x needs KDB-X module kx.y` | install the module, or set `RA_SKIP_MODULE_CHECK=1` on a host that will not use it |
| `Invalid -m` | `-m` takes a positive integer (`1`, `2`, ...) |
| `-m N has no effect` | no attached component scales; attach `query-scaling` or drop `-m` |
| `this stack is already running` from `startup.sh` | the stack (or part of it) is up on these ports: `monitor.sh -e` to fill in dead members, `restart.sh NAME -e` for one, `shutdown.sh -e` first to start over |
| `port P is already in use by another process` | a foreign process holds a stack port: `lsof -nP -i :P`, or change the port in the env file |
| `Config file not found: x (looked for /abs/x)` | a relative `-e` is resolved against your current directory, not the checkout |
| `table X has two owners` and every q process dies at start | two attached components (or a component and the catalog file) claim the same table. Remove one `.catalog.claim`; the launcher does not check this before starting |
| `ERROR: <HDB_DIR>/sym is empty (zero bytes) but <HDB_DIR> holds data` at startup | the sym file was lost or truncated; symbol columns on disk were enumerated against it. Restore `sym` from a backup. The launcher does not recreate it beside data |
| `WARN: RDB did not subscribe to the TP within Ns` or `WARN: the WDB did not register within Ns` from `startup.sh` (`REALTIME_PERSIST=0`) | the feed was started anyway. Rows published before the RDB subscribed are missing from the `rdb` tier; rows published before the WDB registered are not saved and the day closes `complete=0 reason=gap`. Check that process's log, raise `RDB_START_WAIT_S` or `WDB_START_WAIT_S` if a long recovery is expected |
| `Waiting for ... NOT READY` | the component's process log (QP_i, HDB, INGEST, `MCP_<timestamp>.log`) |
| `No topology record` from `monitor.sh` | the stack was never started with this `PROCESS_LOG_DIR`; pass the same `-e` as `startup.sh` |
| MCP `/health` never answers | `$PROCESS_LOG_DIR/MCP_<timestamp>.log`; `uv` missing, venv sync failed, or the model is not cached |

### Queries

| Symptom | Where to look |
| --- | --- |
| `No available RDB` in a tier slot, REST 503 `UNAVAIL:` | that process is down or was just restarted: `monitor.sh status`; the GW retries every `GW_RECONNECT_MS` (5 s) on its own, `.kxgw.reconnect[]` forces it |
| A tier missing from `.kxgw.tiers[]` | the component was not attached (`cat $PROCESS_LOG_DIR/.topology`) |
| REST 400 `BAD_REQUEST:` | the request: an unknown target (an `/.../idb` route without intraday-writedown) or a malformed typed parameter (`?d=notadate`, `?t1=garbage`); the `details` name the parameter or target |
| REST 500 `QUERY:` | the query failed on the tier; `details` carry the q error (a missing partition, a bad column). Check the tier's log |
| `./<date>/<table>. OS reports: No such file` from the hdb tier | a partition lacks a table (written by hand, or a fill that failed: `partition fill failed` in a writer's log). Fill it: `q core/utils/part.q -q <<< '.part.fill["'$HDB_DIR'";::]; exit 0'`, then `reload-hdb.sh -e <env>`; the next commit by any writer does this itself. Do not run `.Q.chk` while a writer is active |
| dual-mode: log says `vectors index DEGRADED`, ``.hdb.capability[`vectorIndexDegraded]`` is 1b | the live `vectors` rows could not be read or verified (usually the row above); the persisted index is still served and is never rebuilt empty over a table that could not be verified. Fix the partitions, then `reload-hdb.sh --rebuild -e <env>`; `rm -r <parent of HDB_DIR>/aiu/<HDB procName>` forces a rebuild |
| `cagra0` errors | expected without `kx.cuvs`; `.hdb.cuvs.status[]` gives the reason |

### End of day without intraday-writedown

| Symptom | Where to look |
| --- | --- |
| `END OF DAY SAVE FAILED` in an RDB log, `rdb_eod_failed` 1 | that RDB kept the day's rows in memory (live tables under a core TP, `.rdb.held` under query-scaling); fix the cause (usually `HDB_DIR` or the sym file) and run `.u.end[date]` (core) or `.u.endAs[date;1b]` (query-scaling) on it. Under query-scaling the TP has usually already had another RDB save the day |
| `unconfirmed` in the TP or an RDB log, `tp_eod_unconfirmed` or `rdb_eod_unconfirmed` 1 | the leader never confirmed a fenced end of day; the holders keep the rows. Check the partition under `HDB_DIR`, then `.u.qs.resolveEod[date]` on the TP or `.u.endAs[date;1b]` on one holder ([End of day](#end-of-day)) |
| `No eligible RDB` in the TP log, `tp_leader_present` 0 | no alive RDB has replayed with a non-null priority. A warning is normal while the RDBs replay at start-up; an error is a lost leader. End of day is held by everyone until one connects (`restart.sh RDB`). Check `RDB_EOD_PRIORITY*` and the `-role` of each RDB |

### Storage and loads

| Symptom | Where to look |
| --- | --- |
| `ownership: <role> may not write <table> for <date>` from `batch-load.sh` or `enrich.sh`, exit code 3 | the table belongs to another writer role and the date is still open (today, or a day the saver has not closed). Load a closed date, or wait for the day's closure record ([Storage](#storage-who-writes-what-and-when-a-day-is-saved)) |
| `WARN: kept N tplog file(s)` from `rotate-logs.sh` | those days have no `complete=1` closure record, so their logs are the only source they can be rebuilt from. Close the days (the WDB does it on start; `.wdb.closeDay[date]`), or delete by date alone with `--force` |
| `legacy-<stamp>/` under `IDB_DIR`, a `part.migrate: ... moved to` warning in the saver's log | the saver adopted the root ([Adopting an existing HDB directory](#adopting-an-existing-hdb-directory)) and moved intraday files that were not its own staging aside without merging them; the days they belonged to are rebuilt from their TP logs. Confirm the HDB has those dates, then delete the directory |

### The WDB

| Symptom | Where to look |
| --- | --- |
| `tp_leader_present` 0, `tp_wdb_saver_present` 0, `End of day <date> with NO saver registered` in the TP log | the WDB is down or not registered: `monitor.sh status -e`, `restart.sh WDB -e`, then `.wdb.status[]` on it. Nothing is lost while the TP logs exist: it rebuilds every day it missed before it goes live |
| `tp_wdb_flush_age_seconds` growing, query RDB memory growing | no flush is being reported: the WDB is down, refused (`saver:`, `wdb-ahead:` in its log) or stuck. Same steps as the row above |
| `Claim refused, another WDB is the saver` or `Registration refused, another WDB is the saver` in a WDB log | a second WDB was started, or the first one's handle is half open. The refused WDB has recovered and merged nothing. The TP lets a new one in once the registered one has been silent for `WDB_SAVER_TIMEOUT_MS` (`WDB_SAVER_BUSY_TIMEOUT_MS` while it reports merging or recovering); `.u.wdb.evict[]` on the TP drops it at once |
| `The saver lease (generation N) is held by ... claiming nothing` in a WDB log, `wdb_lease_waiting` 1 | the TP restarted and another WDB's lease may be live. The WDB takes over when the lease has not changed for the limit in the message. Check the host named there; if that WDB is dead, `.wdb.breakLease[]` on the waiting one |
| `... and that WDB is ALIVE: it rewrote its lease while this WDB watched` in a WDB log, repeated every minute, `wdb_lease_waiting` 1 | the holder is running but not attached to this TP (the TP restarted or moved and that WDB cannot reach it). No timeout ends this. Stop that WDB, or run `.wdb.breakLease[]` on the waiting WDB |
| `its process cannot be examined from here` in a WDB log | the holder on record ran on this host but `kill -0` or `ps` cannot say whether it is alive (another user's process, `ps` absent or restricted). The WDB waits as for a holder on another host. If that WDB is dead, `.wdb.breakLease[]` on the waiting one |
| `wdb.q does not start: no saver lease can be created`, or `The saver lease cannot be created under ...: This is NOT another WDB holding it` once a minute, `wdb_lease_error` 1 | `<HDB_DIR>/lease$` cannot be written or the filesystem has no hard links (SMB, Azure Files, some FUSE mounts, a read-only mount, permissions). The message carries the OS's reason. Fix the mount or the permissions; a running WDB picks the role up by itself, one that exited at start needs `restart.sh WDB -e` |
| `The saver lease of generation N is gone and cannot be written again` in the saver's log | the lease file was removed by hand and the directory can no longer be written. The saver writes nothing until it can. Fix the directory |
| `resetDay: refused, nothing moved (this WDB is not the saver ...)` | `.wdb.resetDay` was called on a WDB that is not the saver while another WDB holds the lease or may be alive. Call it on the saver. If that WDB is known to be dead, `.wdb.breakLease[]` on this process first. `.wdb.resetDayUnfenced[date]` moves the staging with no check and is the last resort |
| `was replaced as the saver by ... stopping before it writes` and the WDB exits | another WDB took a higher lease generation while this one was hung or cut off. Nothing to repair: the new holder recovers whatever was in flight |
| `While this WDB ... had no tickerplant the saver lease was taken by ...: giving it up` | the same, on a WDB that had no TP at the time: it stays up as a standby and claims again when it may |
| `The IDB has not confirmed a load within N ms` in the WDB log, `The IDB has not confirmed the load of ...` in an RDB log, `rdb_idb_load_late_total` rising | the IDB is hung or busy with a large load. The WDB and the RDBs carry on; rows shed meanwhile are on no tier until it answers. Check the IDB, `restart.sh IDB -e` if it is hung (it loads the day on start) |
| `wdb-ahead` in the WDB log, `wdb_ahead` 1 | the staging holds messages beyond the TP log (a truncated log, or a message published but not logged before a TP kill). Nothing is flushed for that date until `.wdb.resetDay[date]` on the WDB moves the staging to `IDB_DIR/quarantine/`; the date is then rebuilt from its log |
| `EOD for <date> closed INCOMPLETE (complete=0 reason=...)` in the WDB log, `wdb_incomplete_days` above 0 | the day was written partial: its TP log is missing (`missing-log`) or corrupt (`corrupt-log`), or under `REALTIME_PERSIST=0` there was no log (`no-log`) or a gap (`gap`). The staging is kept and the RDB holds are not released. Restore the log and run `.wdb.closeDay[date]` on the WDB, or accept the loss with `.u.wdb.resolve[date]` on the TP |
| `END OF DAY MERGE FAILED` in the WDB log, `wdb_eod_failed` 1 | the day stays unclosed and the WDB retries it every 300 s (usually a full disk under `HDB_DIR`). The message carries the cause; non-contiguous staging needs `.wdb.resetDay[date]` |
| `End of day <date> is unacknowledged` in the TP log, `tp_wdb_eod_unacked_days` above 0, `rdb_eod_unconfirmed` 1 on the RDBs | the WDB has not confirmed a closed day within `RDB_EOD_ACK_TIMEOUT_MS`: it is down, still merging, or closed the day `complete=0`. The RDBs keep their held tails, up to the cap |
| `End-of-day hold over its cap` in an RDB log, `rdb_eod_hold_shed_rows_total` rising | the tails held for unconfirmed days exceeded `RDB_EOD_HOLD_MAX_MB` and the oldest held rows were dropped. Nothing is lost while that day's TP log exists; get the WDB back |
| `END OF DAY SAVE FAILED` in an RDB log on a stack with intraday-writedown | someone ran `.u.endAs[date;1b]` on a query RDB by hand: it refuses to save, the WDB closes the day |
