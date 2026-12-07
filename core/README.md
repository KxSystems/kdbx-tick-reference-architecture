# Core Tick Architecture

The hardened basic KDB-X tick architecture, and the only thing a [component](../ARCHITECTURE.md)
may assume exists. It is complete and useful on its own; components attach to it through the
hooks described below without editing any core file.

## Description

Six q processes:

- **Tickerplant (TP)** — receives updates from the feedhandler and distributes them to all subscribers; logs to disk for replay; rolls the day over at midnight
- **Feedhandler (FH)** — runs the publishers in `FH_ANALYTIC_DIR` on a timer and publishes to the tickerplant
- **Realtime Database (RDB)** — subscribes to the catalog's streaming tables, holds today's data in memory, saves to the HDB at end of day
- **Historical Database (HDB)** — serves the on-disk date partitions; reloads on request
- **Real-Time Engine (RTE)** — subscribes to the tickerplant, runs enrichment functions, and publishes derived or transformed tables back to the tickerplant
- **Gateway (GW)** — routes queries to the registered query tiers (`rdb`, `hdb`, and any a component adds) over q-IPC and REST

### Architecture Diagram

![core architecture](../arch/core.drawio.png)

## Usage

### Prerequisites

A licensed KDB-X runtime with `q` on `PATH` and these modules in `$QPATH` (default `~/.kx/mod`):

