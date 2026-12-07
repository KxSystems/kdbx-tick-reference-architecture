# Implementation guide

How Tick-X is built: which file owns which behaviour, how a stack is assembled from the core
and its components, what state each component is in, what the tests cover, and what is not
built. It describes the tree as it stands at core 1.5.0.

Read [ARCHITECTURE.md](ARCHITECTURE.md) first for the design and its reasons, and
[OPERATIONS.md](OPERATIONS.md) to run the system. [CONTRIBUTING.md](CONTRIBUTING.md) is the
guide to adding a component. This file is the map between those documents and the code.

| If you want to know | Go to |
| --- | --- |
| what is in the repository | [1. Repository map](#1-repository-map) |
| how `startup.sh -c ...` turns into running processes | [2. How a stack is assembled](#2-how-a-stack-is-assembled) |
| what each core process and utility does | [3. The core](#3-the-core) |
| where a behaviour that spans processes lives (ownership, saves, dispatch, end of day) | [4. Mechanisms that span processes](#4-mechanisms-that-span-processes) |
| what each component is made of and its status | [5. Components](#5-components) |
| what is tested and how | [6. Verification](#6-verification) |
| what the system cannot do, and what is not built | [8. Known limitations](#8-known-limitations), [9. Not built](#9-not-built) |

## 1. Repository map

| Path | What it holds |
| --- | --- |
| `core/` | the tick stack every deployment runs: six q processes (`src/`), the shared utilities every process loads (`utils/`), the lifecycle scripts (`scripts/`), the core e2e suites (`tests/`), `VERSION` |
| `components/` | one directory per pluggable component, plus `_template/` (the skeleton to copy) and `deploy/` (packaging, not attachable). `components/README.md` is the catalogue |
| `config/catalog.q` | the deployment catalog of the shipped samples; the default `CATALOG_FILE` |
| `samples/` | sample schemas, feed publishers, enrichments, REST analytics, sample data and `env/core.env`, the core's configuration fragment |
| `tests/` | contract tests (`test_*.py`), the q unit layer (`unit/`), the oracle (`oracle/`), the CI wrappers (`ci/`), drivers for a long-running stack (`live/`) |
| `arch/` | architecture diagrams and the composer that generates them from the core base and each component's fragment |
| `scripts/` | the documentation site helpers (`gen-docs-symlinks.sh`, `mkdocs_hooks.py`) |
| top level | `README.md`, `ARCHITECTURE.md`, `OPERATIONS.md`, `CONTRIBUTING.md`, this file, `AGENT.md`, `CLAUDE.md`, `mkdocs.yml`, `requirements-docs.txt`, `.gitlab-ci.yml` |

Runtime state (`app/`), the generated documentation (`docs/`, `site/`, `public/`) and test
output are not part of the repository.

Every component has the same shape as the core:

```
components/<name>/
  component.q        manifest: pure data, one .comp.* definition per line
  component.env      configuration fragment: export X="${X:-default}" lines
  README.md          value, what it adds, how it attaches, composed with, trade-offs, testing
  src/               q: extension files for core processes, and the component's own processes
  scripts/hooks.sh   lifecycle hooks the launcher calls; operator scripts
  utils/             q shared with other components (optional)
  tests/             e2e-test.q + run_e2e.py, and unit/ suites
  arch/fragment.drawio   the component's part of the diagram
```

## 2. How a stack is assembled

`core/scripts/startup.sh -e <env> -c <components> -m <scale>` is a thin driver over
`core/scripts/lib/launch.sh`. Nothing else decides what runs.

### 2.1 Resolution and checks

| Step | Function (`core/scripts/lib/launch.sh`) | What it does |
| --- | --- | --- |
| locate the tree | `ra_init` | sets `RA_HOME` and `RA_CORE` from the script's own location (physical paths), `cd`s to `RA_HOME`, keeps the caller's directory for relative `-e` paths |
| resolve `-c` | `ra_resolve_components`, `ra_add_component` | expands `all`, adds each component's `.comp.requires` first (dependency order), refuses templates (`_*`), `deploy`, unknown names and `requires` cycles |
| check the contract | `ra_check_component_contract` | the major of `.comp.core` must equal the major of `core/VERSION`; every `.comp.modules` entry must be a `kx.*` module that is installed (`RA_SKIP_MODULE_CHECK=1` skips the module check) |
| compose the environment | `ra_env_compose` | sources the `-e` file, then `samples/env/core.env`, then each attached `component.env`. Every fragment line is `${X:-default}`, so the operator's file wins and fragments only fill gaps |
| load the hooks | `ra_source_hooks`, `ra_call` | sources each `components/<name>/scripts/hooks.sh` and calls `comp_<name>_<hook>` when it is defined (dashes become underscores) |
| refuse a clash | `ra_alive_processes`, `ra_port_in_use` | a process of this stack already running, or a stack port held by another process, stops the start |
| prepare disk | `ra_ensure_dirs`, `ra_ensure_sym` | creates the log, TP-log and HDB directories and the HDB `sym` file (atomically, by hard link) |
| record | `ra_record_topology` | writes components, scale, secondaries and env file to `$PROCESS_LOG_DIR/.topology`; `restart.sh`, `monitor.sh`, `shutdown.sh` and `scale.sh` read it back with `ra_read_topology` |

The manifest is read as text (`ra_manifest_field`, a `sed` over `component.q`), never loaded
into q by the launcher, which is why a manifest is one definition per line.

### 2.2 Launch order

```
comp_*_env        each component adjusts launch variables and registers extension files
comp_*_pre_core   processes the core needs first             (IDB, QR)
TP
comp_*_post_tp    a subscriber that must precede every publisher (the WDB when there is no TP log)
RDB, HDB
  [REALTIME_PERSIST=0: wait for the RDB to subscribe, core/scripts/lib/wait-sub.q]
FH, RTE, GW
comp_*_start      the component's own processes               (WDB, workers, REST adapters, INGEST, MCP)
verify            two passes: appear, settle 2 s, re-check
comp_*_verify     readiness waits                             (workers registered, vector-capable HDB, /health)
```

`core_args` builds each core process's command line; `launch_q` appends `-s`, the TLS flag,
every component's `comp_*_core_args <PROC>` output, the per-process environment from
`comp_*_core_env <PROC>` and `-procName`. A process is identified everywhere by its
`-procName`, its port and the checkout path: `ra_proc_pids` matches all three, so a stack never
touches another stack's processes.

The readiness wait before the feed is `ra_wait_subscribed`, which runs
`core/scripts/lib/wait-sub.q`: a standalone q probe that polls the TP's RDB registry
(`.u.RDB_CONNECTIONS`) every 100 ms for a live row under the process name. The RDB's connect
handshake registers and subscribes in one synchronous call on the TP, so a live row means
every later message reaches that RDB.

### 2.3 How a component reaches into a core process

A component never edits a core file. It attaches in three ways, all set up by its `env` hook:

1. **Extension files.** `ra_add_ext <PROC> <file>` appends to `RA_EXT_<PROC>`; `ra_add_ext ALL`
   appends to `RA_EXT_ALL`. `core/utils/main.q` loads the `ALL` files in every process right
   after the catalog and before it is validated (`.ra.loadExtensions`); each process loads its
   own files when it calls `.ra.extend[]` at its extension point, which is always after its
   definitions and before its first connect and its timer. A missing extension file is fatal.
2. **Launch variables.** `RDB_ROLE`, `RDB_HDB_PORTS`, `GW_RDB_PORT`, `GW_HDB_PORT`,
   `GW_NO_REST`, and extra arguments through `comp_*_core_args`.
3. **Named hooks inside q.** `.hooks.pc` (the `.z.pc` chain), `.timer.funcs` (the `.z.ts`
   chain), `.u.hooks.sub`, `.rdb.hooks.eod`, `.rdb.hooks.afterReplay`, `.hdb.hooks.afterLoad`,
   `.hdb.capabilities`, `.kxgw.addTier`, `.kxgw.addTarget`, `.kxgw.addRoutedTarget`,
   `.kxgw.addEntryPoint`, `.catalog.claim`, `.catalog.validators`, `.metrics.collectors`.
   Some behaviours are replaced by reassigning a documented name: `.kxgw.dispatch`,
   `.rdb.eod`, `.u.end`, `.u.regRDB`.

## 3. The core

### 3.1 Bootstrap: `core/utils/main.q`

Every q process, core or component, starts by loading `main.q`. The order is fixed:

1. `CLI_ARGS`, `.ra.home`, `.ra.core`, `.ra.path`, `.ra.procName`
2. `timer.q`: one `.z.ts` running every function in `.timer.funcs` under protected evaluation
3. `hooks.q`: `.z.pc` running every function in `.hooks.pc`
4. `logging.q`: `kx.log` with one file per process under `PROCESS_LOG_DIR`, rolled daily
5. the log level (`LOG_LEVEL`, or `-logLevel`)
6. `tls.q`: `.tls.dial`, through which every `hopen` goes
7. `metrics.q`: `/metrics`, `/health`, `/ready` on the process port when `METRICS_ENABLED=1`
8. `sub.q`: the shared tickerplant subscriber, inert until `.sub.add` is called
9. `catalog.q`: loads `CATALOG_FILE`
10. `part.q`: the partition primitives, inert until a writer calls them
11. the early extensions (`RA_EXT_ALL`, `-extAll`)
12. `.catalog.validate[]`, fatal on any inconsistency

`.ra.fatal` (log, then `exit 1`) is the one way a process dies on purpose. `.main.loadDir`
loads every `.q` file of a directory, or of a colon-separated list of directories, and is fatal
on an unset, missing or empty one.

### 3.2 Processes

| Process | File | Owns | Extension points |
| --- | --- | --- | --- |
| TP | `core/src/tick.q`, `core/src/u.q` | the schemas it publishes, the TP log (`<TPLOG_NAME><date>` under `TPLOG_DIR`), the subscription map `.u.w`, the day (`.u.d`, the local date) and its roll, the RDB registry `.u.RDB_CONNECTIONS` | `.u.hooks.sub`, `.u.broadcast`, `.u.eodOwner`, and the reassignable `.u.end`, `.u.regRDB`, `.u.rdbReady`, `.u.eodAck` |
| RDB | `core/src/rdb.q` | the day's streaming tables in memory, the replay of the TP log on connect, the end-of-day save for the tables the role `rdb` owns | `-role`, `.rdb.eod`, `.rdb.eodClear`, `.rdb.hooks.eod`, `.rdb.hooks.afterReplay`, `.rdb.eodPriority`, `.rdb.tpInfo`, a wrappable `.u.rep` |
| HDB | `core/src/hdb.q` | the mounted partitioned database, `.hdb.reload[]` (full) and `.hdb.refresh[]` (incremental), the `-T` disarm and restore for long maintenance calls | `.hdb.hooks.afterLoad`, `.hdb.capabilities`, `.hdb.indexList` |
| FH | `core/src/fh.q` | the publish timer; runs every `.fh.upsert.*` function loaded from `FH_ANALYTIC_DIR` | new publishers are files, not code changes |
| RTE | `core/src/rte.q` | enrichment: registered enrichments (`.rte.addEnrichment`, `.rte.addSubscription`, `.rte.pub`) and the raw/final convention (`.rte.autoPairRaw`: `<X>Raw` in, `.rte.enrich.<X>` applied, `<X>` out) | the enrichment file (`RTE_ENRICH_FILE`), registration over IPC |
| GW | `core/src/gw.q` | the tier registry, `.kxgw.query`, the `all` fan-out, the reconnect cadence, the in-process REST listener | `.kxgw.addTier`, `.kxgw.addTarget`, `.kxgw.addRoutedTarget`, `.kxgw.addEntryPoint`, `.kxgw.queryThen`, and the reassignable `.kxgw.dispatch` and `.kxgw.dispatchThen` |

`core/src/client.q` is an interactive q client that opens a handle to each process. Each process registers its own metrics at the foot
of its file (`.metrics.collectors`).

Points that matter when reading the code:

- **The TP's date is durable state.** `.u.bootDate` takes the date from the newest TP log when
  that log is dated today or later, so a TP restarted after a forced `.u.endofday[]` does not
  reopen a day that is already saved.
- **One clock.** The TP's day is the local date (`.z.D`) and it rolls at local midnight. The
  sample feeds stamp local time. Nothing in the write path uses UTC `.z.d` or `.z.p` for a day
  boundary.
- **RDB roles.** `leader` (asks to own the save, priority 0), `follower` (priority 100, clears
  or holds at end of day), `query` (never saves, never elected). The role is `-role`, default
  `leader`; a component sets `RDB_ROLE`.
- **Staging tables.** A table with an empty placement in the catalog rides the TP only: the RTE
  consumes it, the RDB does not subscribe to it, the HDB drops its schema, nothing saves it.

### 3.3 Shared utilities

| File | Behaviour it owns |
| --- | --- |
| `core/utils/main.q` | bootstrap order, paths, extension loading, `.ra.fatal`, `.main.loadDir` |
| `core/utils/catalog.q` | the deployment catalog: placement, partitioned and streaming lists, tiers, roles, validators, table ownership (`.catalog.claim`, `.catalog.owner`, `.catalog.owned`), savers (`.catalog.addSaver`), `.catalog.allowed` |
| `core/utils/catalog-gen.q` | prints a starting catalog for a schema directory (standalone, does not load `main.q`) |
| `core/utils/part.q` | every write to an HDB root: stubs, build-aside commits, the ownership check, closure records, the sym file, the writer lease, the sweep of abandoned builds, the adoption of a root without closure records |
| `core/utils/sub.q` | the shared TP subscriber: connect with backoff, subscribe, replay, reconnect, end of day, `.sub.status[]` |
| `core/utils/rest.q` | REST error classes and HTTP statuses for both REST servers, typed-parameter guards |
| `core/utils/metrics.q` | Prometheus exposition and health routes on the existing port |
| `core/utils/hooks.q`, `timer.q` | the `.z.pc` and `.z.ts` chains |
| `core/utils/logging.q`, `tls.q` | log sinks and rollover; peer addressing and TLS |

### 3.4 Lifecycle scripts

| Script | Role |
| --- | --- |
| `core/scripts/startup.sh` | resolve, check, start, verify; `-n` is a dry run |
| `core/scripts/shutdown.sh` | stop this stack's processes and the components' non-q processes; leave the watchdog pause flag |
| `core/scripts/restart.sh` | kill and relaunch one process, core or component (`comp_*_owns`, `comp_*_restart`) |
| `core/scripts/monitor.sh` | watchdog for cron or by hand: relaunch what is dead; `status` is read-only |
| `core/scripts/rotate-logs.sh` | delete old process logs, and TP logs whose day has a complete closure record |
| `core/scripts/fh-timer.sh` | start or stop the FH publish timer without restarting it |
| `core/scripts/makeCerts.sh` | generate certificates for `TLS_MODE` 1 or 2 |
| `core/scripts/lib/launch.sh`, `lib/wait-sub.q` | the library every script sources; the subscription probe |

## 4. Mechanisms that span processes

### 4.1 The deployment catalog and table ownership

`core/utils/catalog.q` loads `CATALOG_FILE` in every process. The file defines
`.catalog.placement` (table to the tiers that may serve it), `.catalog.partitioned` and
`.catalog.streaming`. `.catalog.validate[]` checks them against each other, and every process
that loads `SCHEMA_DIR` checks that the catalog names exactly the tables the schemas define
(`.catalog.checkSchemas`).

Ownership is resolved in the same pass. Every partitioned table gets exactly one owning writer
role in `.catalog.owners`:

- the core's defaults: the persisted tables (streaming and partitioned) belong to `rdb`, every
  other partitioned table to `batch`;
- a component overrides a default with `.catalog.claim[role;selector;by]` from an early
  extension. The selector is `` `persisted ``, `` `rest ``, a key of `.catalog.roles`, or a
  table name;
- two different roles claiming one table is fatal in every process;
- a persisted table whose owner is not a saver (a role that receives the stream and writes the
  day down) is fatal too: its rows would be dropped at every end of day.

The shipped claims: `wdb` claims `persisted` (`components/intraday-writedown/src/catalog-ext.q`),
`ingest` claims the `content` and `vectors` role tables
(`components/doc-ingest/src/catalog-ext.q`). Each manifest declares the same in `.comp.writers`
and `.comp.owns`, and `tests/unit/manifests-test.q` checks the declaration against the claim.

### 4.2 Writing the HDB: `core/utils/part.q`

Every writer (the core RDB, the WDB, the batch loader, the embedding loader, the ingest
listener) writes through this file, directly or through
`components/batch-ingest/utils/hdbwrite.q`. A process states its role once with
`.part.setRole`.

| Concern | Functions | Rule |
| --- | --- | --- |
| may this process write this table for this date | `.part.check`, `.part.isOpen` | the owner may; the `batch` role may write a table it does not own only for a closed date, as a delegate; anything else signals `ownership: ...`. A date is open when it is today or later, or it has a TP log or intraday staging and no closure record |
| commit | `.part.begin`, `.part.end`, `.part.write` | the tables of a date are built under `<root>/stage$/<op>/` and renamed into place; each committed table gets an `.owner` marker; a directory another role wrote is never replaced |
| every partition carries every table | `.part.stub`, `.part.fill`, `.part.scan` | an empty table is built aside and renamed in only where nothing exists, with a `.stub` marker. Nothing uses `.Q.chk` |
| this day is saved | `.part.close`, `.part.closure`, `.part.closed`, `.part.complete` | `<root>/closed$/<date>` is written last. `complete=1` is never replaced; `complete=0` (a partial day, with a `reason`) may be |
| one writer of a kind per root | `.part.lease.take`, `.refresh`, `.held`, `.read`, `.probe`, `.part.guard` | a lease is one file per generation under `<root>/lease$/`, created with a hard link so exactly one taker wins; the holder checks it before every step that changes a live path |
| the sym file | `.part.ensureSym` (and `ra_ensure_sym` in the launcher) | created once, atomically, before any writer enumerates against it |
| abandoned builds | `.part.sweep`, `.part.touch`, `.part.abort` | removed when their process is gone from this host, or by age; a build that holds the only copy of a table (`.keep`) is never removed |
| a root with data and no closure records | `.part.migrate` | the saver closes every earlier date as `complete=1 reason=migration` once, then writes `closed$/.migrated` |

The directory names `stage$`, `closed$` and `lease$` end in `$` because q's `\l` skips such
entries; `tests/unit/part-test.q` asserts that rule so a q build that differs fails loudly.
`tests/unit/part-race-test.q` reproduces the lost-write race that in-place stubs cause, which
is the reason for building aside.

Two writes are still in place, by design or as a known gap: an owner's append to its own
existing table (`.hdbw.append`, used by the ingest listener for a day's later batches), and the
embedding loader's rewrite of the nested `content/vectorID` column
(`components/dual-mode/src/enrich-load.q`, a known corruption window, see
[8. Known limitations](#8-known-limitations)). A segmented root (`par.txt`) is saved by the
core RDB in place with `.Q.dpft`.

### 4.3 The gateway: tiers, targets, dispatch

`core/src/gw.q` keeps a tier registry (`.kxgw.TIERS`). The core registers `rdb` and `hdb`; a
component adds a tier with `.kxgw.addTier` (intraday-writedown adds `idb`). `.kxgw.query[target;query]`
accepts a tier, `` `all `` (every registered tier, the result keyed by tier), or a target a
component registered:

| Kind | Registered with | Runs |
| --- | --- | --- |
| tier | `.kxgw.addTier` | on that tier's process |
| GW-local target | `.kxgw.addTarget[target;handler]` | in the GW, under every dispatch strategy |
| routed target | `.kxgw.addRoutedTarget[target;handler]` | in the GW under the core's synchronous dispatch; on a worker when a component replaces the dispatch (the worker needs `.qp.handlers[target]`) |

The dispatch strategy is `.kxgw.dispatch`. The core's is synchronous per tier. query-scaling
replaces it with a deferred-sync path through the router
(`components/query-scaling/src/gw-ext.q`): the client's response is suspended with `-30!`, the
request goes to the QR, a worker executes it and the worker's `.kxgw.callback` resumes the
client. `.kxgw.queryThen[target;query;cb]` is the continuation form for a handler that composes
on a tier result. A deferring gateway suspends a client's message only when it is a direct call
of a function declared with `.kxgw.addEntryPoint` (the `.api.*` functions are).

**Errors.** The gateway never signals to a client: a failure is the dictionary
`` `error`msg!(text;detail) ``, as the whole result or in a tier's slot of an `all` result. The
`.api.*` entry points follow the same contract through one boundary, `.api.i.guard`
(`components/query-api/src/api.q`). Over REST, `core/utils/rest.q` classifies the text
(`.restgw.classify`) and sets the HTTP status, for the core GW's listener and for
query-scaling's adapters alike.

### 4.4 Subscribing to the tickerplant

`core/utils/sub.q` is the shared subscriber: `.sub.add[name;options]` gives a process connect
with backoff, subscribe, replay of the day's TP log captured in the same synchronous call as
the subscribe (no gap, no duplicate), reconnect at `TP_RECONNECT_MS`, an `onEnd` at end of day
and `.sub.status[]`. Replay modes are `` `log ``, `` `none `` and `` `custom ``.

| Subscriber | Uses `sub.q` | Replay |
| --- | --- | --- |
| RTE (`core/src/rte.q`) | yes | `none`: it republishes what it enriches |
| a component's own stateful process (`components/_template/src/subscriber.q` is the commented example; `core/tests/fixtures/sub-fixture.q` the tested one) | yes | `log` |
| core RDB, in every role (`core/src/rdb.q`) | no: its own connect, handshake and `.u.rep` | the day's log |
| WDB (`components/intraday-writedown/src/wdb.q`) | no: its own connection, claim and registration | the day's log from its watermark |

The RDB roles are not migrated onto the helper; see [9. Not built](#9-not-built).

### 4.5 End of day: three modes

Which process saves the day is decided by what is attached. `.u.eodOwner` on the TP names the
mode.

| Mode | Attached | TP side | Who saves | Others |
| --- | --- | --- | --- | --- |
| plain | core only | `core/src/u.q`: `.u.end[date]` to every subscriber | the RDB with the leader flag (`.rdb.eod`) | clear |
| fenced election | query-scaling | `components/query-scaling/src/tp-ext.q`: elects a leader by (priority, name, handle) among the RDBs that have replayed, sends `.u.endAs[date;isLeader]`, relays `.u.eodConfirmed` after the leader's `.u.eodAck` | the elected RDB; the next one from its held rows if the leader fails or dies | hold the day in memory (`.rdb.held`) until confirmed |
| saver | intraday-writedown (with or without query-scaling) | `components/intraday-writedown/src/tp-ext.q`: `.u.eodOwner` is `` `saver ``; keeps the saver registry, relays cuts and the acknowledgement | the WDB, a standalone process | every RDB is a query RDB: it holds its un-flushed tail, capped, until the WDB acknowledges |

In saver mode query-scaling's election is switched off by the flag (no RDB is elected or
promoted), whichever of the two TP extensions loads first.

The default save, `.rdb.eod` in `core/src/rdb.q`: build the tables the role `rdb` owns aside,
commit by rename, fill stubs, write the closure record, tell every HDB on the reload list to
reload. An RDB whose role owns nothing refuses to save.

### 4.6 The intraday writedown

Four files in `components/intraday-writedown/src/` and one core mechanism (the lease in
`part.q`) make up the standalone saver.

| File | Role |
| --- | --- |
| `wdb.q` | the WDB process: subscribes on its own connection, flushes memory as an int-partition every `FLUSH_INTV_MIN`, merges the day into the HDB at end of day, writes the closure record, recovers unclosed days from their TP logs on every start and reconnect |
| `tp-ext.q` | on the TP: the saver registry (`.u.wdb.claim`, `.u.wdb.reg`, epochs, eviction of a silent saver), the cut relay (`.u.wdb.mark`, `.u.wdb.flushed`), the replaced `.u.end`, the acknowledgement relay, `.u.subInfo` |
| `rdb-query.q` | on every RDB: sheds rows by message index on the WDB's cuts (`.rdb.cut`, `.rdb.shedTo`), skips already-flushed messages during replay, holds and caps the end-of-day tail (`RDB_EOD_HOLD_MAX_MB`, default 1024), refuses to save |
| `idb.q` | the IDB process: loads the current day's int-partitions from `IDB_DIR/stage/<date>/` and serves them on the `idb` tier; serves the current day only |
| `catalog-ext.q`, `gw-ext.q` | add the `idb` tier, place the persisted tables on it, claim them for `wdb`; register the tier on the GW |

How the pieces fit:

- **The boundary between `rdb` and `idb` is a message index**, not a time. The WDB asks the TP
  for a cut; the TP stamps it with the index reached and sends it in the publish stream to
  every query RDB and then to the WDB. When the WDB has committed those messages and the IDB
  has loaded them, the TP tells the RDBs to drop them.
- **An int-partition is named `<seq>_<lo>_<hi>[_end]`.** The watermark of a day is read from
  the names on disk, never from a side file. `_end` marks the day's seal.
- **One saver.** A WDB claims the role at the TP (in memory there) and takes the lease under
  `HDB_DIR/lease$/` (durable, shared by every WDB that can write the root). It checks the lease
  before every rename, the closure record and the removal of staging (`.wdb.i.guard`, also
  `.part.guard`), and exits when it finds a higher generation. A root that cannot carry a lease
  (no hard links) is refused: fatal at start, the connect outcome `` `nolease `` later.
- **Recovery is by construction.** An unclosed day is a past date with staging or a TP log and
  no closure record. A closed day whose log is missing is written as a partial day
  (`complete=0 reason=missing-log`); a corrupt log gives its valid prefix
  (`reason=corrupt-log`).
- **Without a TP log** (`-noPersist 1`) the flush and the merge still run and data that arrives
  while the WDB is down is accepted as lost; such a day closes `complete=0 reason=gap`.
- **Operator calls** live on the WDB (`.wdb.status`, `.wdb.closeDay`, `.wdb.resetDay`, which is
  fenced by the saver check, `.wdb.resetDayUnfenced`, the override, `.wdb.breakLease`,
  `.wdb.addHdb`) and on the TP (`.u.wdb.evict`, `.u.wdb.resolve`). OPERATIONS.md describes when
  to use each.
- **Timeouts.** `WDB_SAVER_TIMEOUT_MS` (default 30000) is read by both the TP extension and the
  WDB; the WDB beats and rewrites its lease at a third of it, and a sixth of it bounds every
  wait for the IDB.

`wdb.q` and `idb.q` load as libraries when `.wdb.i.lib` or `.idb.i.lib` is set, which is how
the unit suites test them without a process.

## 5. Components

### 5.1 Status

| Component | Version | Needs core | Requires | Processes | Extends | Writer role | Unit suites | e2e harness |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| intraday-writedown | 0.4.0 | 1.5.0 | | IDB, WDB | TP, RDB, GW | `wdb` (persisted tables) | 9 | `run_e2e.py` |
| query-scaling | 0.3.0 | 1.5.0 | | QR, RDB_i, HDB_i, QP_i, REST_GW_j | TP, RDB, GW (replaces the GW dispatch) | | 4 | `run_e2e.py`, `run_routing_e2e.py`, `run_lifecycle_e2e.py`, `run_composition_e2e.py` |
| query-api | 0.1.0 | 1.0.0 | | | GW | | 2 | `run_e2e.py` (`--scaled`), `qsql-security-test.q` |
| batch-ingest | 0.2.0 | 1.5.0 | | (one-shot `BATCH` loader) | | `batch` (the rest) | 4 | `run_e2e.py` |
| dual-mode | 0.2.0 | 1.5.0 | query-api, batch-ingest | | HDB, GW | | 5 | `run_e2e.py` (`--strict`, `--scaled`) |
| doc-ingest | 0.2.0 | 1.5.0 | dual-mode | INGEST | | `ingest` (`content`, `vectors`) | 3 | `run_e2e.py` (`--scaled`) |
| gpu | 0.1.0 | 1.0.0 | dual-mode | | HDB, GW | | 1 | `run_e2e.py` (needs `kx.cuvs`, a GPU for a live index) |
| mcp | 0.1.0 | 1.0.0 | query-api | the Python MCP server | | | 3 | `run_e2e.py` (`--with-dual-mode`) |
| deploy | 0.1.0 | 1.0.0 | | not attachable | | | | `tests/test_deploy_chart.py`, `tests/test_sym_init.py` |

"Needs core" is `.comp.core`, the minimum core version; the launcher compares majors only. All
nine are built and covered by the tests in the last two columns; the gaps are in
[8. Known limitations](#8-known-limitations).

### 5.2 intraday-writedown

Described in [4.6](#46-the-intraday-writedown). Hooks
(`components/intraday-writedown/scripts/hooks.sh`): `env` sets `RDB_ROLE=query` and registers
the four extension files; `pre_core` starts the IDB; `start` starts the WDB after the core;
with `REALTIME_PERSIST=0`, `post_tp` starts the WDB right after the TP instead and waits for
its registration (`state=registered` in `IDB_DIR/.saver`); `core_args` hands `-idbPort` to the
GW and `-idbDir` and `-idbPort` to the RDB. With query-scaling every `QP_i` gets `-idbPort`,
and every `RDB_i` gets both plus `rdb-query.q` through `-ext`.

### 5.3 query-scaling

| File | Role |
| --- | --- |
| `src/qr.q` | the router: worker registration, FIFO queue bounded by `MAX_QUEUE_DEPTH`, round-robin over idle eligible workers. Capabilities are generic: `.qr.targetRequires` maps a target to the capability names a worker must report |
| `src/qp.q` | the worker: one connection per paired peer (its `RDB_i`, its `HDB_i`, and any tier it is given a `-<tier>Port` for), executes requests, fans `all` out asynchronously, answers the GW. `.qp.handlers[target]` is the executor for a routed target |
| `src/gw-ext.q` | replaces `.kxgw.dispatch` and `.kxgw.dispatchThen` with the deferred-sync path; request table, timeout (`REQ_TIMEOUT`), cancellation, backpressure |
| `src/tp-ext.q` | the leader election and the fenced end of day ([4.5](#45-end-of-day-three-modes)) |
| `src/rest-gw.q` | REST adapter: N instances share `REST_PORT` (`-p rp,PORT`), each calls the GW over q-IPC |
| `scripts/scale.sh` | add or remove worker triplets and REST adapters on a running stack; keeps the topology record current |
| `utils/wait-ready.q`, `utils/add-hdb-peer.q` | the readiness probe used by `verify`; registering a new HDB with the saver |

Worker triplet i uses ports base+3i (`RDB_i`), +1 (`HDB_i`), +2 (`QP_i`) from
`PARALLEL_PORT_RANGE_START`. The component turns the GW's own REST listener off
(`GW_NO_REST=1`) and widens the saver's HDB reload list with every worker HDB
(`RDB_HDB_PORTS`).

### 5.4 query-api

`src/api.q` is loaded into the GW by `src/gw-ext.q` after the schema files. Entry points:
`.api.query` (a structured select built from validated parameters), `.api.qsql` (a q
`select`/`exec` passed through a parse-tree allowlist, `.api.qsqlCheck`), `.api.meta`, and
`.api.compareWindows` (`src/api-cmp.q`). Every entry point checks placement with
`.catalog.allowed`, ends in `.kxgw.query`, and so works under both dispatch strategies. The
registry (`.api.schema`, `.api.tables`, `.api.partitionedTables`, `.api.heavyCols`) is built by
`.api.init[]` from the schemas and the catalog; the GW mounts no database.

### 5.5 batch-ingest

`src/batch.q` is a one-shot loader (writer role `batch`) started by
`scripts/batch-load.sh`: it reads a delimited file, maps columns, and writes one date of one
partitioned table through `utils/hdbwrite.q` (`.hdbw.open`, `.put`, `.commit`), which builds
aside and commits through `part.q`. It is refused by ownership before the file is read (exit
code 3). `scripts/reload-hdb.sh` with `utils/reload-hdb-helper.q` refreshes every running HDB,
the index writer first. `utils/cellparsers.q` holds the parsers for nested columns that other
components register through `RA_EXT_BATCH`.

### 5.6 dual-mode

| File | Role |
| --- | --- |
| `schemas/dual-mode-schemas.q` | the `content` and `vectors` tables, appended to `SCHEMA_DIR` by the `env` hook |
| `src/catalog-ext.q` | registers the `content` and `vectors` roles: partitioned, on `hdb` only, never streamed |
| `src/hdb-ext.q` | on an HDB started with `-buildIndex 1`: builds, persists and loads the HNSW and BM25 indexes over the vectors role; `.hdb.search`, `.hdb.searchTokens`; capabilities `vectorCapable`, `vectorWriter`, `vectorIndexDegraded`; extension points `.hdb.searchBackends`, `.hdb.indexSources` |
| `src/gw-ext.q` | `.api.searchVec`, `.api.searchTokens`, `.api.listIndexes`, `.api.searchConfig`; registers the routed targets `searchVec` and `searchTokens`; `SEARCH_PARAM_MODE` (`permissive` or `strict`) |
| `src/qp-ext.q`, `src/qr-ext.q` | with query-scaling: the worker executors, and the rule that search targets go only to `vectorCapable` workers |
| `src/enrich-load.q`, `scripts/enrich.sh`, `scripts/embed_text.py`, `scripts/embed_query.py`, `scripts/chunk-pdf.py`, `scripts/prestage-models.sh` | the enrichment pipeline: chunk, embed, load the vectors partition, backfill `content.vectorID`, refresh the HDBs |
| `src/batch-ext.q` | cell parsers for the vectors role's nested columns |
| `utils/ai_utilities.q` | the vendored index library `hdb-ext.q` builds on (path in `AIU_LIB`) |

One HDB is the index writer and persists the index under `<parent of HDB_DIR>/aiu/<procName>/`;
with query-scaling the first `VECTOR_HDB_COUNT` worker HDBs hold the indexes and the readers
load the writer's persisted copy through a symlink the launcher creates.

### 5.7 doc-ingest

`src/ingest.q` is the INGEST process (writer role `ingest`): a q-IPC listener speaking the
`.rag.*` protocol (`.rag.createCollection`, `.rag.insert`, `.rag.search`,
`.rag.listCollections`, `.rag.getDocuments`, `.rag.ping`). An insert tokenizes each chunk with
the embedding model's tokenizer (pykx, best effort), writes content then vectors into the
current day's partitions through `hdbwrite.q`, and refreshes every HDB, the index writer first.
A search is forwarded to the gateway's `.api.searchVec` and joined back to content.
`src/catalog-ext.q` claims the two role tables.

### 5.8 gpu

`src/hdb-gpu-ext.q` adds a second dense index (default name `cagra0`, a CAGRA graph through
`kx.cuvs`) beside `hnsw0`, behind three gates: `-buildIndex 1`, `-cuvsServe 1` (the launcher's
designation of the GPU-serving HDBs) and `CUVS_ENABLE=1`. The module load is trapped, so a host
without `kx.cuvs` keeps serving `hnsw0` and `bm25` and reports why. `src/api-ext.q` routes a
`.api.searchVec` request that names the CAGRA index to the routed target `searchVecGpu`;
`src/qr-ext.q` restricts that target to workers reporting `vectorCapable` and `cuvsCapable`.
`scripts/cuvs-env.sh` and the `core_env` hook give only the designated HDBs the cuVS library
path and OpenMP pinning. The artifact is persisted under `CAGRA_INDEX_HOME`, a sibling of
`HDB_DIR`.

### 5.9 mcp

`components/mcp/kdb-x-mcp-server/` is a Python MCP server, run with `uv` by `scripts/mcp.sh`
(`start|stop|restart|status`), which derives the server's `KDBX_*` settings from the composed
environment so it points at this stack's gateway. It is not a q process: the hooks start it
after the core, wait for `/health`, and stop it at shutdown. Tools are gated on what the
gateway offers: the search tools are registered only when dual-mode is attached, and the SQL
tool only when the connected process has the SQL interface, which the gateway does not.

### 5.10 deploy

Packaging only, never attached: `docker/` (five Dockerfiles, a Compose file with the profiles
`intraday`, `query`, `batch`, `enrich`, `ingest` and `mcp`, a GPU overlay, the entrypoints
`run-proc.sh` and `ensure-sym.sh`), `k8s/helm/kdbx-tick/` (a chart with per-component gates
and five value overlays), `k8s/argocd/`, `k8s/gpu/` and `aws/` (Terraform). `tests/test_deploy_chart.py` renders the chart when `helm` is installed.

### 5.11 The template

`components/_template/` is the skeleton to copy: a commented manifest, an env fragment, every
hook as a no-op, a README with the required sections, and `src/subscriber.q`, a commented
stateful subscriber on `sub.q`. `tests/test_components.py` checks every component against the
same contract.

## 6. Verification

Five layers, from the cheapest up. The commands are in OPERATIONS.md and
[tests/unit/README.md](tests/unit/README.md).

1. **Contract tests**, `python3 -m unittest discover -s tests`: `tests/test_components.py`
   (manifests, env fragments, README sections, the documentation nav), `tests/test_launcher.py`
   (resolution, refusals, the topology record, scoping, the start order without a TP log),
   `tests/test_sym_init.py` (the sym file under concurrent first writers),
   `tests/test_deploy_chart.py`. No stack is started. The few cases that need `q` or `helm`
   are skipped when it is not installed, so the layer runs on a plain Python image.
2. **Unit layer**, `q tests/unit/run-unit.q -q`: each suite runs in its own child q under a
   time budget; JUnit output under `tests/unit/results/`. 51 suites and 3525 assertions, of
   which 4 are skips (cases that need a live stack, `kx.ai` or a GPU and are covered by the
   e2e suites):

   | Area | Suites | Assertions |
   | --- | --- | --- |
   | core (`tests/unit/`) | 20 | 1498 |
   | intraday-writedown | 9 | 503 |
   | query-scaling | 4 | 312 |
   | query-api | 2 | 267 |
   | batch-ingest | 4 | 255 |
   | dual-mode | 5 | 334 |
   | doc-ingest | 3 | 217 |
   | gpu | 1 | 66 |
   | mcp | 3 | 73 |

   Most suites load the file under test with its seams stubbed and open no port. The
   `*-live-test.q` suites of intraday-writedown start real q processes (a TP, WDBs, an IDB, a
   query RDB) to test the lease, the fault points (`WDB_FAULT`) and a slow IDB.
3. **Component e2e**, `python3 components/<name>/tests/run_e2e.py` and
   `python3 core/tests/run_e2e.py`: the core harness generates an env file on free ports, starts
   the stack through `startup.sh`, runs the component's `e2e-test.q` against it, restarts and
   kills processes through the lifecycle scripts, and shuts down. Component wrappers call the
   core harness with `-c`, `-m` and `--port`. `core/tests/run_sub_e2e.py` runs the subscriber
   fixture on a logging stack and on a stack without a TP log.
4. **Oracle**, `python3 tests/oracle/run_oracle.py --with-mcp`: the dual-mode reference's own
   suites, with path and schema edits only, against the composed stack
   (`dual-mode,query-scaling,intraday-writedown,query-api,batch-ingest,doc-ingest,mcp -m 2`).
   [tests/oracle/README.md](tests/oracle/README.md) lists each edit.
5. **Live drivers**, `tests/live/`: `utc-midnight-observe.sh` runs core plus intraday-writedown
   across a real UTC midnight on a non-UTC host and asserts nothing happens there;
   `utc-midnight-plan-test.sh` tests the driver's planning. Not run by CI.

`tests/heat-index-test.q` is a standalone numeric check of the sample heat-index enrichment
(`q tests/heat-index-test.q`); no runner calls it.

CI (`.gitlab-ci.yml`) runs layers 1 to 4: `contract`, `unit`, one `e2e` job per suite
(`core`, `intraday-writedown`, `query-scaling`, `query-api`, `batch-ingest`, `composition`),
one `e2e-ai` job per suite (`dual-mode`, `doc-ingest`, `mcp`, `composition-ai`) and `oracle`.
The stack jobs call `tests/ci/run_suite.py <suite>`, which holds the table of suite to harness
invocations; `tests/ci/setup.sh` and `tests/ci/cleanup.sh` prepare and clean a runner. The job
table, runner requirements and what CI leaves out are in OPERATIONS.md.

## 7. Documentation site and diagrams

The site is built from the markdown that lives beside the code. `scripts/gen-docs-symlinks.sh`
fills `docs/` with symlinks to every tracked markdown file and the images they reference;
`mkdocs build --strict` then fails on any broken link. `scripts/mkdocs_hooks.py` appends one
nav entry per `components/<name>/README.md`, so a new component needs no edit of `mkdocs.yml`.
The `pages` job publishes the site from the default branch.

Diagrams are generated, never hand-edited: `arch/compose.sh` merges `arch/base/core.drawio`
with each component's `arch/fragment.drawio` and exports `arch/<name>.drawio.png` and
`arch/composed.drawio.png`. The conventions are in [arch/STYLE.md](arch/STYLE.md).

## 8. Known limitations

The operator's view of each, with the recovery steps, is in OPERATIONS.md under "Known limits".
The causes in the code:

| Limitation | Where it comes from |
| --- | --- |
| A TP restart loses enrichment for the rows published meanwhile | the RTE's subscription uses replay `none` (`core/src/rte.q`); replaying the log would republish every enriched row |
| A core RDB that is down at midnight loses that day | only the WDB rebuilds a day from its TP log; `core/src/rdb.q` has no recovery of a day it never held |
| A segmented HDB root gets no build-aside, markers or closure record | `.part.begin` refuses `par.txt`; `.rdb.eod` falls back to `.Q.dpft`; `wdb.q` refuses to start on one |
| `content/vectorID` can be corrupted by a kill mid-write | `enrich-load.q` rewrites a two-file nested column in place |
| The closed day answers on no tier during the merge | `idb.q` serves the current day only, and held rows on an RDB are not served |
| A query RDB grows without bound while the WDB is down during the day | only the end-of-day hold is capped (`rdb-query.q`) |
| A live WDB cut off from a restarted TP keeps the saver role until an operator acts | a lease is taken over only when its holder is known to be gone (`.wdb.i.leaseDecide`); `.wdb.breakLease[]` is the override |
| The saver needs hard links under `HDB_DIR` | the lease and the sym file are created with `link(2)` (`.part.lease.take`, `ra_ensure_sym`) |
| Without a TP log, replica `RDB_i` and containers are not ordered before the feed | the ordered start is in `startup.sh` and covers the core RDB and the WDB only |
| Two owners of one table are found only when the processes start | the check is `.catalog.validate` in q; the launcher reads manifests as text and does not resolve claims |
| Leadership within one priority class is first-ready | `.u.qs.elect` preempts a sitting leader only for a strictly lower priority |
| More than one REST adapter is load-balanced on Linux only | `SO_REUSEPORT` semantics (`-p rp,PORT`) |
| The CAGRA index has no incremental append | `hdb-gpu-ext.q` serves the snapshot it was built from until the artifact is deleted and rebuilt |
| The MCP server is outside the watchdog | it is not a `-procName` q process; `monitor.sh` does not see it |
| Nothing restarts a dead process unattended | `monitor.sh` is a script for cron or by hand; no supervisor units are shipped |

## 9. Not built

Stated so that nobody looks for them in the tree.

- **The RDB on the subscriber helper.** `core/utils/sub.q` exists and the RTE runs on it. The
  core RDB (roles `leader`, `follower` and `query`) still uses its own connect, handshake and
  replay in `core/src/rdb.q`, and the WDB its own connection.
- **Replay from a message index, and a snapshot pull, in `sub.q`.** The helper replays the
  whole day's log or nothing. A replay from the index at disconnect (which would close the
  RTE's gap) and a snapshot from the RDB when the log file is unreachable are not implemented.
- **A replacement for the vendored index library.** `components/dual-mode/utils/ai_utilities.q`
  is carried whole; a smaller index module written directly on `kx.ai` does not exist.
- **Components or application files outside the repository.** `RA_HOME` is the one root: there
  is no component search path and no separate application directory.
- **Hook chains for other `.z.*` events.** `core/utils/hooks.q` chains `.z.pc` only; `.z.ts`
  has its own chain in `timer.q`. A component that needs `.z.po`, `.z.pg` or `.z.exit` has no
  shared chain to register on.
- **Service discovery.** Processes find each other by configured host and port.
- **Supervisor units.** No systemd units or equivalent for bare metal.
- **Unit suites for the router and the worker.** `components/query-scaling/src/qr.q` and
  `qp.q` are covered by the e2e harnesses only, as are the bodies of the core process files
  beyond the functions the unit suites load.
- **A check of table ownership in the launcher**, before any process starts.
- **Tests that build or run the deploy packaging.** No suite builds an image, starts a
  container, applies the chart to a cluster or runs `terraform validate`.
- **The gpu e2e in CI.** It needs `kx.cuvs` and an NVIDIA GPU on the runner.
- **A pipeline for a second Git host.** `.gitlab-ci.yml` is the only CI definition.
