# KDB-X Tick Reference Architecture: Core and Pluggable Components

This document is the design of the repository: what the core is, the contract a component
meets to attach to it, what each component does and how it attaches, which combinations are
tested, and the decisions behind the parts that are not obvious. It describes the system as it
is at core version 1.5.0.

To run a stack, start with [README.md](README.md) and [OPERATIONS.md](OPERATIONS.md). To write
a component, read [CONTRIBUTING.md](CONTRIBUTING.md) after §5 below.

| Section | Read it for |
| --- | --- |
| [1. The model](#1-the-model) | The idea in one page |
| [2. The system at a glance](#2-the-system-at-a-glance) | Every process and query tier, and who brings it |
| [3. Repository layout](#3-repository-layout) | Where things are |
| [4. The core](#4-the-core) | What every deployment gets |
| [5. The component contract](#5-the-component-contract) | The manifest, the hooks, the rules, the launcher |
| [6. The components](#6-the-components) | Purpose, processes, mechanics and attachment of each |
| [7. Compositions](#7-compositions) | The dependency tree and the combinations that are tested |
| [8. The dual-mode reference and the oracle](#8-the-dual-mode-reference-and-the-oracle) | What the fully composed stack is compared against |
| [9. Design decisions](#9-design-decisions) | Enrichment conventions, `all`, the catalog, diagrams, storage ownership |
| [10. Documentation site](#10-documentation-site) | How the site is built from these files |
| [11. Known limitations](#11-known-limitations) | What the design does not do |

## 1. The model

The repository has one core and a set of **pluggable components**.

- **The core** is a hardened basic tick architecture: TP, RDB, HDB, FH, RTE and a synchronous
  GW, with the shared runtime utilities, lifecycle scripts, tests and diagram. It is complete
  and useful on its own, and it is the only thing a component may assume exists.
- **A component** is a self-contained directory that attaches to the core and extends it
  along one axis. It owns its processes, its additions to core processes, its env fragment,
  scripts, tests, README and diagram. A component needs another component only when it
  declares the dependency, and the declared dependencies form a tree with the core at the
  root.

A user starts the core and attaches the components they need, in any supported combination:

```bash
./core/scripts/startup.sh -e .env                                  # core only
./core/scripts/startup.sh -e .env -c intraday-writedown            # core plus intraday writedown
./core/scripts/startup.sh -e .env -c query-scaling -m 2            # core plus two worker triplets
./core/scripts/startup.sh -e .env -c query-api,batch-ingest,dual-mode,mcp
./core/scripts/startup.sh -e .env -c all -m 2                      # every component except deploy
```

`-c all` attaches `gpu` too, and the launcher refuses a component whose declared KDB-X modules
are not installed (§5.1). On a host without `kx.cuvs` and `kx.gpu`, `RA_SKIP_MODULE_CHECK=1`
starts the same stack without the GPU index.

Three properties follow from the model, and the rest of this document is how they are kept:

1. **A fix is made once.** There is one copy of each process. A component adds code to a core
   process through an extension file loaded at a defined point, never by copying or editing
   the core file.
2. **Features are independent.** Intraday writedown without query scaling, vector search
   without intraday writedown, the MCP server on a structured-only stack: each is a `-c` list.
3. **A combination is supported only when a test starts it.** §7 lists the combinations and
   the suite that covers each.

## 2. The system at a glance

| Process | Brought by | What it does |
| --- | --- | --- |
| TP | core | Receives updates, writes the TP log, publishes to subscribers, rolls the day at midnight |
| FH | core | Runs the feed publishers on a timer |
| RTE | core | Enriches rows from the TP and publishes the result back to it |
| RDB | core | Holds today's rows in memory and saves them at end of day. With intraday-writedown it is a query-only RDB that never saves |
| HDB | core | Serves the date partitions on disk |
| GW | core | Routes queries to the query tiers over q-IPC and REST |
| WDB | intraday-writedown | The only saver when attached: flushes int-partitions during the day, merges them at end of day, rebuilds a missed day from its TP log |
| IDB | intraday-writedown | Serves the current day's flushed rows as the `idb` tier |
| QR | query-scaling | Query router: assigns requests to workers, queues, applies backpressure |
| QP_i, RDB_i, HDB_i | query-scaling | Worker triplet i: a query processor with its own replica RDB and HDB |
| REST_GW_j | query-scaling | HTTP adapters sharing one port |
| BATCH | batch-ingest | One-shot loader of delimited files into date partitions |
| INGEST | doc-ingest | Listener for the `.rag.*` protocol; writes text and vectors for the current day |
| MCP server | mcp | Python process exposing the gateway to LLM clients |

query-api, dual-mode and gpu add no process: they extend the GW and the HDB.

**Query tiers.** The core registers `rdb` and `hdb`. intraday-writedown adds `idb`. A query
names one tier or `all`, which fans out over every registered tier and returns a dictionary
keyed by tier (§9.3). Components also register gateway targets that are not tiers
(`searchVec`, `searchTokens`, `searchVecGpu`).

**Data flow.** The FH publishes to the TP. The TP logs each message and publishes it to its
subscribers: the RTE, which publishes enriched tables back; the RDB; and, when attached, the
WDB and the replica RDBs. At end of day the owner of the persisted tables (the RDB, or the WDB
when intraday-writedown is attached) writes the day as a date partition under `HDB_DIR` and
the HDBs reload. The batch loader and the document listener write partitions directly, outside
the TP. Every writer goes through the same partition primitives and every partitioned table
has exactly one owning writer (§9.6).

The diagrams are in `arch/`: [`core.drawio.png`](arch/core.drawio.png) is the core, and each
component README embeds its own.

## 3. Repository layout

```
kdbx-tick-reference-architecture/
├── README.md  ARCHITECTURE.md  OPERATIONS.md  CONTRIBUTING.md  IMPLEMENTATION.md  AGENT.md  CLAUDE.md
├── core/
│   ├── README.md  VERSION
│   ├── src/        tick.q u.q rdb.q hdb.q fh.q rte.q gw.q client.q
│   ├── utils/      main.q catalog.q catalog-gen.q part.q sub.q hooks.q logging.q timer.q metrics.q rest.q tls.q
│   ├── scripts/    startup.sh shutdown.sh restart.sh monitor.sh rotate-logs.sh fh-timer.sh makeCerts.sh
│   │               lib/launch.sh lib/wait-sub.q
│   └── tests/      e2e-test.q api-test.q rest-test.q run_e2e.py run_sub_e2e.py fixtures/
├── components/
│   ├── README.md                the catalogue
│   ├── _template/               the skeleton a new component starts from
│   ├── intraday-writedown/      WDB (the standalone saver), IDB, the idb tier, the query-role RDB
│   ├── query-scaling/           QR, QP, deferred-sync GW, read replicas, REST adapter pool
│   ├── query-api/               the .api.* structured and q-SQL API on the GW
│   ├── batch-ingest/            batch.q, hdbwrite.q, batch-load.sh, reload-hdb.sh
│   ├── dual-mode/               content and vectors contract, HNSW and BM25 indexes, embedding pipeline, search API
│   ├── doc-ingest/              the .rag.* listener
│   ├── gpu/                     cuVS CAGRA index, capability routing, kx.gpu benchmarks
│   ├── mcp/                     kdb-x-mcp-server and mcp.sh
│   └── deploy/                  Docker, Compose, Helm, k8s, Terraform
├── config/catalog.q             the deployment catalog for the shipped samples
├── samples/                     schemas, env/core.env, feed publishers and data, enrichments, analytics
├── tests/                       test_*.py (contract), unit/, oracle/, ci/, live/
├── arch/                        rendered diagrams, their sources, base/core.drawio, compose.sh
├── scripts/                     gen-docs-symlinks.sh, mkdocs_hooks.py
└── mkdocs.yml  requirements-docs.txt  .gitlab-ci.yml
```

Every component directory has the same shape as the core: `README.md`, `src/`, `scripts/`,
`tests/`, `arch/fragment.drawio`, optionally `utils/`, plus a `component.env` fragment and a
`component.q` manifest.

## 4. The core

Processes: TP, RDB, HDB, FH, RTE, GW. [core/README.md](core/README.md) documents its settings,
data flow, query API and extension points. What it guarantees to every deployment and to
every component:

- **Loading.** `.main.loadDir` loads a directory of q files and fails loud: a bad `SCHEMA_DIR`
  or `ANALYTIC_DIR` stops the process, it never yields a silent empty stack. Every path is
  derived from `$RA_HOME`.
- **Resilience.** Timer functions run under protected evaluation, so one failing timer cannot
  starve the rest. The TP log replay is trapped. The RDB and the RTE reconnect to a restarted
  TP on their own, and the GW reconnects to a restarted database. A per-query timeout (`-T`,
  `QUERY_TIMEOUT`) applies to the RDB and the HDB.
- **Observability.** Per-process log files through `kx.log`, with `LOG_STDOUT` and `LOG_FILE`
  for container log collection. With `METRICS_ENABLED=1` every process serves Prometheus
  `/metrics`, `/health` and `/ready` on its own port.
- **Transport.** `TLS_MODE` and `.tls.dial`; every peer address is host-aware (`.cli.host`),
  so the same code runs on bare metal, in Compose and on Kubernetes.
- **Lifecycle.** `startup.sh` verifies every process twice after launch. `shutdown.sh` stops
  only this stack's processes. `monitor.sh` is a watchdog with a lock and a pause flag.
  `restart.sh` restarts one process by name. `rotate-logs.sh` removes old logs. The scripts
  run on macOS and Linux.
- **Persistence.** With `REALTIME_PERSIST=0` the TP writes no log (`-noPersist`) and the core
  RDB saves nothing at end of day. The launcher then starts the feed only once the RDB has
  subscribed: it waits through `core/scripts/lib/wait-sub.q`, because nothing can replay what
  a subscriber missed.
- **Storage** (`core/utils/part.q`, §9.6). One owning writer role per partitioned table.
  Every write is built aside under `<HDB_DIR>/stage$` and committed by rename. A closure
  record per date (`<HDB_DIR>/closed$/<date>`, with a `complete` flag) is the commit point of
  "this day is saved"; log rotation and the batch loader read it. `<HDB_DIR>/sym` is created
  once, atomically, before any writer starts (`ra_ensure_sym`).
- **RDB registry.** The TP records every RDB that connects in `.u.RDB_CONNECTIONS` (role,
  end-of-day priority, readiness, leader flag) and accepts `.u.rdbReady` and `.u.eodAck`. The
  core does not elect: the election and the fenced end of day belong to query-scaling.
- **Query tiers.** `rdb`, `hdb` and `all`, in a registry that components append to (§9.3).
- **Deployment catalog.** `config/catalog.q` is required and validated in every process. It
  is the one place where placement, partitioning, streaming, staging and table ownership are
  stated (§9.4). `core/utils/catalog-gen.q` generates one from `SCHEMA_DIR`.
- **Enrichment.** The RTE supports a registration API and a raw/final naming convention built
  on it (§9.2).
- **TP subscriber.** `core/utils/sub.q` is one implementation of connect, subscribe, replay,
  reconnect and end of day for any process that consumes the TP. The RTE runs on it. The RDB
  roles keep their own connect and replay code (§11).

`core/VERSION` holds the core's semantic version, exposed to every process as
`.ra.coreVersion`.

## 5. The component contract

A component is attachable when it satisfies all of the following.

### 5.1 Manifest

`components/<name>/component.q` declares, as data:

```q
.comp.name:`intraday-writedown;
.comp.requires:`symbol$();                         / other components it needs (tree, rooted at core)
.comp.processes:`IDB`WDB;                          / processes it launches
.comp.overrides:`symbol$();                        / core processes whose behaviour it replaces
.comp.extends:`TP`RDB`GW;                          / core processes it adds code to (via hooks)
.comp.env:`IDB_DIR`IDB_PORT`WDB_PORT`FLUSH_INTV_MIN`RDB_EOD_HOLD_MAX_MB`WDB_SAVER_TIMEOUT_MS`WDB_SAVER_BUSY_TIMEOUT_MS`WDB_REPLAY_CHUNK_ROWS;
.comp.tiers:enlist `idb;                           / GW query tiers it registers
.comp.version:"0.4.0";                             / the component's own semver
.comp.core:"1.5.0";                                / minimum core/VERSION; MAJOR must match
.comp.modules:`symbol$();                          / KDB-X modules it loads beyond the core's
.comp.writers:enlist `wdb;                         / writer roles it brings
.comp.owns:enlist `wdb.persisted;                  / the tables those roles own, <role>.<selector>
```

There are twelve fields.

**Ownership fields.** `writers` lists the roles of the component's processes that write HDB
partitions, and `owns` lists what each role owns as `<role>.<selector>`. A selector is
`persisted` (the streamed and partitioned tables), `rest` (every partitioned table no other
claim covers), a key of `.catalog.roles` or a table name. Both are `` `symbol$() `` for a
component that brings no writer. They are declarations for readers and tests. The claim that
takes effect is the matching `.catalog.claim[role;selector;by]` line in the component's
`src/catalog-ext.q`, loaded early in every process (`ra_add_ext ALL`), and
`tests/unit/manifests-test.q` asserts that the two agree. See §9.6.

**The manifest is data, not a q script.** A hyphenated name (`` `batch-ingest ``) is a bare
symbol literal that q would parse as a subtraction, so the file is never loaded with `\l`. It
is read line by line by the launcher (`ra_manifest_field`, which reads `core`, `requires` and
`modules`), by `tests/test_components.py` and by `tests/unit/manifests-test.q`.

**Version fields.** `core/VERSION` is bumped on a MAJOR when a hook, manifest field or
launcher function in §5.2 changes incompatibly, and on a MINOR when one is added. `.comp.core`
is the minimum core a component was built against. The launcher (`ra_add_component`) refuses
to attach a component whose `.comp.core` MAJOR differs from `core/VERSION`, before any process
starts. `.comp.version` is the component's own release number.

**Modules.** `.comp.modules` lists the KDB-X modules the component loads itself (`kx.ai`,
`kx.rest`, `kx.gpu`, `kx.cuvs`); it is empty when the component needs only what the core
loads. Only KX-shipped `kx.*` modules may be declared: a component depends on the KDB-X
runtime and the core, never on a third-party module tree. The launcher checks that each
declared module is installed under the module roots q searches (`$QPATH`, `$QHOME/mod/kx`,
`~/.kx/mod/kx`) and fails fast otherwise. `RA_SKIP_MODULE_CHECK=1` skips the check on a host
that will not run the module. `tests/test_components.py` asserts that the fields are
well-formed and that every `kx.*` module a component's sources `use` is declared.

### 5.2 Attachment points in the core

The core exposes a small number of **hooks**. A component attaches only through them and
never edits a core file.

| Core process | Hook | Used by |
| --- | --- | --- |
| All | `-ext <file> [<file> ...]` / `RA_EXT_<PROCNAME>`: extension files loaded at the process's extension point, after its definitions and before its first connect and its timer. `-extAll` / `RA_EXT_ALL`: early extensions loaded in every process right after the catalog, before validation | every component |
| All | `.timer.funcs[`name]`: timer functions, each protected | every component |
| All | `.hooks.pc[`name]:{[h] ...}`: a named chain, so `.z.pc` is extended without being replaced | the TP's subscriber cleanup, query-scaling's election on close, the HDB's `-T` restore |
| All | `.metrics.collectors[`name]` | every component |
| All (`sub.q`) | The shared TP subscriber: `.sub.add[name;opts]` (tables, syms, handler, replay `log` / `none` / `custom`, reset, onEnd, onConnect, onDisconnect, required, maxRetries, connect), `.sub.extend[name;table;syms]`, `.sub.remove[name]`, `.sub.status[]`, `.sub.h[name]`, `.sub.connect` / `.sub.reconnect`. One `.hooks.pc` entry and one `.timer.funcs` entry serve every subscription, the root `upd` is routed by subscription, `.u.end` is chained to each `onEnd` | the RTE (replay `none`); a component's stateful process (`core/tests/fixtures/sub-fixture.q` and `components/_template/src/subscriber.q` are the models) |
| TP (`u.q`) | `.u.hooks.sub`; `.u.broadcast[fn;args;handles]`; the RDB registry `.u.RDB_CONNECTIONS` with `.u.regRDB`, `.u.rdbReady`, `.u.eodAck`; `.u.eodOwner` (`` `rdb `` by default, `` `saver `` when a component's saver process owns the end-of-day save); `.u.subInfo[procName;spec]`, which a TP extension may define to answer inside every RDB's connect handshake | intraday-writedown (sets `` `saver ``; the saver registry `.u.wdb.*`, the cut relay, `.u.subInfo`), query-scaling (the election over the registry; it elects nobody in saver mode) |
| RDB | Role flag `-role leader|follower|query|<component-defined>` (`query` is a query-only RDB under a standalone saver, never elected); end-of-day priority `-eodPriority` / `.rdb.eodPriority`; `.rdb.eod` (the leader action, replaceable), `.rdb.eodClear` (the follower action), `.rdb.eodHold` (the hold under a fencing TP, wrappable), `.rdb.eodPast` (a closed day this RDB never held); `.rdb.hooks.afterReplay`, `.rdb.hooks.eod`; `.rdb.addHdb` (any role, announced to the TP); `.rdb.fillPartitions[root]`; `.rdb.eodFailed`, `.rdb.tpDate`, `.rdb.held` / `.rdb.eodConfirmed`, `.u.endAs`; `.rdb.tpInfo` (what the TP's `.u.subInfo` returned, set before the replay) and a wrappable `.u.rep` | intraday-writedown (`rdb-query.q`: counting replay, shed on the saver's cuts, capped hold, refusing `.rdb.eod`), query-scaling (followers at priority 100, the election and the fenced end of day on the TP, the HDB-list union on promotion) |
| HDB | `.hdb.reload[]` / `.hdb.refresh[]`, `.hdb.hooks.afterLoad`, the `.hdb.capabilities` dictionary (`vectorCapable`, `cuvsCapable`, ...), `.hdb.indexList` (empty by default), `.hdb.tmo.disarm` / `.hdb.tmo.restore` | dual-mode, gpu, batch-ingest, doc-ingest |
| GW | **Tier registry**: `.kxgw.addTier`, `.kxgw.tiers[]` (`` `rdb`hdb `` by default), with `` `all `` fanning out over every registered tier (§9.3). **Target registry**: `.kxgw.addTarget[target;handler]` (GW-local: the handler runs in the GW under every dispatch strategy) and `.kxgw.addRoutedTarget[target;handler]` (routed: the synchronous strategy runs the handler; a dispatch-replacing component sends the target to its workers, which must hold an executor, query-scaling's `.qp.handlers`). **Dispatch strategy**: `.kxgw.dispatch` (synchronous by default; query-scaling replaces it with the deferred-sync path through the QR). **Continuation**: `.kxgw.queryThen[target;query;cb]` with its strategy `.kxgw.dispatchThen` and the marker `.kxgw.deferred` / `.kxgw.isDeferred`, so a GW-local handler composes on a tier result without blocking a deferring GW. **Entry-point registry**: `.kxgw.addEntryPoint[name]` / `.kxgw.entryPoints` (a deferring strategy suspends a client's sync message only when it is a direct call of a registered entry point). `.kxgw.targets` is the allowlist | intraday-writedown, query-scaling, query-api, dual-mode, gpu, mcp (direct entry-point calls) |
| Catalog | `config/catalog.q` (mandatory, §9.4): `.catalog.addTier` for tier-adding components, `.catalog.validators` for component rules, `.catalog.roles` for component table roles; `.catalog.claim[role;selector;by]`, `.catalog.addSaver[role]`, `.catalog.owner[table]`, `.catalog.owned[role]`, `.catalog.owners` (one owning writer role per partitioned table, §9.6) | intraday-writedown, dual-mode, doc-ingest |
| Writers (`part.q`) | The partition primitives every writer shares, loaded in every process: `.part.setRole`, `.part.check`, `.part.begin` / `.part.touch` / `.part.end` / `.part.abort` / `.part.write` (build aside, commit by rename), `.part.stub` / `.part.fill` / `.part.sweep`, `.part.close` / `.part.closure` / `.part.closed` / `.part.complete` / `.part.closedDates` (the closure record), `.part.isOpen`, `.part.owner` / `.part.isStub` (the markers), `.part.ensureSym`, `.part.migrate`, and the writer lease `.part.lease.*` | the core RDB, intraday-writedown (WDB), batch-ingest (`hdbwrite.q`, and through it doc-ingest and dual-mode's loader) |
| FH | The `.fh.upsert.*` namespace, loaded from `FH_ANALYTIC_DIR` | samples only |
| RTE | The registration API (`.rte.addEnrichment`, `.rte.addSubscription`, `.rte.pub`) and the `<X>Raw` → `.rte.enrich.<X>` convention | samples only |
| Scripts | `core/scripts/lib/launch.sh` functions (`launch_q`, `ra_add_ext`, `ra_proc_pids`, `ra_kill`, `ra_wait_port`, `ra_wait_subscribed`, `ra_read_topology`); a component's `scripts/hooks.sh` provides `comp_<name>_env`, `pre_core`, `post_tp`, `core_args`, `core_env`, `start`, `processes`, `port`, `owns`, `restart`, `verify`, `stop`, `scales`, `topology` (CONTRIBUTING.md §2.6) | every component |

### 5.3 Self-containment rules

- Every q load path is resolved from `$RA_HOME` (the repository root, defaulting to the launch
  directory) and the component's own directory, never from a hard-coded prefix.
- A component's env fragment declares only its own variables, with defaults, and is composed
  by the launcher after `samples/env/core.env`.
- A component's tests run against **core + this component + its declared dependencies** and
  nothing else. They must pass in that configuration.
- A component's README documents what it adds, the value to the system, how it attaches, what
  changes when it is composed with each other component, its trade-offs and how to test it.
  `tests/test_components.py` checks that the title and the required sections are present.
- A component ships `arch/fragment.drawio` (the cells it adds and its edges to core cells),
  from which `arch/compose.sh` renders `arch/<name>.drawio.png` and composes it into the
  diagram of any stack (§9.5).
- A component that adds a query tier appends it to `.catalog.tiers`. A component that needs
  named table roles sets the keys of `.catalog.roles` it requires and registers a validator in
  `.catalog.validators` (§9.4).
- A component whose process writes HDB partitions states a writer role (`.part.setRole`),
  claims the tables that role owns (`.catalog.claim` in `src/catalog-ext.q`, mirrored in the
  manifest's `writers` and `owns`) and writes only through `core/utils/part.q`: built aside,
  committed by rename, never a table directory created at a live path (§9.6).

### 5.4 Composition

`startup.sh -c name[,name]` resolves the attached set and starts the stack:

1. It reads each manifest, adds every `requires` dependency, and refuses an unknown name, a
   template (`_*`), `deploy`, a `requires` cycle, a `.comp.core` MAJOR mismatch and a missing
   declared module. `all` means every component except `deploy`.
2. It composes the environment: the `-e` file, then `samples/env/core.env`, then each attached
   component's `component.env` in dependency order.
3. It sources each component's `hooks.sh`. The `env` hook adds extension files to core
   processes (`ra_add_ext`) and sets launch variables.
4. It refuses to start when this stack is already running on the configured ports or a port
   is held by another process.
5. It starts the processes: each component's `pre_core` processes, then the core, then each
   component's `start` processes. `post_tp` starts a subscriber right after the TP for the
   case with no TP log.
6. It verifies every process twice (appear, settle, re-check), runs each component's `verify`
   hook and exits non-zero naming any process that died.

`-m N` is the scale handed to the components that declare they scale. `-n` is a dry run: every
check runs, the header and `Would start: [...]` are printed, and nothing starts. The attached
set, the scale and the env file are recorded in `$PROCESS_LOG_DIR/.topology`, so `shutdown.sh`,
`restart.sh`, `monitor.sh` and `scale.sh` know the running stack from the same `-e` file.

## 6. The components

Each section states the purpose, the processes, the mechanics, how the component attaches and
what it depends on. The component's own README is the full reference.

### 6.1 intraday-writedown

Purpose: bound the RDB's memory, keep the save off the query path, and make the save
recoverable: a day the saver was down for is rebuilt from its TP log.

Processes added: `IDB`, `WDB`. Core processes extended: `TP` (saver registry, cut relay,
confirmation relay), `RDB` (the `query` role with `rdb-query.q`), `GW` (the `` `idb `` tier).

| Process | File | Role |
| --- | --- | --- |
| TP | `core/src/tick.q` + `src/tp-ext.q` | saver registry, cut relay, confirmation relay |
| RDB | `core/src/rdb.q -role query` + `src/rdb-query.q` | serves `rdb`; holds only the rows not yet flushed; never saves |
| WDB | `src/wdb.q`, `WDB_PORT` 5017 | the only saver: flushes, merges, recovers; serves no queries |
| IDB | `src/idb.q`, `IDB_PORT` 5015 | serves the current day's flushed rows on `idb` |

The WDB is a standalone process inside the component. It is not an RDB role, takes no part in
the RDB election, and keeps its own TP connection.

Mechanics:

- **Cuts by message index.** Every `FLUSH_INTV_MIN` minutes (default 5) the WDB asks the TP
  for a cut. The TP stamps it with the index its publish stream has reached and sends it
  in-stream to every query RDB and then to the WDB, so each has received exactly the messages
  below it. The WDB writes what it holds as one int-partition and asks the IDB to load it.
  When the IDB confirms, the RDBs are told to drop those rows.
- **The IDB is never waited for.** The WDB and every query RDB talk to the IDB asynchronously
  on a kept connection, and the IDB confirms each load. A confirmation that does not arrive
  within a sixth of `WDB_SAVER_TIMEOUT_MS` (default 30000) is not waited for any longer: the
  WDB reports the flush and the RDB serves on. Rows can then be on no tier until the IDB
  answers.
- **One saver, held twice.** Before it recovers or merges anything the WDB claims the role at
  the TP (`.u.wdb.claim`, which does not subscribe it) and takes the saver lease on disk,
  `<HDB_DIR>/lease$/wdb.<generation>`. The TP's half is in memory and is lost when the TP
  restarts. The lease is the durable half: it is shared by every WDB that can write the HDB,
  each generation is created as a hard link (`link(2)`), it is rewritten by its holder for as
  long as it runs, and it is taken over only when the holder is known to be gone. The holder
  checks it before every rename and exits when it finds a higher generation. Three
  rules keep "known to be gone" honest:
  - *Unknown is not dead.* A holder on the same host is dead only when the kernel reports no
    such pid or `ps` shows that pid running something else. A pid that cannot be examined is
    watched like a holder on another host.
  - *A live holder is never timed out.* A holder that keeps rewriting its lease and is cut off
    from a restarted TP keeps the role until an operator calls `.wdb.breakLease[]` on the
    waiting WDB. A TP outage is not the holder's death, and a takeover on a timer would make
    every outage a failover on shared storage. The cost is that this case needs a person.
  - *A lease that cannot be created is not a rival.* A root where no hard link can be made,
    or one that is read-only, is reported with the operating system's reason and the saver
    role is refused (`` `nolease ``). `wdb.q` exits at start on such a root. There is no mode
    that saves without a lease.

  The operator's move of a day's staging (`.wdb.resetDay`) is behind the same fence: it runs
  on the saver, or where nobody else can be the saver, and `.wdb.resetDayUnfenced` is the
  logged override.
- **State in names.** An int-partition is `<IDB_DIR>/stage/<date>/<seq>_<lo>_<hi>[_end]`,
  built aside and renamed in. The watermark of a date is the largest `hi`; the day is sealed
  when an `_end` partition exists. There is no watermark file.
- **End of day.** The TP tells the RDBs to hold the rows they have not shed and gives the WDB
  the day's message count. The WDB seals the day, merges the int-partitions into the HDB date
  partition (sorted, `` `p#sym ``, built aside, one rename for a new date), writes the closure
  record, reloads the HDBs and acknowledges. The TP relays the confirmation and the RDBs
  release the hold. The hold is capped (`RDB_EOD_HOLD_MAX_MB`, default 1024): rows over the
  cap are shed, and the WDB rebuilds the day from its TP log.
- **Recovery.** On every start and reconnect the WDB, once it holds the role, finds from disk
  alone the past dates that have staging or a TP log and no closure record, and rebuilds each
  from its log before it registers and goes live. A day whose log is missing is written as a
  partial day with `complete=0`, never reported as complete.
- **The IDB serves the current day only.** From midnight until the merge is done and the HDBs
  have reloaded, the closed day is in no query tier.
- **Without a TP log** (`REALTIME_PERSIST=0`) the WDB still flushes and merges, but nothing
  can be rebuilt: rows that arrive while the WDB is down are lost.

Attachment: `hooks.sh` sets `RDB_ROLE=query` and adds `src/rdb-query.q` to the RDB,
`src/tp-ext.q` to the TP (it sets `.u.eodOwner` to `` `saver `` and replaces `.u.end`),
`src/gw-ext.q` to the GW (the `` `idb `` tier) and `src/catalog-ext.q` to every process (the
tier, the placement, and `.catalog.claim[`wdb;`persisted;...]`). The launcher starts the IDB
before the core and the WDB after it. With no TP log the WDB starts right after the TP
instead, through the `post_tp` hook; the launcher waits for it to register as the saver and
then for the core RDB to subscribe before it starts the feed. The GW's `` `rdb `` tier stays
on the core RDB.

Depends on: core only.

Composed picture: 8 processes, `.kxgw.tiers[]` is `` `rdb`hdb`idb ``, `` `all `` returns one
slot per tier, and the `/<table>/idb` sample endpoints answer.

Interaction notes: with query-scaling attached, every replica `RDB_i` also runs
`rdb-query.q`, the IDB is a third peer of every QP, the TP elects nobody, and the WDB's HDB
reload list is the base HDB plus every worker HDB (`scale.sh up` adds a new one with
`.wdb.addHdb`). With batch-ingest, the loader may write a persisted table only for a closed
date, as a delegate (§9.6).

### 6.2 query-scaling

Purpose: concurrency and read isolation for the query path without changing the streaming
path.

Processes added: `QR`, and per worker i `QP_i`, `RDB_i` (the core `rdb.q` with
`-role follower`) and `HDB_i` (the core `hdb.q`); `REST_GW_j` adapters. Core processes
extended: `GW` (dispatch strategy replaced), `RDB` (the HDB reload list widened to every
worker HDB), `TP` (the election and the fenced end of day).

Mechanics:

- **Router.** The QR keeps a registry of workers and a FIFO queue. A worker runs one request
  at a time; requests go round-robin to idle workers, queue when all are busy, and are
  rejected past `MAX_QUEUE_DEPTH`. `.qr.targetRequires` maps a target to the capabilities a
  worker must advertise, which is how search targets reach only the workers that hold an
  index.
- **Deferred-sync gateway.** A direct call of a gateway entry point is handed to the QR
  asynchronously and the client's response is suspended (`-30!`), so the GW keeps serving
  while a worker runs the query. `.kxgw.callback` resumes it, `.kxgw.cancel` cancels it, and
  `REQ_TIMEOUT` bounds it. In-flight requests fail when the QR is lost, and the GW reconnects
  to it.
- **Workers.** A QP registers with the QR and holds one connection per catalog tier it was
  given a port for (`rdb` and `hdb` at least, `idb` with intraday-writedown). It executes a
  single tier or fans out `all` across its peers.
- **REST adapter pool.** `REST_GW_COUNT` processes of `src/rest-gw.q` share `REST_PORT`
  (`-p rp,PORT`). The GW's own REST listener is switched off, and the `.endpoints` analytics
  format is unchanged, so `samples/analytics/*.q` load in either place.
- **Election and fenced end of day.** The TP elects the RDB that owns end of day by priority
  among the RDBs that have replayed (the core RDB at 0, replicas at 100), promotes the next
  when the leader's connection drops, and gives the role back to a returning higher-priority
  RDB. At end of day every RDB gets `.u.endAs[date;isLeader]`; the leader saves and confirms,
  the followers hold the day until the confirmation is relayed, and a leader that dies or
  fails mid-save is replaced by one that saves the day from its held rows. When `.u.eodOwner`
  is `` `saver `` (intraday-writedown attached) none of this applies: nobody is elected and
  `.u.end` is the saver component's.
- **Ports and scale.** Worker i uses `PARALLEL_PORT_RANGE_START + 3i` (RDB_i), `+1` (HDB_i)
  and `+2` (QP_i). `-m N` sets the worker count at startup and `scale.sh` changes it on a
  running stack.

Attachment: `hooks.sh` starts the QR before the core, attaches `src/gw-ext.q` to the GW
(`.kxgw.dispatch` and `.kxgw.dispatchThen` reassigned, the request table, the timeout sweep,
the QR reconnection) and `src/tp-ext.q` to the TP (`.u.regRDB` and `.u.rdbReady` wrapped with
the election, `.u.failoverRDB` on the close chain, `.u.end` and `.u.eodAck` replaced), starts
the triplets and the adapters after the core, and waits until every worker has registered
(`utils/wait-ready.q`).

Depends on: core only.

### 6.3 query-api

Purpose: a validated, schema-aware query surface that is safe to expose to callers that must
not run arbitrary q (REST adapters, MCP, applications).

Processes added: none. Core process extended: `GW` (loads the schemas and `api.q`, runs
`.api.init`).

Mechanics: `.api.query` builds a functional select from checked parameters (table, target,
filters, columns, group-by, an allowlisted set of aggregations). `.api.qsql` passes through
read-only select and exec statements after a parse-tree allowlist walk (`.api.qsqlCheck`).
`.api.meta` describes the tables and `.api.compareWindows` compares aggregates across two date
windows. Targets are validated with `.catalog.allowed`, partitioned tables get the virtual
`date` column, and `all` fans out only over the tiers the catalog places the table on.
`.api.tables`, `.api.schema` and `.api.partitionedTables` let a client discover the
deployment.

Error contract: an entry point never signals. A validation failure is returned as
`` `error`msg!(text;"") `` (the shape `.kxgw.query` uses for an unknown target) and a tier
failure as `` `error`msg!("RDB query failed";"type") ``, so a direct caller checks
`` `error in key r ``. The guarantee is one trap at the entry-point boundary (`.api.i.guard`).

Attachment: `src/gw-ext.q` on the GW only. The four entry points are registered with
`.kxgw.addEntryPoint`.

Depends on: core only. It works with the synchronous GW and with query-scaling's deferred GW
because every entry point ends in `.kxgw.query`.

### 6.4 batch-ingest

Purpose: load historical structured data straight into date partitions, outside the
tickerplant, and make it visible to readers.

Processes added: `BATCH`, a one-shot loader (writer role `batch`). Core process extended:
none.

Mechanics: `scripts/batch-load.sh` runs `src/batch.q`, which types the source columns from
the table's schema, maps headers, appends to or overwrites a date partition, and writes
through the shared splay primitives in `utils/hdbwrite.q`, so the on-disk layout matches the
end-of-day save. The partition is built aside under `<HDB_DIR>/stage$` and renamed in, so a
failed load changes nothing. `scripts/reload-hdb.sh` finds every HDB of the stack and calls
`.hdb.refresh` (or `.hdb.reload`), the vector writer first when a component advertises one,
with the HDB's query timeout disarmed for the duration. Other components register per-column
cell parsers with the loader (`.batch.cellParsers`).

Ownership: the loader owns the partitioned tables no other writer claims. For a table another
role owns it writes closed dates only, as a delegate (§9.6).

Depends on: core only.

### 6.5 dual-mode

Purpose: store unstructured text and its embeddings beside the structured tables in the same
KDB-X database, and search them with dense (HNSW) and lexical (BM25) retrieval through the
same gateway.

Processes added: none (the embedding jobs are offline Python). Core processes extended: `HDB`
(index build, load and refresh, capabilities, `.hdb.indexList`) and `GW` (the search API).
With query-scaling: capability routing in the QR and executors in the QPs.

Mechanics: two role tables, `content` (one row per text record) and `vectors` (one row per
chunk: dense vector, model, token bag), placed on `hdb` and partitioned. An HDB launched with
`-buildIndex 1` loads `utils/ai_utilities.q` (`kx.ai`), builds both indexes over the vectors
role after every reload and advertises `vectorCapable`. One HDB is the `vectorWriter` that
persists the index; other vector HDBs load its copy. `.api.searchVec`, `.api.searchTokens`
and `.api.listIndexes` are added to the API, with the targets `` `searchVec`searchTokens ``.
The offline pipeline is `chunk-pdf.py`, then `batch-load.sh -t content`, then `enrich.sh`
(`embed_text.py` with sentence-transformers, `enrich-load.q`, an HDB refresh).
`VECTOR_HDB_COUNT` only has meaning with query-scaling; with the core alone there is one HDB
and it is the writer.

Attachment: `schemas/dual-mode-schemas.q` is appended to `SCHEMA_DIR`; `src/catalog-ext.q` in
every process (placement, roles, validator); `src/hdb-ext.q` on the HDB; `src/gw-ext.q` on the
GW (the search API, `.kxgw.addRoutedTarget` for the two targets); `src/batch-ext.q` on the
loader (cell parsers for the vectors role); `src/qp-ext.q` and `src/qr-ext.q` with
query-scaling.

Depends on: query-api (the search entry points live in `.api`) and batch-ingest (the content
partitions and `hdbwrite.q`).

### 6.6 doc-ingest

Purpose: accept documents from an external RAG pipeline over the NVIDIA `.rag.*` q-IPC
protocol and write them into the dual-mode content and vector tables, with an index refresh
on every HDB.

Processes added: `INGEST` (`INGEST_PORT` 5020, writer role `ingest`). Core process extended:
none.

Mechanics: `.rag.createCollection`, `insert`, `search`, `listCollections` and the document
listings, with explicit errors for operations the storage cannot do atomically. Inserts are
written as the current day's `content` and `vectors` partitions through `hdbwrite.q`. With
`INGEST_TOKENIZE=1` each chunk is tokenized on write (pykx), so BM25 sees ingested documents;
without a usable Python the listener runs dense-only and says so in its log. After each write
it calls `.hdb.refresh` on the vector writer and then, when that succeeds, on the readers.

Attachment: `hooks.sh` launches `INGEST` after the core with the GW port and the HDB ports;
`src/catalog-ext.q` claims the content and vectors role tables for the role `ingest` in every
process.

Depends on: dual-mode.

### 6.7 gpu

Purpose: a GPU-resident CAGRA dense index (`kx.cuvs`) as a second selectable backend beside
HNSW, and `kx.gpu` benchmarks of structured analytics.

Processes added: none. Core processes extended: `HDB` (`src/hdb-gpu-ext.q`, behind three
gates: `-buildIndex 1`, `-cuvsServe 1`, `CUVS_ENABLE=1`) and `GW` (`src/api-ext.q`: an index
name of `cagra0` retargets `` `searchVec `` to `` `searchVecGpu ``). With query-scaling the
QR routes `searchVecGpu` only to workers advertising `cuvsCapable`.

Mechanics: `cagra0` is built once from the vectors role, persisted to `CAGRA_INDEX_HOME`,
loaded into VRAM and served through the same search envelope as `hnsw0`. Only the designated
HDBs load the module and see the device; `scripts/cuvs-env.sh` sets their library path and
OpenMP pinning per process. On a host without `kx.cuvs` the stack keeps serving `hnsw0` and
`bm25` and reports why `cagra0` is unavailable.

Depends on: dual-mode. The benchmarks under `tests/cpu-vs-gpu/` need only the core and
`kx.gpu`.

### 6.8 mcp

Purpose: expose the gateway to LLM clients as MCP tools with live schema discovery.

Processes added: the Python MCP server (not a q process). Nothing in q changes.

Mechanics: `kdbx_query`, `kdbx_meta` and `kdbx_run_q_sql_query` call `.api.query`, `.api.meta`
and `.api.qsql`. The five search tools are registered only when `.api.searchVec` exists on the
GW (dual-mode attached); every tool module names the capability it needs and is registered
only when the gateway provides it. The `kdbx://schemas` resource is read from the live
catalog.

Attachment: `scripts/mcp.sh` (`start|stop|restart|status`) and the `kdb-x-mcp-server/`
package. `startup.sh -c mcp` starts the server against this stack's GW and waits for
`/health`; `shutdown.sh` stops it.

Depends on: query-api. dual-mode is optional and detected at run time.

### 6.9 deploy

Dockerfiles, a Compose stack with one profile per component, a Helm chart whose blocks are
gated by `components.<name>.enabled`, and AWS Terraform. It is a packaging layer, not a
runtime component: it adds no process, extends nothing, cannot be attached with `-c` and is
excluded from `-c all`. The containers run `run-proc.sh <PROC>`, which reuses the lifecycle
library and every component's `hooks.sh`, so a container gets the arguments its bare-metal
twin gets.

## 7. Compositions

The dependency tree, with the core at the root:

```
core
├── intraday-writedown
├── query-scaling
├── query-api
│   ├── mcp
│   └── dual-mode            (also requires batch-ingest)
│       ├── doc-ingest
│       └── gpu
└── batch-ingest
```

Rule: a combination is supported only when its end-to-end suite exists and passes. Each suite
starts a disposable stack on free ports through the lifecycle scripts.

| Combination | Suite |
| --- | --- |
| core | `core/tests/run_e2e.py`; the shared subscriber on live stacks, `core/tests/run_sub_e2e.py` |
| core + intraday-writedown | `components/intraday-writedown/tests/run_e2e.py` |
| core + query-scaling | `components/query-scaling/tests/run_e2e.py`, `run_routing_e2e.py` (target routing), `run_lifecycle_e2e.py` (the launcher against real stacks) |
| core + query-api | `components/query-api/tests/run_e2e.py`; with query-scaling, `--scaled` |
| core + batch-ingest | `components/batch-ingest/tests/run_e2e.py` |
| core + dual-mode (with query-api and batch-ingest) | `components/dual-mode/tests/run_e2e.py`, `--strict`; with query-scaling, `--scaled` |
| core + doc-ingest (with dual-mode) | `components/doc-ingest/tests/run_e2e.py`; with query-scaling, `--scaled` |
| core + mcp (with query-api) | `components/mcp/tests/run_e2e.py`; with dual-mode, `--with-dual-mode` |
| core + gpu (with dual-mode) | `components/gpu/tests/run_e2e.py`; with query-scaling, `--scaled`. A live `cagra0` needs `kx.cuvs` and an NVIDIA GPU |
| core + intraday-writedown + query-scaling | `components/query-scaling/tests/run_composition_e2e.py`: `all` through the router is keyed by every tier and counts every row once after a flush, after an end of day and after a replica restart |
| everything except gpu: dual-mode, query-scaling, intraday-writedown, query-api, batch-ingest, doc-ingest, mcp, `-m 2` | `tests/oracle/run_oracle.py --with-mcp` (§8) |

`.gitlab-ci.yml` runs every row except the gpu suite. Under the end-to-end suites sit two
faster layers: the contract tests (`python3 -m unittest discover -s tests`), which check every
component against §5, and the unit layer (`q tests/unit/run-unit.q -q`), which tests the core
and every component without a stack.

## 8. The dual-mode reference and the oracle

The fully composed stack (the core with every component attached) is meant to behave as the
dual-mode reference architecture, a separate repository that carries the same capabilities in
one monolithic configuration. That repository is not part of this one and is not needed to
run anything here.

`tests/oracle/` holds copies of the reference's own test suites, with the minimum edits
needed to run against this stack (paths, ports, environment names, and the deliberate
differences in §9.2 and §9.3), and the pass counts the reference recorded for itself.
`run_oracle.py` starts the composed stack, runs the suites and prints the comparison. A check
with no subject here is reported as a skip with its classification, never counted as a pass.
[tests/oracle/README.md](tests/oracle/README.md) lists every edit and every baseline.

## 9. Design decisions

### 9.1 Component granularity

`query-api` is separate from `dual-mode`. The MCP server attaches to a structured-only stack
(core + query-api + mcp) or to a dual-mode stack (plus batch-ingest + dual-mode), and
registers its search tools only when `.api.searchVec` exists on the GW.

### 9.2 Enrichment: two conventions on one API

The RTE supports two shapes of enrichment.

**The registration API.** The RTE starts idle. An enrichment file, or an IPC caller, registers
a function against a source table and subscribes to that table:

```q
addHeatIndex:{[data] .rte.pub[`weatherHeatIndex; select time, sym, dateTime, heatIndex:calcHeatIndex'[temp;humidity] from data]};
.rte.addEnrichment[`addHeatIndex; `weather];
.rte.addSubscription[`weather; `];
```

The source table (`weather`) is published by the FH under its final name and is persisted as
is. The enrichment **adds** a derived table (`weatherHeatIndex`) beside it. Many functions can
hang off one source, and a function can publish to any table.

**The raw/final convention.** The FH publishes to a **staging** table named `<X>Raw`. For
every `<X>Raw` whose sibling `<X>` exists in the schemas, the RTE subscribes to the raw table,
applies `.rte.enrich.<X>` if the deployment defined one (identity otherwise) and republishes
the rows to `<X>`. The enrichment **transforms in flight**: one raw table, one final table,
one optional function, no registration call.

Decision: the registration API is the primitive, and the convention is a thin default built
on it. At startup, after the enrichment file is loaded, the RTE runs `.rte.autoPairRaw[]`,
which registers the pairs it finds. Staging tables are kept out of the RDB subscription and
the end-of-day save by the catalog (their placement is the empty tier list, §9.4), not by
name matching inside the RDB.

The shipped samples demonstrate both on the energy and weather tables: the FH publishes
`energyRaw` and `.rte.enrich.energy` derives `timeWindow` in flight to produce `energy`;
`weather` is published final and the heat-index enrichment adds `weatherHeatIndex` beside it.
The unstructured sample is the DUKES energy-statistics PDF under
`samples/data/unstructured/`, chunked into `content` rows. `content` and `vectors` keep their
role names and source-neutral columns (opaque string IDs, text, vector IDs, provenance),
because those are the internal contract every adapter maps into.

### 9.3 `` `all ``: a fan-out over every registered tier

`` `all `` is defined so that the number of attached tiers is irrelevant to a caller:

- `.kxgw.query[`all; q]` with `q` a string or parse tree evaluates `q` on **every registered
  tier** and returns a dictionary keyed by tier name, in registration order. With the core
  alone that is `` `rdb`hdb! ``; with intraday-writedown attached it is `` `rdb`hdb`idb! ``.
  A caller that wants "all of today" does `raze value` or picks keys.
- `.kxgw.query[`all; tier!query]` with a dictionary evaluates each tier's own query. Keys
  must be registered tiers (an unknown key is an error); tiers not named are omitted from the
  result.
- A tier with no live connection contributes `` `error`msg!("No available <TIER>";"") `` in
  its slot instead of failing the whole call. With a variable tier set a partial answer is
  more useful than none, and the caller can test each slot for `` `error ``.
- `.kxgw.tiers[]` returns the registered tier names, so a client can discover the shape
  before asking.

There is no two-tier `` `both `` target and no positional list form: neither survives a
variable tier count. Tests assert `(key res)~.kxgw.tiers[]`, which is the property that
matters.

### 9.4 The catalog is mandatory in the core

The deployment catalog is a required file, `config/catalog.q` by default (`CATALOG_FILE`),
alongside `SCHEMA_DIR`. It is trusted executable configuration, like the schema files. The
core needs four definitions:

```q
// placement    table -> tiers that may serve it. `symbol$() marks a staging table that rides
//              the tickerplant only (the RTE consumes it; no RDB subscription, no EOD save).
// partitioned  tables written as date partitions by EOD or batch (must include `hdb).
// streaming    tables the RDB subscribes to and holds in memory (must include `rdb).
// tiers        tiers this deployment knows about. The core defines `rdb`hdb; a component
//              appends its own (intraday-writedown adds `idb) before validation runs.
.catalog.tiers:`rdb`hdb;
.catalog.placement:(!) . flip (
    (`energyRaw;        `symbol$());       / staging: FH -> TP -> RTE (.rte.enrich.energy) -> energy
    (`energy;           `rdb`hdb);
    (`weather;          `rdb`hdb);
    (`weatherHeatIndex; `rdb`hdb));        / derived by the registered heat-index enrichment
.catalog.partitioned:`energy`weather`weatherHeatIndex;
.catalog.streaming:  `energy`weather`weatherHeatIndex;
```

Components extend it from an early extension instead of editing the file. dual-mode's
`src/catalog-ext.q` sets the `content` and `vectors` keys of `.catalog.roles`, places those
two tables on `hdb`, adds them to `partitioned` and registers a validator.

Validation in `core/utils/catalog.q` runs in every process at bootstrap, after the early
extensions, and is fail-loud: the file exists; every tier used is in `.catalog.tiers`;
`partitioned` and `streaming` are subsets of the placement keys; every partitioned table is
placed on `` `hdb `` and every streaming table on `` `rdb ``; a staging table (empty tiers) is
in neither list; each partitioned table resolves to one owning writer role, and the owner of
a persisted table is a saver (§9.6); every component validator returns true. The catalog is
also checked against the schema files: every placement key has a schema and every schema
table appears in the placement. `.catalog.allowed[t;target]` is the single placement
predicate, with `` `all `` meaning "any registered tier serves it".

What the core uses it for: the RDB subscribes to `streaming` and at end of day saves the
persisted tables (`streaming inter partitioned`) when the role `rdb` owns them; the HDB adds
the virtual `date` column for `partitioned`; the GW rejects a target the table is not placed
on; the RTE treats empty-placement tables as staging.

Because the file is mandatory, the core ships `core/utils/catalog-gen.q`, which reads
`SCHEMA_DIR` and prints a catalog placing every table on every tier, with any `*Raw` table
marked staging, so the simplest deployment creates its catalog with one command.

### 9.5 Diagrams: one per component, one composed, generated from fragments

The committed diagrams are `.drawio.png` files in one sketch style: `core`, one per
component, and `composed`. They are **generated from fragments**, so a correct diagram for
any `-c` combination does not have to be drawn by hand:

- `arch/base/core.drawio` is the core diagram with **stable cell ids** (`fh`, `tp`, `rte`,
  `tplog`, `rdb`, `hdb`, `hdb-disk`, `gw`).
- Each component ships `components/<name>/arch/fragment.drawio`: the cells it adds, edges
  that may reference base ids, and modifications to base cells (relabel, restyle, move,
  resize, remove, or render as a stack of N).
- `arch/compose.sh -c <list> [-m N] [-o <name>]` merges the base and the fragments, writes
  `arch/<name>.drawio` (the editable source) and exports `arch/<name>.drawio.png` with the
  draw.io CLI. `arch/compose.sh --all` renders the core, every component and the composed
  diagram.
- `arch/compose.sh --mermaid -c <list>` prints the same topology as a Mermaid flowchart.

Fragments and the base are committed as sources. A rendered diagram is never edited by hand:
change a fragment or the base and re-run the composer. [arch/STYLE.md](arch/STYLE.md) has the
drawing conventions.

### 9.6 Storage ownership and the standalone saver

Who writes what under `HDB_DIR` is settled by these decisions:

| | Decision | Where |
| --- | --- | --- |
| D1 | The WDB is a standalone process inside intraday-writedown, not an RDB role. It recovers its own state on every start. Restarting a dead WDB process is left to supervision | `components/intraday-writedown/src/wdb.q` |
| D2 | The end-of-day hold on a query RDB is capped (`RDB_EOD_HOLD_MAX_MB`, default 1024). No second process keeps a copy of the held rows. The closing day's TP log is assumed to exist, so shedding held rows over the cap loses nothing | `src/rdb-query.q` |
| D3 | With no TP log (`-noPersist`), rows that arrive while the WDB is down are lost: one flush interval plus the downtime | `wdb.q` |
| D4 | The batch loader may write a table it does not own for closed dates only, as a delegate; never for the current day | `.part.check`, `.part.isOpen` |
| D5 | A closed day whose TP log is missing is written as a partial day with `complete=0`, visible in the closure record and the logs | `.wdb.recoverDay`, `.part.close` |
| D6 | The IDB serves the current day only | `src/idb.q` |
| D7 | The GW's `rdb` tier is the core RDB. There is no separate query RDB process and no redirect. Defaults: `RDB_EOD_HOLD_MAX_MB=1024`, `WDB_SAVER_TIMEOUT_MS=30000` | `component.env` |

**One owner per table.** Every partitioned table has exactly one owning writer role, resolved
by `.catalog.validate` into `.catalog.owners`. The core's defaults are `rdb` for the persisted
tables and `batch` for the rest. A component's `.catalog.claim` outranks them:
intraday-writedown gives the persisted tables to `wdb`, and doc-ingest gives `content` and
`vectors` to `ingest`. Two roles claiming one table is fatal in every process at start-up. A
role never writes a table it does not own: `.part.check` refuses at each write, and a commit
refuses to replace a directory whose `.owner` marker names another role. The launcher refuses
nothing here; the q processes do.

**Savers.** A persisted table reaches the HDB one way only: the role that owns it receives
the TP's stream and writes the day down. The catalog refuses a persisted table whose owner is
not a saver. The savers are `rdb`, any role that claims the `persisted` selector
(intraday-writedown's `wdb`), and a role named with `.catalog.addSaver[role]`.

**Build aside, commit by rename.** No writer creates a table directory at a live path. A date
is built under `<HDB_DIR>/stage$/<op>/` and renamed in: one rename for a new date (with empty
stubs of the other partitioned tables inside it), table by table for an existing one. Empty
tables "where missing" are stubs made the same way and never touch an existing directory. No
writer runs `.Q.chk`, and the core RDB uses in-place `.Q.dpft` only for a segmented root. The
directory names end in `$` because q's `\l` skips such entries and does not skip
dot-directories.

**The closure record.** `<HDB_DIR>/closed$/<date>` is written last and is what "this day is
saved" means. `complete=1` is a whole day; `complete=0` is a partial one with a `reason`. The
WDB's recovery, the batch delegate rule and `rotate-logs.sh` all key on it, and an empty day
gets one too (a closure record and no date directory).

**The sym file.** `<HDB_DIR>/sym` is created once, before any writer enumerates against it:
the 8-byte empty symbol list is written to a unique temp file and hard-linked into place
(`ra_ensure_sym` on every launch path, `ensure-sym.sh` in containers, `.part.ensureSym` in
each writer). It is one shared file, written with plain `.Q.en`, with no owner process.

**The saver lease.** The TP's saver registry does not survive a TP restart, so exclusivity
has a durable half: the lease under `<HDB_DIR>/lease$/` (`.part.lease.*`, `.part.guard`),
described in §6.1. The TP vouches for a lease only when it handed that generation to that
instance. A live holder the TP cannot vouch for keeps its lease until `.wdb.breakLease[]`; an
idle one is taken over after `WDB_SAVER_TIMEOUT_MS` only when its lease text has stopped
changing. `.wdb.resetDay` is refused on a WDB that is not the saver while another WDB is or
may be, and `.wdb.resetDayUnfenced` is the override. A lease that cannot be created stops the
WDB; it is never read as another saver.

**Other behaviour worth knowing.**

- The WDB claims the saver role (`.u.wdb.claim`) before it recovers anything, so a second WDB
  is refused before it can recover or merge.
- The WDB and the query RDBs never wait for the IDB. Loads are asynchronous and confirmed
  (`.idb.loadAck`), with a bounded wait.
- `RDB_EOD_HOLD_MAX_MB` is a setting of intraday-writedown, not of the core: under
  query-scaling alone a follower's hold is the failover copy of a whole day and is never
  shed.
- The metric `tp_wdb_flush_age_seconds` keeps growing while no saver is registered. It is the
  alert for a WDB that is down.
- A corrupt TP log's valid prefix is committed without the `_end` seal.
- `.catalog.claim` with selector `rest` does not take the persisted tables from `rdb`.
- An ownership refusal in the batch loader exits with status 3.

## 10. Documentation site

The repository hosts a documentation site built with **mkdocs-material** from the markdown
that lives next to the code. There is no second copy of the docs:

- `scripts/gen-docs-symlinks.sh` regenerates a gitignored `docs/` tree of symlinks to every
  `*.md` in the repository, every rendered diagram under `arch/` and `components/*/arch/`,
  and any other file a page links to. `mkdocs.yml` nav paths are therefore the repository
  layout.
- The nav has a fixed skeleton (Home, Architecture, Core, Operations, Contributing,
  Components, Samples, Reference). The Components section is generated at build time by
  `scripts/mkdocs_hooks.py` from `components/*/README.md`, titled by each README's H1 and
  ordered by the catalogue table in `components/README.md`, so adding a component never edits
  `mkdocs.yml`. `tests/test_components.py` fails when a component README would not be picked
  up.
- Every component README has a required "Value to the system" section, written for a reader
  deciding whether to attach the component, and a "Composed with" section that states what
  changes when it is combined with each other component.
- The `pages` job in `.gitlab-ci.yml` builds the site with `mkdocs build --strict` and
  publishes it from the default branch.

Local preview: `pip install -r requirements-docs.txt && ./scripts/gen-docs-symlinks.sh &&
mkdocs serve`.

## 11. Known limitations

These are limits of the design as built. The operational list, with what an operator sees and
does in each case, is in [OPERATIONS.md](OPERATIONS.md).

- **Nothing restarts a dead WDB unattended.** `monitor.sh` relaunches it when it is run, by
  hand or from cron. The WDB recovers its own state whenever it starts.
- **A live WDB cut off from a restarted TP keeps the saver role** until it stops or an
  operator calls `.wdb.breakLease[]` on the waiting WDB. This is the chosen side of a
  trade-off (§6.1).
- **The saver lease needs hard links under `HDB_DIR`.** On SMB, Azure Files and some FUSE
  mounts the WDB does not start, and there is no mode that saves without a lease.
- **The closed day is in no query tier during the end-of-day merge** with intraday-writedown,
  because the IDB serves the current day only.
- **A query RDB's memory is unbounded while the WDB is down during the day.** Only the
  end-of-day hold is capped.
- **The WDB merges in memory.** It holds one whole table of the day while it merges; there is
  no on-disk merge.
- **Without a TP log, data published while the WDB is down is lost**, and the start order
  that protects the first rows covers the WDB and the core RDB under `startup.sh` only. It
  does not cover query-scaling's replica `RDB_i`, containers, or a publisher started outside
  the launcher.
- **A core RDB without intraday-writedown does not save a day it was down for at midnight.**
  No closure record is written, so log rotation keeps that day's TP log, but nothing rebuilds
  the day.
- **intraday-writedown refuses a segmented HDB root** (`par.txt`). The core RDB alone saves
  one in place with `.Q.dpft`: no build aside, no markers, no closure record.
- **dual-mode's `content/vectorID` column is rewritten in place** by `enrich-load.q`, outside
  the build-aside path. A kill between its two files corrupts that column for the date.
- **The RDB roles are not on the shared subscriber.** The RTE and component processes use
  `core/utils/sub.q`; the core RDB, the query-role RDB and the replicas keep their own
  connect and replay code.
- **A TP restart loses enrichment for the rows published while the RTE was disconnected.**
  The RTE does not replay, because a replay would publish the day's enriched rows a second
  time.
- **The GW and the QR are single processes.** query-scaling grows workers horizontally; it is
  not end-to-end high availability.
- **No test runs a container.** The deploy packaging is checked with `docker compose config`,
  `helm lint` and `helm template`. The lease across containers and the container start order
  without a TP log are reasoned from the code, not observed.
- **The gpu end-to-end suite needs `kx.cuvs` and an NVIDIA GPU**, so it is not in CI.
