# Operations guide

How to run the core tick stack with any set of components on one host, as an operator: what
each component needs installed, the attach recipe, every process and port, what to check after
startup, and which compositions have been run end to end through this exact path. Everything
below was executed on macOS with the lifecycle scripts and the shipped sample data; the Linux
path is the same scripts.

The sections on storage and on the WDB describe core 1.5 as built on 2026-12-02. They were
checked against the code and are exercised by the unit suites and the component harnesses on
macOS; they have not yet been walked by hand through this path, and the Linux run is owed.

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
energy"]` (an `.api.*` call never signals: a rejected query comes back as
`` `error`msg!("Only select/exec queries allowed; got head: !";"") ``, a table the catalog does
not place on the target as `` `error`msg!("Table is not available on requested target: x";"") ``,
and a tier failure as `` `error`msg!("RDB query failed";"type") `` — check for the `` `error ``
key); with dual-mode, `.api.listIndexes[]` and `.api.searchVec`; with doc-ingest,
`(hopen `::5020) (`.rag.ping;`)` answers `` `pong ``; with mcp, `curl localhost:8000/health`
answers `ok`. REST: `curl "localhost:5013/energy/meta"` on the core GW, or port 5019 when
query-scaling is attached (the GW's own REST listener is then off).

REST errors never come back as a 200. Both servers (the core GW's listener and the
query-scaling adapters) map the gateway's `` `error`msg `` dictionary and a handler's own
rejection through `core/utils/rest.q` to one JSON body, `{"code","text","details"}`, with the
class tag at the start of `details`:

| What went wrong | HTTP | `text` | `details` starts with |
| --- | --- | --- | --- |
| validation: unknown target or tier (`/energy/idb` without intraday-writedown), unknown table or column, a malformed typed parameter (`?d=notadate`, `?t1=garbage`), a missing required parameter | 400 | `bad_request` (kx.rest's own `missing` for an absent required parameter) | `BAD_REQUEST:` |
| no live connection for the tier, router or gateway not connected, no workers | 503 | `service_unavailable` | `UNAVAIL:` |
| queue full (query-scaling backpressure) | 503 | `busy` | `BUSY:` |
| request or database timeout | 504 | `gateway_timeout` | `TIMEOUT:` |
| the query failed on the tier (`HDB query failed: nosuchtable`) | 500 | `query_failed` | `QUERY:` |
| the client went away mid-request | 500 | `cancelled` | `CANCEL:` |

An `all` result in which every tier failed takes the common class (or 500 when they differ);
one in which only some tiers failed is a 200 whose JSON carries the error dictionary in the
failed tier's slot, so the rows that did come back are not lost. Unknown paths are 404.

### 5. Restart one process, stop everything

```bash
./core/scripts/restart.sh <PROC> -e /srv/tick/stack.env    # TP RDB HDB FH RTE GW or any component process
./core/scripts/shutdown.sh -e /srv/tick/stack.env
pgrep -fl -- '-procName'                                   # nothing left
```

`restart.sh` and `scale.sh` take their options in any position (`restart.sh -e E RDB` works).
A relative `-e` is resolved against the directory you run the script from, in every script.

After restarting a database process (RDB, HDB, IDB) the GW reconnects on its own
within `GW_RECONNECT_MS` (default 5000 ms, floor 250): when a tier's handle drops it lowers its
timer to that cadence and restores the 60 s housekeeping period once every tier answers again;
`h ".kxgw.reconnect[]"` still does it at once. Until then that tier answers
`` `error`msg!("No available RDB";"") `` inside the `all` dictionary (over REST: 503 for a
single-tier route, 200 with the error slot for an `all` result). Query-scaling workers and the
MCP server reconnect on their own. Shutdown kills only q processes launched from this
checkout by this user whose `-procName` and configured port match the recorded topology, stops
the MCP server, and leaves a watchdog pause flag that the next `startup.sh` clears.

After `restart.sh TP` the RDB, RTE and FH reconnect on their own. The RDB and RTE lower their
housekeeping timer to `TP_RECONNECT_MS` (default 2000 ms, floor 250) while the tickerplant is
unreachable and restore it on reconnect, so both are resubscribed within a few seconds; the RDB
replays the day's log on reconnect and comes back complete. With intraday-writedown the WDB
reconnects on the same cadence, recovers any day it has not closed and replays the current
day's log from its watermark (see [the WDB](#intraday-writedown-the-wdb)). The restarted TP
resumes the day it was on: it takes its date from the newest `<TPLOG_NAME><yyyy.mm.dd>` log in
`TPLOG_DIR` when that log is dated today or later (a forced `.u.endofday[]` leaves the TP a day ahead of the calendar),
otherwise today. It never reopens a day the RDB has already saved. To return a TP to the
calendar date after a forced end of day, stop it and move the later-dated log out of `TPLOG_DIR`
before restarting. The RTE runs on the shared subscriber helper (`core/utils/sub.q`, core
1.4.0) with replay `none`: it is stateless and republishes what it enriches, so replaying the
day's log would publish every enriched row a second time. Raw rows the TP received while the
RTE was disconnected are therefore never enriched, and the final tables (`energy` from
`energyRaw`, `weatherHeatIndex` from `weather`) miss them for good while the raw tables in the
TP log are complete. Keep TP restarts to quiet periods. After one, compare `count energyRaw` in
the TP log with `count energy` on the RDB and re-enrich from the log if the difference matters.
Closing the gap needs a replay from the message index at disconnect, a follow-up of the helper.
`.sub.status[]` on the RTE (and on any process built on the helper) shows the subscription's
state, handle, replay status and reconnect count; the `sub_*` metrics carry the same figures.

Under query-scaling the TP elects the RDB that owns end of day by priority among the RDBs
that have replayed: the core RDB at 0, replicas at 100, component roles never (null) unless
they set one. With intraday-writedown attached there is no election at all: the WDB is the
only saver, every RDB runs a query role with a null priority, and the rest of this paragraph
and the next do not apply (see [the WDB](#intraday-writedown-the-wdb)). Within a class the order is by name (`RDB_0`
before `RDB_1`, then `RDB_9` before `RDB_10`). When the leader's connection drops the TP promotes
the next in order and gives it every announced HDB reload list; when a higher-priority RDB
returns and replays (`restart.sh RDB`) it reclaims the role (the replica is demoted first), and
`restart.sh TP` re-derives the same leader because the priorities are static configuration.
There is always exactly one leader when any eligible RDB is up; the next end of day is saved
once and reloads the core HDB and every worker HDB. To pin the order, set `RDB_EOD_PRIORITY`
(every RDB of the stack, so the order is then by name), `RDB_EOD_PRIORITY_<procName>` (one
process, e.g. `RDB_EOD_PRIORITY_RDB_1=5`) or `-eodPriority n` on the q line; a null or
non-numeric value means ineligible. The TP log has one line per change
(`Leader RDB: old -> new (priority p) epoch n reason register|ready|close|saveFailed`) and
`tp_leader_epoch` counts them; `No eligible RDB` means `tp_leader_present` 0 — an error when a sitting
leader was just lost (reason `close` / `saveFailed`), a warning during start-up (reason `register` / `ready`:
the RDBs have registered but none has replayed yet).

End of day under query-scaling is fenced. The TP tells each RDB whether it saves
(`.u.endAs[date;isLeader]`); the leader saves and confirms (`.u.eodAck`), and every other RDB
holds the closing day in memory (`.rdb.held`, metrics `rdb_eod_held_days` / `rdb_eod_held_rows`)
until the TP relays the confirmation (`.u.eodConfirmed`). New rows keep flowing into the
emptied live tables, so a hold never blocks the next day. If the leader's save fails
(`END OF DAY SAVE FAILED`, `rdb_eod_failed`, the leftover rows held under the date) or the
leader dies before confirming, the TP promotes the next eligible RDB and tells it to save the
day from its held rows. A save that is merely slow is never reissued. After
`RDB_EOD_ACK_TIMEOUT_MS` (default 300000) an unconfirmed day is an error on the TP
(`tp_eod_unconfirmed`) and on every holder (`rdb_eod_unconfirmed`), and the holders keep the
rows: check the partition under `HDB_DIR`, then either `.u.qs.resolveEod[date]` on the TP (every
RDB releases the day) or `.u.endAs[date;1b]` on one holder (it saves and confirms). A TP
restarted during a save loses the pending state; the leader re-sends its confirmation when it
reconnects, and a holder whose confirmation never arrives reports it after the timeout.
Without query-scaling nothing is fenced: the core TP sends plain `.u.end`, the leader saves,
every other RDB clears at once, and a failed save keeps the rows in the live tables — fix the
cause and run `.u.end[date]` on that RDB. In every case the save itself is the same sequence:
the day is built aside, committed by rename and closed with a record
([Storage](#storage-who-writes-what-and-when-a-day-is-saved)).

`restart.sh MCP` returns once `/health` answers again (up to 180 s on a first start while the
venv syncs and the model loads); `NOT READY` is exit 1 from the hook. `mcp.sh stop|status` act
on this stack's server only: the pid in `$PROCESS_LOG_DIR/MCP.pid`, else the process listening
on this stack's `MCP_PORT` when it is this checkout's server binary. `mcp.sh` needs an action
(`start|stop|restart|status`); with none, or an unknown one, it prints the usage and exits 1 rather
than starting the server.

## Components: processes, ports, settings

Ports are the shipped defaults; every one is an env variable. Nothing below collides, so any
combination can run on one host with no port changes.

| Component | Processes it adds | Ports (variable) | Settings most often changed | What to check after startup |
| --- | --- | --- | --- | --- |
| core | TP, RDB, HDB, FH, RTE, GW | 5010 TP (`TICK_PORT`), 5011 RDB, 5012 HDB, 5013 GW q-IPC + REST (`GW_PORT`), 5014 FH, 5016 RTE | `HDB_DIR TPLOG_DIR PROCESS_LOG_DIR FH_TIMER LOG_LEVEL QUERY_TIMEOUT`; `PART_STAGE_MAX_AGE_HOURS` (default 24: age at which an abandoned partition build under `$HDB_DIR/stage$` is swept); `TP_RECONNECT_MS` (default 2000: RDB/RTE reconnect cadence while the TP is down; the housekeeping period is lowered to it and restored on reconnect, floor 250); `GW_RECONNECT_MS` (default 5000: the GW's cadence while a tier is down, same scheme); `RDB_EOD_PRIORITY` / `RDB_EOD_PRIORITY_<procName>` (end-of-day election order under query-scaling, lower wins; default by role), `RDB_EOD_ACK_TIMEOUT_MS` (default 300000: how long an unconfirmed fenced end of day waits quietly) | `monitor.sh status` 6/6 OK; `.kxgw.query[`all;"count energy"]` |
| intraday-writedown | IDB (before the core), WDB (after it); the core RDB runs `-role query` | 5015 IDB (`IDB_PORT`), 5017 WDB (`WDB_PORT`: health, metrics and operator calls, no queries); the GW's `rdb` tier stays on the core RDB, 5011 | `IDB_DIR FLUSH_INTV_MIN` (default 5 min), `RDB_EOD_HOLD_MAX_MB` (1024), `WDB_SAVER_TIMEOUT_MS` (30000); the rest in [Settings](#settings-added-and-removed-in-core-15) | `.kxgw.tiers[]` is `` `rdb`hdb`idb ``; `(hopen `::5017) ".wdb.status[]"` shows `registered` 1b and `state` `` `idle ``; after the first flush `IDB_DIR/stage/<date>/0000000000_0_<n>/` exists |
| query-scaling | QR (before the core), per worker i: RDB_i, HDB_i, QP_i; REST_GW_j adapters | 5018 QR (`QR_PORT`), 5019 REST adapters (`REST_PORT`, shared), workers from 5040 (`PARALLEL_PORT_RANGE_START`): RDB_i = base+3i, HDB_i = +1, QP_i = +2 | `-m N` workers, `REST_GW_COUNT`, `REQ_TIMEOUT`, `MAX_QUEUE_DEPTH` | "Waiting for N worker(s) ... ready."; `scale.sh status -e`; REST on 5019 (the GW's REST is off); `(hopen `::5018) "select from WORKERS"` all `alive` |
| query-api | none (extends the GW) | — | — | `h ".api.tables[]"`; `.api.qsql[`rdb;"exec .q.system from energy"]` is rejected |
| batch-ingest | none persistent (`BATCH` one-shot loader) | — | `RELOAD_CONCURRENCY` | `batch-load.sh -e ... -f <csv> -t <table> -d <date>` then the date appears on the `hdb` tier without a restart |
| dual-mode | none (extends HDB and GW; adds the `content`/`vectors` tables) | — | `EMBED_MODEL EMBED_DIMS EMBED_METRIC`, with query-scaling `VECTOR_HDB_COUNT` | "Waiting for a vector-capable HDB... ready."; `.api.listIndexes[]`; `(hopen `::5012) ".hdb.capabilityFlags[]"`; index files under `<parent of HDB_DIR>/aiu/HDB/` |
| doc-ingest | INGEST | 5020 (`INGEST_PORT`) | `INGEST_TOKENIZE INGEST_PYTHON` | "Waiting for INGEST to answer .rag.ping... ready."; `tokenizer ready` in the INGEST log (or the dense-only warning) |
| gpu | none (extends the designated HDB and the GW) | — | `CUVS_ENABLE CUVS_LIB_PATH CUVS_HDB_COUNT CAGRA_INDEX_HOME` | the startup line "GPU index on HDB: ..." — a live index, or `kx.cuvs unavailable — cagra0 not served (hnsw0/bm25 unaffected)`; `(hopen `::5012) ".hdb.cuvs.status[]"` |
| mcp | the Python MCP server (not a q process; `mcp.sh`, pid file in `PROCESS_LOG_DIR`) | 8000 (`MCP_PORT`, HTTP) | `MCP_HOST MCP_PORT MCP_AUTOSTART EMBED_DEVICE` | `curl localhost:8000/health` → `ok`; `/ready` JSON; `mcp.sh status -e`; search tools appear in the tool list only with dual-mode; `kdbx_run_sql_query` is never listed against the gateway (no SQL interface there), clients use `kdbx_run_q_sql_query` or `kdbx_query` |

`monitor.sh` watches q processes only; the MCP server is reported by `mcp.sh status` and
`/health`.

## Storage: who writes what, and when a day is saved

Core 1.5 gives every table on disk one writer, every date a record that says whether it is
saved, and every write the same sequence. The code is `core/utils/part.q`, loaded in every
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
<HDB_DIR>/closed$/.migrated         written by the first 1.5 start
```

`stage$` and `closed$` are permanent. Their names end in `$` because q's `\l` skips such
entries; a dot-directory is not skipped (a text file under one fails an HDB reload). Backup
jobs can skip `stage$`. A table directory with neither marker is data from before 1.5 and
belongs to the table's owner.

Every write is built aside under `stage$/<op>/` and renamed into place, so no reader sees a
half-written table. A new date is exposed by one rename, with empty stubs of the other
partitioned tables inside it. A table of an existing date is replaced by two renames (the old
directory aside, the new one in); the table is missing for an instant between them, and the
writer reloads the HDBs afterwards. The only in-place writes left are an owner's append to its
own existing table (INGEST's later batches of a day) and the embedding loader's `vectorID`
column on `content`.

**Known corruption window: `content/vectorID`.** The last step of
`components/dual-mode/src/enrich-load.q` rewrites the nested `vectorID` column of the live
`<HDB_DIR>/<date>/<content table>` in place. A nested column is two files (`vectorID` and
`vectorID#`), written one after the other, with no copy of the old column kept and no `.owner`
update. If the loader is killed, the host dies or the disk fills between the two files, the
column of that date is corrupt: queries that read `vectorID` for the date fail or return
associations of other rows. The other columns, the `vectors` table and the sym file are not
affected. The loader runs as a delegate when `ingest` owns the table, so it is refused on an
open date, but nothing protects a closed date against this window. Recovery: re-run
`enrich-load.q` for the date with the same vectors and map files (`-mode overwrite` when the
vectors partition came from that one file), check a query on `vectorID`, then reload the HDBs.
Run enrichment for a date with no other writer of its content partition. The full description
is in `components/dual-mode/README.md`, "Known gap: the in-place `content/vectorID` rewrite".

A build abandoned by a killed process is swept: at once when its process ran on this host and
is gone, otherwise after 60 minutes for a stub and after `PART_STAGE_MAX_AGE_HOURS` (24) for
a table build. The sweep runs when the WDB, INGEST or a loader starts, and at every fill.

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
- `reason=migration` marks a date that was already on disk at the first 1.5 start.
- `by=rdb` records carry `epoch=-1` and `msgs=-1` (the core RDB has neither).
- A day with no rows still gets a record.

```bash
grep -L '^complete=1$' "$HDB_DIR"/closed\$/20*      # closed days that are not complete
```

Three things read it: the WDB's recovery (a past day with a log or staging and no record is
rebuilt), the batch delegate rule above, and log rotation.

### Log rotation

`rotate-logs.sh` deletes a TP log older than `--tp-keep-days` only when its date's record says
`complete=1`. Logs kept for that reason are listed on stderr (`WARN: kept N tplog file(s)`).
`--force` deletes by date alone, as before 1.5. On an HDB with no `closed$` directory yet the
date alone decides.

### The sym file

The launcher creates `<HDB_DIR>/sym` before any process starts (`ra_ensure_sym`, called by
`ra_ensure_dirs` on every launch path): an 8-byte empty symbol list written to a private temp
file and hard-linked into place. Two first writers of a fresh HDB used to be able to wipe each
other's symbols; with the file in place q extends it under a lock and concurrent writers are
safe. The step never touches an existing non-empty file.

- A zero-byte `sym` in an HDB that holds no data is repaired.
- A zero-byte `sym` beside data stops the start with an error: restore it from a backup. An
  empty one would silently decode the symbol columns on disk to the wrong values.
- The HDB volume must support hard links. Where it does not, a warning is printed and q
  creates the file on first write, which is unsafe with concurrent first writers.
- A command that starts a writer outside the launcher runs
  `components/deploy/docker/entrypoints/ensure-sym.sh <HDB_DIR>` first. Every writer process
  also runs the same step itself at start (`.part.ensureSym`).

### Upgrading an existing data directory to 1.5

Nothing to run. On its first connect the saver (the WDB, or the core RDB without
intraday-writedown) writes a `complete=1 reason=migration` record for every date directory
already in the HDB that is before the TP's current date, then `closed$/.migrated`. No row is
read. With intraday-writedown it also moves the old staging (`today/`, `.watermark`,
`.today-date`, `.final-flushed`, `stale-<date>`) into `IDB_DIR/legacy-<stamp>/` without
merging it. Days the old code left unsaved, and days with a retained TP log and no HDB
directory, get no record and are rebuilt from their logs by the WDB. A retained log whose date
already has an HDB directory is never replayed, so earlier batch corrections survive.

## Intraday writedown: the WDB

With `-c intraday-writedown` the save belongs to one standalone process, the WDB (writedown
database). The component's internals are in
[components/intraday-writedown/README.md](components/intraday-writedown/README.md); this
section is what an operator needs.

| Process | Port | What it does |
| --- | --- | --- |
| TP | 5010 | also keeps the saver registry and relays the WDB's cuts and confirmations |
| RDB (`-role query`) | 5011 | serves the `rdb` tier; holds only the rows the WDB has not flushed; never saves |
| WDB | 5017 (`WDB_PORT`) | the only saver: flushes every `FLUSH_INTV_MIN`, merges at end of day, recovers. Serves no queries |
| IDB | 5015 (`IDB_PORT`) | serves the current day's flushed rows on the `idb` tier |

There is no chained RDB any more. "All of today" is `rdb` + `idb`.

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

From step 2 until step 5 the closed day answers on no tier (see Known limits). New-day rows
queue behind the merge in the WDB and are flushed after it.

When the hold is over its cap, whole held days go first (oldest first), then the oldest rows
of the last one, with an error per shed and `rdb_eod_hold_shed_rows_total`. That loses nothing
while the day's TP log exists, because the WDB rebuilds the day from the log.

### Restarting it, and what it recovers

**Restarting a dead WDB is not automatic.** `monitor.sh -e <env>` relaunches it when it is run
by hand or from cron, and `restart.sh WDB -e <env>` does it on request. Unattended supervision
on bare metal depends on the systemd units of a later change. What is built in is the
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
| TP restarted | reconnects, replays from its watermark | none lost |
| closed day, TP log missing | merges what was staged; record `complete=0 reason=missing-log`; staging kept, holds not released | the tail after the last flush, unless an RDB still holds it |
| closed day, TP log corrupt | replays the valid prefix; `complete=0 reason=corrupt-log` | the tail past the corruption |
| staging beyond the TP log | refuses (`wdb-ahead`): a past day stays unclosed; for the current day the WDB does not register and flushes nothing. Either lasts until `.wdb.resetDay[date]` | none skipped silently |
| a second WDB started | refused by the TP while the first is heard; a replaced one stops at its next write | none |
| disk full at a flush | the rows stay in memory; the next flush covers them | none |
| disk full at the merge | the day stays unclosed and is retried every 300 s | none |
| IDB down | flushed rows are on no tier until the IDB starts (it loads the day on start) | none lost |
| an HDB down at end of day | a warning and `wdb_hdb_reload_failures_total`; that HDB loads the date when it starts | none |

A `complete=0` day is not retried automatically. Restore its log and run
`.wdb.closeDay[date]`, which replays it and replaces the record with `complete=1`.

### Operator calls

| Call | On | Use |
| --- | --- | --- |
| `.wdb.status[]` | WDB | registration, epoch, state, date, watermark, unclosed dates, reload list |
| `.wdb.closeDay[date]` | WDB | recover a past date that is unclosed or closed `complete=0` |
| `.wdb.resetDay[date]` | WDB | after `wdb-ahead` or non-contiguous staging: move the date's staging to `IDB_DIR/quarantine/` so it is rebuilt from its log |
| `.wdb.addHdb[host;port]` | WDB | add an HDB to the reload list (`scale.sh up` does it) |
| `.u.wdb.evict[]` | TP | drop the registered WDB so another can register at once |
| `.u.wdb.resolve[date]` | TP | release the RDB holds of a day the WDB cannot confirm; the code never does this itself |
| `.rdb.held[date]` | RDB | read the tail held for an unconfirmed day |
| `.idb.reload[]` | IDB | load everything committed for the day it serves |

What to alert on: `tp_wdb_saver_present` 0, `tp_wdb_flush_age_seconds` above a few flush
intervals, `tp_wdb_eod_unacked_days` above 0 for longer than a merge takes,
`wdb_unclosed_days`, `wdb_incomplete_days`, `wdb_ahead`, `wdb_eod_failed`,
`rdb_eod_hold_shed_rows_total` rising.

### Without a TP log

With `REALTIME_PERSIST=0` and intraday-writedown attached, the WDB still flushes and merges:
the setting means "no TP log", not "nothing on disk" (without the component it still means no
end-of-day save). Rows that arrive while the WDB is down are lost, from disk and, at the first
flush after it returns, from the `rdb` tier. The window is one flush interval plus the
downtime. The RDBs clear at end of day instead of holding. A day on which the WDB missed any
message closes `complete=0 reason=gap`. That includes a day on which the WDB registered after
the TP had already published rows, which a normal start can produce with a fast feed, because
the WDB starts after the core.

## Settings added and removed in core 1.5

| Setting | Default | Set in | Meaning |
| --- | --- | --- | --- |
| `WDB_PORT` | 5017 | intraday-writedown `component.env` | the WDB's port (health, metrics, operator calls). It took the port `CHAINED_RDB_PORT` had |
| `RDB_EOD_HOLD_MAX_MB` | 1024 | same | cap, in MB, on the closed-day tails one query RDB holds until the WDB confirms; 0 holds nothing |
| `WDB_SAVER_TIMEOUT_MS` | 30000 | same | silence after which the TP lets another WDB replace an idle one; the WDB beats at a third of it |
| `WDB_SAVER_BUSY_TIMEOUT_MS` | 1800000 | same | the same limit while the WDB reports merging or recovering |
| `WDB_REPLAY_CHUNK_ROWS` | 1000000 | same | rows a recovery replay holds in memory before it commits an int-partition |
| `WDB_CLOSED_REPORT_DAYS` | 10 | code default, not exported | days of closed dates the WDB reports when it registers |
| `PART_STAGE_MAX_AGE_HOURS` | 24 | `samples/env/core.env` | age at which an abandoned table build under `HDB_DIR/stage$` or `IDB_DIR/wip` is swept |
| `IDB_DIR`, `IDB_PORT`, `FLUSH_INTV_MIN` | unchanged | | staging root, the IDB, minutes between flushes |
| `RDB_EOD_ACK_TIMEOUT_MS` | 300000, unchanged | | now also how long a closed day may wait for the WDB's acknowledgement before the TP reports it |

Each reader carries the same default in code, so a process started by hand behaves the same.
The defaults for `RDB_EOD_HOLD_MAX_MB` and `WDB_SAVER_TIMEOUT_MS` are first values, not tuned
ones: size the cap to the memory an RDB can spare, and the timeout to how quickly a second WDB
should be allowed to take over.

Removed, with no alias and no warning:

- `CHAINED_RDB_PORT` and the `CHAINED_RDB` process. An env file that still sets the variable
  is not an error; nothing reads it.
- The redirect of the GW's `rdb` tier to the chained RDB. The tier is the core RDB on
  `RDB_PORT`. The launch variable `GW_RDB_PORT` still exists for a component that needs to
  point the tier elsewhere; nothing shipped sets it.
- The RDB roles `writedown` and `chained`. The shipped roles are `leader`, `follower` and
  `query`.

The launcher (`startup.sh`, `restart.sh`, `monitor.sh`, `shutdown.sh`, `scale.sh`) remains the
orchestrator in 1.5. The stack resolver proposed in PR #2 is a separate change that the
launcher is to be kept alongside; nothing in this guide depends on it.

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
| `all -m 2` | 17 + server | 15 s | every readiness line; `all` keyed `rdb`hdb`idb` through the router; `.api.searchVec`; `searchVecGpu` rejected with "No QP workers available" (no GPU); `.rag.ping`; `/ready`; REST 5019 | QP_0 |
| `intraday-writedown,query-scaling -m 2` | 16 | 4 s | `all` keyed `rdb`hdb`idb` through the workers; REST `/energy/idb`; the core RDB and the replicas shed on the WDB's cuts (nobody is elected), so `all` counts every row once — `components/query-scaling/tests/run_composition_e2e.py` asserts it | RDB_1, IDB |

The three rows that include intraday-writedown (`intraday-writedown`, `all -m 2` and the
composition) were run by hand through this path before core 1.5, when the component still had
a chained RDB. Their process counts and checks hold for the WDB design, but the hand pass has
not been repeated on it: since 1.5 those stacks are exercised by
`components/intraday-writedown/tests/run_e2e.py` and
`components/query-scaling/tests/run_composition_e2e.py`, which start them through
`startup.sh`, kill and restart the WDB, the IDB and an RDB, and force an end of day.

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

- **`intraday-writedown` + `query-scaling`: the WDB is the only saver.** The core RDB and
  every worker replica (RDB_i) run `rdb-query.q`: they shed on the WDB's cuts (so `all` through
  the router counts every row once) and are never elected. The TP is in saver mode:
  `tp_leader_present` means "a WDB is registered", `tp_eod_pending` and `tp_eod_unconfirmed`
  stay 0, `rdb_leader` is 0 on every RDB, and the `tp_wdb_*` metrics carry the state. A pinned
  `RDB_EOD_PRIORITY` on any RDB of such a stack is fatal at its start. While the WDB is down
  nothing is flushed and the query RDBs grow; an end of day in that window is held by every RDB
  (up to `RDB_EOD_HOLD_MAX_MB`) and the day is rebuilt from its TP log when the WDB returns.
- **`intraday-writedown`: the closed day is in no query tier during the merge.** The IDB serves
  the current day only, so from midnight until the WDB has merged the day and the HDBs have
  reloaded, that day's rows answer on no tier. With a healthy WDB that is the length of the
  merge; with the WDB down it lasts until it returns.
- **`intraday-writedown`: nothing restarts a dead WDB unattended.** `monitor.sh` relaunches it
  when it is run (by hand or from cron); unattended supervision on bare metal comes with the
  systemd units of a later change. The WDB recovers its own state whenever it starts.
- **`intraday-writedown`: a query RDB's memory is unbounded while the WDB is down during the
  day.** Only the end-of-day hold is capped. Alert on `tp_wdb_flush_age_seconds`.
- **`intraday-writedown` refuses a segmented HDB root** (`par.txt`). The core RDB without the
  component still saves a segmented root, in place with `.Q.dpft`: no build aside, no `.owner`
  markers and no closure record, so the log-rotation guard and the batch delegate rule have
  nothing to read for those dates.
- **`gpu` without `kx.cuvs` and `kx.gpu`** (macOS, any host without the modules): `startup.sh`
  refuses `-c gpu` and `-c all` before anything starts, naming the module and the module roots
  it searched. `RA_SKIP_MODULE_CHECK=1` starts the stack anyway; it then degrades: `cagra0` is
  unavailable with the reason in the startup output, `.hdb.cuvs.status[]` and the HDB log, and
  `hnsw0`/`bm25` are unaffected.
- **`deploy` and the templates** are not attachable: `-c deploy` and `-c _template` (any `_*`)
  are rejected with a message saying why, and `all` skips them. `all` may be combined with
  names (`-c all,mcp` is the same as `-c all`).
- **Every partition carries every table.** Each commit of a date (the saver's end of day, a
  batch load, a document ingest, an enrichment) ends with a fill: each date partition under
  `HDB_DIR` gets an empty table for every catalog-partitioned table it lacks, so a one-table
  batch load or an end of day that had no rows for a table does not make `hdb` queries fail
  with `./<date>/<table>. OS reports: No such file`. The empty tables are built aside and
  renamed in only where nothing exists (they carry a `.stub` marker). Nothing in the tree runs
  `.Q.chk` any more, and it must not be run by hand while any writer is active: it writes in
  place and can land on another writer's half-written table. To fill by hand see
  [Troubleshooting](#troubleshooting).
- **A core RDB without intraday-writedown still loses a day it was down for at midnight.** No
  closure record is written for that date, so `rotate-logs.sh` keeps its TP log and the date
  stays refused to the batch delegate rule while the log is there. Nothing rebuilds it
  automatically.
- **A TP restart loses enrichment.** The RTE runs on the subscriber helper with replay `none`
  (a replay would republish the day's enriched rows), so rows published while it was
  disconnected (a few seconds with `TP_RECONNECT_MS`) are missing from the enriched tables for
  good; see §5. Processes that hold state (the fixture subscriber, a component's own) replay
  the TP log at every connect and come back complete; on a `-noPersist` stack there is no log
  and they are live-only (`.sub.status[]` reports `replayStatus` `skipped`, "no tplog").
- **`query-scaling` leadership within one priority class is first-ready.** Across classes the
  order is fixed (core RDB 0, intraday-writedown RDB 0, replicas 100, pins), but among equal
  priorities a later-ready RDB never displaces a sitting leader, so after a TP restart with
  the core RDB down the replica that replayed first leads. End of day is correct either way.
  A TP restart during a fenced end of day loses the pending state (the leader's re-sent
  confirmation or the operator resolves it, see §5). With intraday-writedown attached nobody
  is elected (first bullet): a day closed while the WDB is down is rebuilt from its TP log
  when the WDB returns.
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
| `./<date>/<table>. OS reports: No such file` from the hdb tier | a partition lacks a table (written by hand, or a fill that failed: `partition fill failed` in a writer's log). Fill it: `q core/utils/part.q -q <<< '.part.fill["'$HDB_DIR'";::]; exit 0'`, then `reload-hdb.sh -e <env>`; the next commit by any writer does this itself. Do not run `.Q.chk` while a writer is active |
| dual-mode: log says `vectors index DEGRADED`, `.hdb.capability[`vectorIndexDegraded]` is 1b | the live `vectors` rows could not be read or verified (usually the row above); the persisted index is still served. Fix the partitions, then `reload-hdb.sh --rebuild -e <env>`; `rm -r <parent of HDB_DIR>/aiu/<HDB procName>` forces a rebuild |
| dual-mode: `searchVec` succeeds with no results after a restart | before 2026-11-04 an empty rebuild over the good index; now impossible without `vectorIndexDegraded`. Check `.hdb.aiu.status[]` on the writer HDB |
| `END OF DAY SAVE FAILED` in an RDB log, `rdb_eod_failed` 1 | that RDB kept the day's rows in memory (live tables under a core TP, `.rdb.held` under query-scaling); fix the cause (usually `HDB_DIR` or the sym file) and run `.u.end[date]` (core) or `.u.endAs[date;1b]` (query-scaling) on it — under query-scaling the TP has usually already had another RDB save the day. With intraday-writedown an RDB reports this only when someone ran `.u.endAs[date;1b]` on it by hand: a query RDB refuses to save, the WDB closes the day |
| `unconfirmed` in the TP or an RDB log, `tp_eod_unconfirmed` / `rdb_eod_unconfirmed` 1 | the leader never confirmed a fenced end of day; the holders keep the rows. Check the partition under `HDB_DIR`, then `.u.qs.resolveEod[date]` on the TP or `.u.endAs[date;1b]` on one holder (§5) |
| `No eligible RDB` in the TP log, `tp_leader_present` 0 (without intraday-writedown) | no alive RDB has replayed with a non-null priority (a WARN with reason `register`/`ready` is normal while the RDBs replay at start-up; an ERROR with reason `close`/`saveFailed` is a lost leader); end of day is held by everyone until one connects (`restart.sh RDB`) — check `RDB_EOD_PRIORITY*` and the `-role` of each RDB |
| `tp_leader_present` 0 with intraday-writedown, `tp_wdb_saver_present` 0, `End of day <date> with NO saver registered` in the TP log | the WDB is down or not registered: `monitor.sh status -e`, `restart.sh WDB -e`, then `.wdb.status[]` on it. Nothing is lost while the TP logs exist: it rebuilds every day it missed before it goes live |
| `tp_wdb_flush_age_seconds` growing, query RDB memory growing | no flush is being reported: the WDB is down, refused (`saver:`, `wdb-ahead:` in its log) or stuck. Same steps as the row above |
| `Registration refused, another WDB is the saver` in a WDB log | a second WDB was started, or the first one's handle is half open. The TP lets a new one in once the registered one has been silent for `WDB_SAVER_TIMEOUT_MS` (`WDB_SAVER_BUSY_TIMEOUT_MS` while it reports merging or recovering); `.u.wdb.evict[]` on the TP drops it at once |
| `wdb-ahead` in the WDB log, `wdb_ahead` 1 | the staging holds messages beyond the TP log (a truncated log, or a message published but not logged before a TP kill). Nothing is flushed for that date until `.wdb.resetDay[date]` on the WDB moves the staging to `IDB_DIR/quarantine/`; the date is then rebuilt from its log |
| `EOD for <date> closed INCOMPLETE (complete=0 reason=...)` in the WDB log, `wdb_incomplete_days` above 0 | the day was written partial: its TP log is missing (`missing-log`) or corrupt (`corrupt-log`), or under `REALTIME_PERSIST=0` there was no log (`no-log`) or a gap (`gap`). The staging is kept and the RDB holds are not released. Restore the log and run `.wdb.closeDay[date]` on the WDB, or accept the loss with `.u.wdb.resolve[date]` on the TP |
| `END OF DAY MERGE FAILED` in the WDB log, `wdb_eod_failed` 1 | the day stays unclosed and the WDB retries it every 300 s (usually a full disk under `HDB_DIR`). The message carries the cause; non-contiguous staging needs `.wdb.resetDay[date]` |
| `End of day <date> is unacknowledged` in the TP log, `tp_wdb_eod_unacked_days` above 0, `rdb_eod_unconfirmed` 1 on the RDBs | the WDB has not confirmed a closed day within `RDB_EOD_ACK_TIMEOUT_MS`: it is down, still merging, or closed the day `complete=0`. The RDBs keep their held tails, up to the cap |
| `End-of-day hold over its cap` in an RDB log, `rdb_eod_hold_shed_rows_total` rising | the tails held for unconfirmed days exceeded `RDB_EOD_HOLD_MAX_MB` and the oldest held rows were dropped. Nothing is lost while that day's TP log exists; get the WDB back |
| `ownership: <role> may not write <table> for <date>` from `batch-load.sh` or `enrich.sh`, exit code 3 | the table belongs to another writer role and the date is still open (today, or a day the saver has not closed). Load a closed date, or wait for the day's closure record ([Storage](#storage-who-writes-what-and-when-a-day-is-saved)) |
| `table X has two owners` and every q process dies at start | two attached components (or a component and the catalog file) claim the same table. Remove one `.catalog.claim`; the launcher does not check this before starting |
| `WARN: kept N tplog file(s)` from `rotate-logs.sh` | those days have no `complete=1` closure record, so their logs are the only source they can be rebuilt from. Close the days (the WDB does it on start; `.wdb.closeDay[date]`), or delete by date alone with `--force` |
| `ERROR: <HDB_DIR>/sym is empty (zero bytes) but <HDB_DIR> holds data` at startup | the sym file was lost or truncated; symbol columns on disk were enumerated against it. Restore `sym` from a backup. The launcher does not recreate it beside data |
| `legacy-<stamp>/` under `IDB_DIR` after an upgrade, `pre-1.5 intraday staging ... moved` in the WDB log | the first 1.5 start moved the old staging (`today/`, `.watermark`, `stale-<date>`) aside without merging it; the days it belonged to are rebuilt from their TP logs. Confirm the HDB has those dates, then delete the directory |
| `No available RDB` in a tier slot, REST 503 `UNAVAIL:` | that process is down or was just restarted: `monitor.sh status`; the GW retries every `GW_RECONNECT_MS` (5 s) on its own, `.kxgw.reconnect[]` forces it |
| REST 400 `BAD_REQUEST:` | the request: an unknown target (a `/…/idb` route without intraday-writedown), a malformed typed parameter (`?d=notadate`, `?t1=garbage`) — the `details` name the parameter or target |
| REST 500 `QUERY:` | the query failed on the tier; `details` carry the q error (a missing partition, a bad column) — check the tier's log |
| `Waiting for ... NOT READY` | the component's process log (QP_i, HDB, INGEST, `MCP_<timestamp>.log`) |
| `No topology record` from `monitor.sh` | the stack was never started with this `PROCESS_LOG_DIR`; pass the same `-e` as `startup.sh` |
| A tier missing from `.kxgw.tiers[]` | the component was not attached (`cat $PROCESS_LOG_DIR/.topology`) |
| `cagra0` errors | expected without `kx.cuvs`; `.hdb.cuvs.status[]` gives the reason |
| MCP `/health` never answers | `$PROCESS_LOG_DIR/MCP_<timestamp>.log`; `uv` missing, venv sync failed, or the model is not cached |