- [logging](https://github.com/KxSystems/logging) (`kx.log`) — loaded by every process
- [printf](https://github.com/KxSystems/printf) (`kx.printf`)
- [kx.rest](https://code.kx.com/kdb-x/modules/rest-server/overview.html) — the GW's REST listener

```bash
git clone https://github.com/KxSystems/logging.git /tmp/logging
git clone https://github.com/KxSystems/printf.git  /tmp/printf
mkdir -p ~/.kx/mod/kx
cp /tmp/logging/log.q    ~/.kx/mod/kx/log.q
cp /tmp/printf/printf.q  ~/.kx/mod/kx/printf.q
export QPATH="$QPATH:$HOME/.kx/mod"     # add to .bashrc / .zshrc
```

Verify with `q -q` and ``.l:use`kx.log`` — a missing module reports `notfound:` plus every path it tried.

The lifecycle scripts need Bash 3.2 or later and run on macOS and Linux. The tests also need
Python 3 and `curl`.

### Configuration

Configuration is composed from three layers, in this order:

1. **Your file**, passed with `-e` — plain `export X=value` lines, only for what you change.
2. [`samples/env/core.env`](../samples/env/core.env) — every core setting with its default, in
   the `${X:-default}` form, so it only fills gaps.
3. One `component.env` per attached component (same form).

Running without `-e` uses the shipped defaults: everything under the checkout, runtime files in
`app/`, ports 5010–5016.

| Variable | Default | Description |
| --- | --- | --- |
| RA_HOME | launch directory | Repository root; every other path is derived from it and is absolute |
| SCHEMA_DIR | `$RA_HOME/samples/schemas` | One or more `.q` files defining the tables (every table starts with `time`, `sym`) |
| CATALOG_FILE | `$RA_HOME/config/catalog.q` | **Required** deployment catalog, see below |
| FH_ANALYTIC_DIR | `$RA_HOME/samples/data/fh-analytics` | `.q` files defining `.fh.upsert.*` publishers for the FH |
| ANALYTIC_DIR | `$RA_HOME/samples/analytics` | `.q` files registering REST endpoints for the GW |
| RTE_ENRICH_FILE | `$RA_HOME/samples/enrichments/enrich-sample.q` | Enrichment definitions loaded by the RTE (`""` to disable) |
| SAMPLE_DATA | `$RA_HOME/samples/data` | Read by the CSV publishers via `getenv` |
| TPLOG_DIR, TPLOG_NAME | `$RA_HOME/app/tplogs`, `tpLog` | Tickerplant log directory and file prefix |
| HDB_DIR | `$RA_HOME/app/hdb` | Date-partitioned database root |
| PROCESS_LOG_DIR | `$RA_HOME/app/proclogs` | Per-process log files, `startup.log`, the topology record |
| LOG_LEVEL | `info` | `trace`, `debug`, `info`, `warn`, `error`, `fatal` |
| LOG_STDOUT, LOG_FILE | `0`, `1` | Keep console sinks beside the file; `LOG_FILE=0` is console-only |
| TICK_PORT, RDB_PORT, HDB_PORT, GW_PORT, FH_PORT, RTE_PORT | 5010, 5011, 5012, 5013, 5014, 5016 | Process ports (GW serves q-IPC and REST on one port) |
| FH_TIMER | 60000 | Feedhandler publish interval, ms |
| QUERY_TIMEOUT | 60 | `-T` per-query timeout on RDB and HDB, seconds |
| TP_RECONNECT_MS | 2000 | RDB and RTE reconnect cadence while the TP is unreachable: the housekeeping period is lowered to it on disconnect and restored on reconnect (floor 250) |
| RDB_EOD_PRIORITY, RDB_EOD_PRIORITY_<procName> | by role | End-of-day priority the RDB announces to the TP (lower wins; `leader` 0, `follower` 100, component roles null = never elected); only an electing TP extension (query-scaling) uses it. `-eodPriority n` on the q line beats both |
| RDB_EOD_ACK_TIMEOUT_MS | 300000 | Under a fencing TP (query-scaling): how long a held end of day waits for the leader's confirmation before the wait is reported (`rdb_eod_unconfirmed`); the rows are never dropped by it |
| GW_RECONNECT_MS | 5000 | GW reconnect cadence while a query tier has no live connection: the same scheme, so a restarted RDB/HDB is served again within seconds rather than on the 60 s tick (floor 250) |
| REALTIME_PERSIST | 1 | `0` = ephemeral: no tplog, no end-of-day save (with intraday-writedown attached: no tplog, but its WDB still flushes and merges) |
| RDB_START_WAIT_S | 30 | Launcher only, with `REALTIME_PERSIST=0`: seconds `startup.sh` waits for the RDB to subscribe to the TP before it starts the FH and the RTE (not exported; see Start) |
| PART_STAGE_MAX_AGE_HOURS | 24 | Age at which an abandoned partition build under `$HDB_DIR/stage$` is swept (`core/utils/part.q`) |
| TLS_MODE, TLS_HOST, SSL_* | 0 | TLS listener mode and peer addressing, see `core/utils/tls.q` |
| METRICS_ENABLED | 0 | `1` serves `/metrics`, `/health`, `/ready` on every process port |

#### The deployment catalog

`config/catalog.q` is required by every process and validated before it starts. It states, for
every table in `SCHEMA_DIR`, which query tiers may serve it, whether it is written as date
partitions, whether the RDB streams it, and (empty tier list) whether it is a staging table that
rides the tickerplant only:

```q
.catalog.tiers:`rdb`hdb;                      / a component appends its own tier (e.g. `idb)
.catalog.placement:(!) . flip (
    (`energyRaw;        `symbol$());          / staging: FH -> TP -> RTE -> energy
    (`energy;           `rdb`hdb);
    (`weather;          `rdb`hdb);
    (`weatherHeatIndex; `rdb`hdb));
.catalog.partitioned:`energy`weather`weatherHeatIndex;   / must include `hdb
.catalog.streaming:  `energy`weather`weatherHeatIndex;   / must include `rdb
```

The catalog also decides who writes each table. Every partitioned table has exactly one owning
writer role, resolved at start-up and logged (`Table ownership: energy=rdb (core), ...`). The
core's defaults are `rdb` for the persisted tables (`streaming inter partitioned`) and `batch`
for every other partitioned table. A component that brings a writer, or the catalog file
itself, overrides them:

```q
.catalog.claim[`wdb; `persisted; `$"intraday-writedown"];   / role; selector; who claims
```

A selector is `` `persisted ``, `` `rest `` (every partitioned table no other claim covers), a
key of `.catalog.roles` or a table name. Two roles claiming one table stops every process at
start-up with both names. `.catalog.owner[table]` and `.catalog.owned[role]` read the result.

A persisted table's owner must be a saver (`.catalog.validate` refuses it otherwise): `rdb`, a role
that claims `` `persisted ``, or a role named with `.catalog.addSaver[role]`. The core RDB clears a
persisted table at end of day only when its owner is a saver, so it trusts that role to hold the
day's rows from the stream. Only the WDB can be rebuilt from the TP log. A custom saver added with
`.catalog.addSaver` must therefore be able to rebuild its day from the TP log too, or its rows are
lost for good if it is down at end of day.

The RDB subscribes to `streaming` and saves the tables its role owns at end of day; the
HDB presents the `date` partition column on `partitioned` tables and never shows staging
tables; the GW accepts only catalog tiers. A catalog that disagrees with the schema files, uses
an unregistered tier, or marks a staging table as streaming stops the process with a message
naming the table. Generate a starting point from your schemas:

```bash
q core/utils/catalog-gen.q -schemaDir samples/schemas > config/catalog.q
```

### Start

```bash
$ ./core/scripts/startup.sh                     # shipped defaults
$ ./core/scripts/startup.sh -e .env -s 2        # your config, 2 secondary threads per process
$ ./core/scripts/startup.sh -e .env -c query-scaling -m 2   # attach components; -m sizes the ones that scale
$ ./core/scripts/startup.sh -e .env -c all -n   # dry run: validate, print the header, start nothing
Starting Tick Reference Architecture (core)...
  Config:           [/path/to/.env]
  Secondaries:      [2]
  Schema dir:       [/path/to/samples/schemas]
  Catalog:          [/path/to/config/catalog.q]

  Started TP           [5010]
  Started RDB          [5011]
  Started HDB          [5012]
  Started FH           [5014]
  Started RTE          [5016]
  Started GW           [5013]

Verifying processes...
  [OK]   TP
  ...
Stack started. Logs: app/proclogs/startup.log
```

"Started" only means the fork succeeded, so startup verifies every process twice (appear,
settle, re-check) and exits non-zero naming any that died during initialisation; the live
processes are left running and listed. Before anything is launched the script refuses (exit 1)
an `-m` that is not a positive integer, a `-c` name that is unknown, a template (`_*`), `deploy`
or part of a `requires` cycle, a component whose declared KDB-X modules are not installed
(`-c all` includes `gpu`, which needs `kx.cuvs` and `kx.gpu`; `RA_SKIP_MODULE_CHECK=1` skips
this one check), a stack of this checkout already running on the configured ports, and a port
held by another process. Components are attached with `-c name[,name]` (see
[ARCHITECTURE.md](../ARCHITECTURE.md)); `-m` is the scale handed to components that declare
they scale (an explicit `-m` always wins, otherwise 1), and `-n` runs every check and prints
`Would start: [...]` without starting. The attached set, scale and env file are recorded in
`$PROCESS_LOG_DIR/.topology` so `restart.sh`, `monitor.sh`, `shutdown.sh` and the component
scripts know the running stack; the next `startup.sh` never reads that record.

With `REALTIME_PERSIST=0` there is no TP log, so nothing replays what a subscriber missed while
it was starting. `startup.sh` therefore starts the publishers (FH, RTE) only once the RDB is
subscribed: after launching the RDB and the HDB it polls the TP until the RDB's connect
handshake has registered it (`ra_wait_subscribed RDB`, which runs `core/scripts/lib/wait-sub.q`
against `.u.RDB_CONNECTIONS`; the handshake registers and subscribes in one call), prints
`RDB is subscribed to the TP` and carries on. The launch order is the same as with a log; only
the moment the FH starts moves, by the time the RDB takes to connect (about a second). If the
RDB exits first, or has not subscribed within `RDB_START_WAIT_S` seconds (30), the script warns
and starts the rest anyway. With a TP log nothing is waited for: the RDB replays the gap. A
publisher started outside `startup.sh`, and the containers of the docker and Kubernetes
packaging (each starts on its own), are not ordered by this.

### Stop

```bash
$ ./core/scripts/shutdown.sh -e .env
Watchdog paused (created app/proclogs/.monitor-paused) — startup.sh will clear it.
Killing processes:
  TP           [118666]
  ...
```

Shutdown stops only q processes launched from this checkout by this user whose `-procName` and
configured port match, so another stack on the same host is never touched. Pass the same `-e`
file used at startup.

### Restart one process

```bash
./core/scripts/restart.sh GW -e .env
./core/scripts/restart.sh RDB -e .env
```

The process name and the options may come in any order (`restart.sh -e .env RDB` works), and a
relative `-e` is resolved against the directory you run the script from. The GW reconnects to a
restarted database on its own: when a tier's handle drops it lowers its timer to
`GW_RECONNECT_MS` (default 5000 ms) and restores the 60 s housekeeping period once every tier
answers again; `.kxgw.reconnect[]` forces a retry at once. A restarted RDB replays the
tickerplant log. After `restart.sh TP` the
RDB, RTE and FH reconnect on their own: the RDB and RTE lower their housekeeping timer to
`TP_RECONNECT_MS` (default 2000 ms) while the tickerplant is unreachable and restore it on
reconnect, so both are resubscribed within a few seconds, and the RDB replays the day's log.
The RTE does not replay, so raw rows the TP received while the RTE was disconnected are never
enriched (the raw tables in the TP log are complete); keep TP restarts to quiet periods.

### Watchdog

```bash
./core/scripts/monitor.sh -e .env          # relaunch anything dead (cron: */1 * * * *)
./core/scripts/monitor.sh status -e .env   # read-only report, exit 1 if anything is down
```

The watchdog takes its topology from the record startup wrote, holds a lock so overlapping
runs never double-launch, and honours the pause flag shutdown leaves behind.

### Other scripts

| Script | Purpose |
| --- | --- |
| `core/scripts/rotate-logs.sh -e .env [--keep-days N] [--tp-keep-days N] [--force]` | Delete old process and tickerplant logs (BSD and GNU `date`). A tplog past the cutoff is deleted only when `$HDB_DIR/closed$/<date>` says `complete=1`; the ones kept are listed with a warning, and `--force` deletes by date alone. On an HDB with no `closed$` directory the date alone decides |
| `source core/scripts/fh-timer.sh; start_fh_timer / stop_fh_timer` | Pause and resume publishing without restarting the FH |
| `core/scripts/makeCerts.sh` | Generate a CA, server and client certificate set for `TLS_MODE` |

## Data flow

### Feed

The FH loads every `.q` file in `FH_ANALYTIC_DIR` and, on each tick, runs every niladic
function in the `.fh.upsert` namespace under protected evaluation (one failing publisher never
stops the others). A publisher reads its source and publishes column-major rows:

```q
.fh.upsert.myFeed:{[] rows:...; neg[TP_H] (".u.upd"; `energyRaw; value flip rows)};
```

The shipped `publish-synthetic.q` publishes one `energyRaw` reading and one `weather`
observation per tick; `samples/data/fh-analytics-csv/` is a CSV-backed alternative. A lost TP
connection is re-dialled on the next tick.

### Enrichment: two conventions, one API

**Registered (additive).** Define a global function and register it against a source table.
The source is published final by the feed and persisted as is; the enrichment adds a derived
table beside it:

```q
addHeatIndex:{[data] .rte.pub[`weatherHeatIndex; select time, sym, dateTime, heatIndex:calcHeatIndex'[temp;humidity] from data]};
.rte.addEnrichment[`addHeatIndex; `weather];
.rte.addSubscription[`weather; `];
```

**Raw/final (transform in flight).** For every schema table `<X>Raw` whose sibling `<X>` exists,
the RTE subscribes to `<X>Raw`, applies `.rte.enrich.<X>` if defined (identity otherwise) and
publishes the rows to `<X>` in schema column order. No registration call; the catalog marks
`<X>Raw` as staging so the RDB never subscribes to or saves it:

```q
.rte.enrich.energy:{[data] update timeWindow:`time$900000*(`int$`time$time) div 900000 from data};
```

An enricher that returns `(::)` drops the batch. Both conventions are built on the same
registration API and both run in the shipped sample. Definitions live in `RTE_ENRICH_FILE`, or
are registered over IPC at runtime (`h (`.rte.addEnrichment; `myEnrich; `weather)`).

### End of day

At midnight (or on `.u.endofday[]`) the TP rotates its log and broadcasts `.u.end`. The leader
RDB (`MAIN_FLAG`) runs `.rdb.eod`: it saves the tables the catalog gives the role `rdb` as a
date partition under `HDB_DIR`, clears memory, and tells the HDB (and every HDB peer passed in
`-hdbPort` or added with `.rdb.addHdb`) to reload; every other RDB runs `.rdb.eodClear`. With
the core TP alone the RDB's own role decides the flag (the registry records what it asked
for); a TP extension that elects (query-scaling) sends `.u.endAs[date;isLeader]` instead, and
the RDB then holds the closing day until the leader confirms (see the component). When a
component's saver owns the persisted tables (intraday-writedown's WDB; `.u.eodOwner` is then
`` `saver ``), the role `rdb` owns nothing, the RDB runs as `-role query` and `.rdb.eod`
refuses.

The save never writes in place (`core/utils/part.q`):

1. The tables with rows are built aside under `<HDB_DIR>/stage$/<op>/<date>/`, enumerated,
   sorted and `` `p# `` on `sym` (the layout `.Q.dpft` gives).
2. `.part.end` commits them by rename and writes an `.owner` marker into each table. A new
   date is exposed in one rename, together with empty stubs of the other partitioned tables.
   A table of an existing date is replaced by two renames, except a directory a batch loader
   rewrote as a delegate, which is left alone and reported.
3. A table that is empty at end of day gets an empty stub, and only where no directory
   exists, so a partition written by another loader is never truncated.
4. `.rdb.fillPartitions[HDB_DIR]` gives every date partition an empty stub of each
   catalog-partitioned table it lacks (schema from the latest partition that holds the table;
   existing table directories are never touched), so `hdb` queries cannot fail with
   `No such file` once the HDB takes its table list from the latest date.
5. The closure record `<HDB_DIR>/closed$/<date>` is written last (`complete=1`, `by=rdb`,
   the row counts). It is what "this day is saved" means to `rotate-logs.sh` and to a batch
   loader acting as a delegate.
6. The live tables are emptied only after the commit, so a failed save keeps every row in
   memory. It is logged as `END OF DAY SAVE FAILED` and sets `.rdb.eodFailed` (metric
   `rdb_eod_failed`).

With `REALTIME_PERSIST=0` nothing is written. A segmented root (`par.txt`) keeps the in-place
`.Q.dpft` with a warning: no build aside, no markers, no closure record. On its first connect
a saving RDB also writes a `complete=1 reason=migration` record for every date an older stack
left in the HDB (`.part.migrate`, once per root). What an operator needs to know about
ownership, the markers, the closure record and the sym file is in
[OPERATIONS.md](../OPERATIONS.md#storage-who-writes-what-and-when-a-day-is-saved).

A day the RDB was down for at midnight is still not saved by the core alone: it gets no
closure record, so its TP log is kept by the rotation. The intraday-writedown component
rebuilds such a day from its log.

The day the TP is on is durable state, not the wall clock. On boot the TP takes its date from
the newest `<TPLOG_NAME><yyyy.mm.dd>` log in `TPLOG_DIR` when that log is dated today or later,
and from the calendar otherwise (`.u.bootDate` in `core/src/tick.q`). So a TP restarted after a
forced `.u.endofday[]` resumes the post-EOD day and its log instead of reopening the day the RDB
has already saved (which would make the RDB replay a day already on disk and drop the post-EOD
rows from memory); a first start, a restart the same day and a restart after midnight behave as
before (today's log, reopened or new). To put a TP back on the calendar date after a forced end
of day, stop it and move the later-dated log out of `TPLOG_DIR` first.

## Querying

### q-IPC

```q
gwh:hopen 5013
gwh ".kxgw.tiers[]"                                    / `rdb`hdb — components add tiers
gwh (`.kxgw.query; `rdb; "select from energy")
gwh (`.kxgw.query; `hdb; "select from energy where date=.z.d-1")
gwh (`.kxgw.query; `all; "select from energy")          / every tier: `rdb`hdb!(...)
gwh (`.kxgw.query; `all; `rdb`hdb!("select from energy"; "select from energy where date=.z.d-1"))
```

`all` fans out over every registered tier and returns a dictionary keyed by tier in
registration order, so a caller never needs to know how many tiers are attached. With a
`tier!query` dictionary each named tier runs its own query (keys must be registered tiers).
A tier with no live connection contributes `` `error`msg!("No available RDB";"") `` in its slot;
the other tiers still answer. Every error is returned as an `` `error`msg `` dictionary, never
thrown — an unknown target as `` `error`msg!("Unknown target: x; expected one of ...";"") ``, a
tier failure as `` `error`msg!("RDB query failed";"type") ``. The query-api component's
`.api.*` entry points follow the same contract: a validation failure comes back as
`` `error`msg!(text;"") ``, so a direct caller checks `` `error in key r `` whatever failed. The
one exception is a signal raised inside a `.kxgw.queryThen` continuation, which reaches the
client as that error text (see [CONTRIBUTING.md](../CONTRIBUTING.md)). See
[`samples/endpoints-examples.q`](../samples/endpoints-examples.q).

### REST

The GW serves the endpoints registered by the analytics in `ANALYTIC_DIR`. The samples expose
`/energy/{rdb,hdb,meta}` and `/weather/{rdb,hdb,meta}` (and `/…/idb`, which answers with an
error body until the intraday-writedown component is attached):

```bash
curl "localhost:5013/energy/rdb?s=BLOWER78_1"
curl "localhost:5013/energy/hdb?d=2026.05.06"
curl "localhost:5013/energy/meta"
```

A missing required parameter is HTTP 400; an unknown path is 404. Handlers call
`.restgw.query` (`.kxgw.query` whose error dictionary is signalled with a class tag, so kx.rest
answers with the class's status instead of a 200 carrying the dictionary) and register through
the `.endpoints` namespace — see
[`samples/analytics/energy-analytics.q`](../samples/analytics/energy-analytics.q) for the format.
Typed parameters are guarded with `.restgw.require[name;type;value]` (kx.rest casts an
unparseable literal to the typed null; the guard turns `?t1=garbage` or `?d=notadate` into a
400 instead of a 200 with rows). The mapping, shared with the query-scaling adapters through
[`core/utils/rest.q`](utils/rest.q), is one JSON body `{"code","text","details"}` with the tag
first in `details`:

| Class | HTTP | `text` | `details` tag | Examples |
| --- | --- | --- | --- | --- |
| validation | 400 | `bad_request` | `BAD_REQUEST:` | unknown target or tier, unknown table or column, malformed typed parameter, table not placed on the target |
| unavailable | 503 | `service_unavailable` | `UNAVAIL:` | `No available HDB`, router or gateway not connected, no workers |
| busy | 503 | `busy` | `BUSY:` | query-scaling queue full |
| timeout | 504 | `gateway_timeout` | `TIMEOUT:` | request or database timeout |
| query failed | 500 | `query_failed` | `QUERY:` | `HDB query failed: nosuchtable` |
| cancelled | 500 | `cancelled` | `CANCEL:` | client disconnected mid-request |

An `all` result where every tier failed is signalled with the common class (500 when the
classes differ); one where only some tiers failed is a 200 with the error dictionary in the
failed tier's slot. A handler may also signal `"BAD_REQUEST: ..."` itself.

## Extension points

Components attach only through these; none of them requires editing a core file.

| Process | Hook | Purpose |
| --- | --- | --- |
| all | `-ext f [f…]` / `RA_EXT_<PROCNAME>` | Extension files loaded at the process's extension point (after its definitions, before its first connect/boot and before its timer) |
| all | `-extAll f` / `RA_EXT_ALL` | Early extensions loaded in every process right after the catalog, before validation (for `.catalog.addTier`, validators, `.catalog.claim`) |
| all | `.timer.funcs[`name]` | Timer functions, each protected |
| all | `.hooks.pc[`name]:{[h] …}` | Named `.z.pc` chain |
| all | `.metrics.collectors[`name]` | Prometheus collectors |
| all | `.sub.add[name;opts]`, `.sub.extend[name;table;syms]`, `.sub.remove[name]`, `.sub.status[]`, `.sub.h[name]`, `.sub.connect[name]` / `.sub.reconnect[name]` (`core/utils/sub.q`, core 1.4.0) | The shared TP subscriber: connect with retries, `.u.sub` semantics, replay of the day's TP log without gap or duplicate (`replay` `log` default, `none`, `custom`; skipped with a reason on a `-noPersist` TP or an unreachable log), one reconnect timer entry at the `TP_RECONNECT_MS` cadence, the root `upd` routed by subscription, `.u.end` chained to `onEnd`, the `sub_*` metrics. The RTE runs on it; the RDB roles do not yet |
| TP | `.u.hooks.sub`, `.u.broadcast[fn;args;handles]`, `.u.RDB_CONNECTIONS` / `.u.regRDB[pn;spec]` / `.u.rdbReady[pn]` / `.u.eodAck[pn;date;ok]`, `.u.eodOwner` and `.u.subInfo[pn;spec]` (core 1.5: who owns the end-of-day save, `` `rdb `` by default or `` `saver `` when a component's saver process does; and a function a TP extension may define, whose result every RDB's connect handshake returns as `.rdb.tpInfo`) | Post-subscription hooks, generic relay, the RDB registry (role, end-of-day priority, readiness, leader flag; `spec` is the legacy boolean or a `role`priority(`leader) dictionary), the readiness mark an RDB sends after its replay, and the leader's end-of-day confirmation (a no-op on the core TP). A TP extension wraps `.u.regRDB` / `.u.rdbReady` to elect and replaces `.u.end` / `.u.eodAck` to fence end of day (query-scaling's does); the RDB adopts the flag the TP records. Every RDB also announces its HDB reload list with `.u.rdbHdbs[pn;hosts;ports]` when a TP extension defines it |
| RDB | `-role`, `-eodPriority` / `.rdb.eodPriority`, `.rdb.eod`, `.rdb.eodClear`, `.rdb.eodPast`, `.rdb.hooks.eod`, `.rdb.hooks.afterReplay`, `.rdb.addHdb` (any role), `.rdb.fillPartitions[root]`, `.rdb.eodFailed`, `.rdb.replayOk`, `.rdb.tpDate`, `.rdb.held` / `.rdb.eodConfirmed[date]`, `.u.endAs[date;isLeader]`; core 1.5: the role `query` (a query-only RDB under a standalone saver: never saves, never elected), `.rdb.tpInfo`, and `.u.rep` and `.rdb.eodHold` as functions an extension may wrap | Role flag and the end-of-day priority it announces (null = never elected); the LEADER's end-of-day action (replaceable; called only when this RDB owns the save), the follower action, the save of a day that closed before this RDB connected (default refuses); hooks; runtime HDB peers (announced to the TP); partition fill for a replacement EOD (call it after writing and before the reload signals; core 1.2.0); the date of the last failed save (null when none); whether the current connection's replay succeeded; the TP's day; the days held for a fencing TP and their release; the fenced entry point (core 1.3.0) |
| HDB | `.hdb.reload` / `.hdb.refresh`, `.hdb.hooks.afterLoad`, `.hdb.capabilities`, `.hdb.indexList`, `.hdb.tmo.disarm/restore` | Reload hooks, capability flags, index advertisement, long-operation timeout handling |
| GW | `.kxgw.addTier`, `.kxgw.addTarget` (GW-local target), `.kxgw.addRoutedTarget` (routed target), `.kxgw.dispatch`, `.kxgw.queryThen[target;query;cb]` / `.kxgw.dispatchThen`, `.kxgw.deferred` / `.kxgw.isDeferred`, `.kxgw.addEntryPoint[name]` / `.kxgw.entryPoints`, `.kxgw.targets`, `-noRest` | Tiers; extra targets whose handler runs in the GW under every dispatch strategy (local) or is sent to a dispatch-replacing component's workers (routed: the handler is then only the synchronous fallback and the workers need an executor); replaceable dispatch strategy; the continuation form of a query (core 1.2.0: `cb[result]` is the reply, chains allowed, synchronous in the core and suspended under query-scaling) with its replaceable strategy and the marker a deferring strategy returns; the registry of functions whose return value is the `.kxgw.query` result they end in (only a direct call of one of these is suspended by a deferring strategy); REST off-switch |
| catalog | `.catalog.addTier`, `.catalog.roles`, `.catalog.validators`, `.catalog.claim[role;selector;by]` / `.catalog.owner` / `.catalog.owned` (core 1.5) | Tier and role registration, component rules, the owning writer role of each partitioned table |
| writers | `core/utils/part.q` (core 1.5): `.part.setRole`, `.part.check`, `.part.begin` / `.part.touch` / `.part.end` / `.part.abort` / `.part.write`, `.part.stub` / `.part.fill` / `.part.sweep`, `.part.close` / `.part.closure` / `.part.closed` / `.part.complete` / `.part.closedDates`, `.part.isOpen`, `.part.owner` / `.part.isStub`, `.part.ensureSym`, `.part.migrate` | The one write path to an HDB root for the RDB and every component writer: the role and the ownership check, build aside and commit by rename, stubs, the closure record, the sym file, the one-off migration. Loaded in every process by `main.q` |
| scripts | `comp_<name>_*` functions in `components/<name>/scripts/hooks.sh` | Launch variables (`env`), processes started before the core (`pre_core`), a subscriber started right after the TP and before every other core process (`post_tp`, `startup.sh` only: for a subscriber that must be registered before any publisher starts, such as the WDB when there is no TP log; restart and docker start through `start_one`; a component that starts an RDB of its own there waits for it with the library's `ra_wait_subscribed NAME [secs] [pid]`, as `startup.sh` does for the core RDB when there is no TP log), extra args (`core_args`), per-process environment (`core_env`), own processes, restart, verify, stop |

## Logging

Every process logs through `kx.log` to `PROCESS_LOG_DIR/<procName>_<datetime>.log`, rolled
daily; `startup.log` collects stdout/stderr from launches. The log file is opened before the
console sinks are dropped, so a failed open or rollover never leaves a process silent. Set
`LOG_STDOUT=1` to keep console output beside the file (container log collectors) or
`LOG_FILE=0` for console only. `LOG_LEVEL` applies to all processes; `-logLevel` on one launch
line overrides it for that process.

## Metrics

With `METRICS_ENABLED=1` every process serves Prometheus text at `/metrics`, liveness at
`/health` and readiness at `/ready` on its existing port (no sidecar). Names carry the prefix
`kdbx_tick_` and a `proc` label; each process adds its own collectors (TP message counts and
subscribers, RDB row counts and leader flag, HDB partitions and capabilities, GW tiers and
live connections, FH and RTE connectivity).

## Testing

```bash
python3 core/tests/run_e2e.py            # disposable stack on free ports through the lifecycle scripts
```

The harness creates a temporary data directory and env file, checks the fail-loud
configuration paths (missing catalog, catalog/schema disagreement, unregistered tier, missing
extension), starts the stack with `startup.sh`, runs `core/tests/e2e-test.q` (which runs
`api-test.q` and `rest-test.q`), then checks `shutdown.sh` scoping, the watchdog pause flag and
`monitor.sh status`. Results land in `core/tests/e2e-results/`. The q suites can also be run
against a live stack:

```bash
q core/tests/e2e-test.q -gwPort 5013 -tpPort 5010 -fhPort 5014 -rtePort 5016 -procName e2e [-envFile /abs/.env]
q core/tests/api-test.q -gwPort 5013 -procName api-test
q core/tests/rest-test.q -gwPort 5013 -procName rest-test
```

**The e2e advances the tickerplant date and rotates its log — use a disposable stack, never
one holding data you need.**

```bash
python3 -m unittest discover -s tests -p 'test_launcher.py'     # the lifecycle scripts without q (~10 s)
```

`tests/test_launcher.py` exercises `lib/launch.sh` and the scripts in a throwaway tree with
faked `pgrep`/`ps`/`q`: `requires` cycle detection, `-c deploy` / `-c _*` refusal, `-m`
validation and the scale rule (`-m` or the default, never the previous run's `.topology`),
relative `-e` resolved against the caller's directory, the already-running and port-in-use
refusals, options in any position, `-c all,<name>`, `shutdown.sh` creating no
directories, and the start order without a TP log (the WDB registered, then the RDB subscribed,
before the FH and the RTE; `lib/wait-sub.q` is also run against a real q standing in for the TP). `startup.sh -n` (dry run) is what most of those tests drive: it resolves,
composes and validates everything, prints the header and the process list, and starts nothing.
The same rules against real stacks: `python3 components/query-scaling/tests/run_lifecycle_e2e.py`.

## Appendix

### Directory tree

```
core/
├── README.md
├── scripts/
│   ├── lib/launch.sh          shared library (env composition, component hooks, launch, discovery)
│   ├── lib/wait-sub.q         readiness probe: is this RDB registered and subscribed on the TP (ra_wait_subscribed)
│   ├── startup.sh  shutdown.sh  restart.sh  monitor.sh  rotate-logs.sh  fh-timer.sh  makeCerts.sh
├── src/
│   ├── tick.q  u.q  rdb.q  hdb.q  fh.q  rte.q  gw.q  client.q
├── tests/
│   ├── api-test.q  rest-test.q  e2e-test.q  run_e2e.py
│   ├── fixtures/gw-local-target.q  gw-local-target-test.q   (GW target routing, run by components/query-scaling/tests/run_routing_e2e.py)
└── utils/
    ├── main.q  catalog.q  catalog-gen.q  hooks.q  logging.q  metrics.q  part.q  rest.q  sub.q  timer.q  tls.q
```

### Runtime tree

```
app/
├── hdb/
│   ├── 2026.05.06/
│   │   ├── energy/           sym time timeWindow consumption
│   │   ├── weather/          sym time dateTime temp humidity precipitation windSpeed
│   │   └── weatherHeatIndex/ sym time dateTime heatIndex   (each table also holds .d and an .owner or .stub marker)
│   ├── closed$/2026.05.06    the day's closure record (text)
│   ├── stage$/               builds in progress; skipped by an HDB load
│   └── sym                   created by the launcher before any process starts
├── proclogs/
│   ├── GW_<datetime>.log  RDB_<datetime>.log  ...  startup.log  .topology
└── tplogs/
    └── tpLog<date>
```

### Sample data

The structured samples are energy-consumption and weather CSVs; the unstructured sample is the
DUKES energy statistics PDF (used by the dual-mode component).

- https://www.kaggle.com/datasets/vitthalmadane/energy-consumption-time-series-dataset/data?select=KwhConsumptionBlower78_1.csv
- https://www.kaggle.com/datasets/prasad22/weather-data
- https://www.gov.uk/government/statistics/energy-chapter-1-digest-of-united-kingdom-energy-statistics-dukes
