# Tick-X Reference Architecture

A KDB-X tick system built as one hardened **core** and a set of **pluggable components**. The
core is a complete tick stack: it ingests a feed, logs it, serves today's data from memory and
history from disk, and answers queries over q-IPC and REST. Each component adds one capability
to it (intraday writedown, query scaling, a validated query API, batch loading, text and vector
search, live document ingest, GPU search, an MCP server for LLM clients) and is attached by
name when the stack starts:

```bash
./core/scripts/startup.sh                               # the core
./core/scripts/startup.sh -c intraday-writedown         # the core plus one component
./core/scripts/startup.sh -c all -m 2                   # every component, two query workers
```

A component attaches only through the core's documented hooks and never edits a core file, so
any supported combination runs from the same checkout, on macOS and Linux. The shipped samples
(energy and weather feeds, a PDF corpus) give every combination data to run on once the
prerequisites of its components are installed; replace them with your own schemas, feeds and
catalog to build your own deployment.

`-c all` includes `gpu`, which needs the `kx.cuvs` and `kx.gpu` modules, and `startup.sh` checks
for them before it starts anything. On a host without them (macOS, for one) put
`RA_SKIP_MODULE_CHECK=1` in front of the command: the stack starts with every component and
serves everything except the GPU index.

KDB-X itself, its modules and its documentation are at the
[KX Developer Center](https://developer.kx.com).

## Architecture

The core is six q processes:

![core architecture](arch/core.drawio.png)

| Process | Role |
| --- | --- |
| TP (tickerplant) | receives updates from the feedhandler, logs them, publishes them to subscribers, rolls the day at midnight |
| FH (feedhandler) | runs the publishers in `FH_ANALYTIC_DIR` on a timer |
| RTE (real-time engine) | subscribes to the TP, enriches rows, publishes derived or transformed tables back |
| RDB (realtime database) | holds today's rows in memory; saves them to the HDB at end of day |
| HDB (historical database) | serves the date partitions on disk |
| GW (gateway) | routes queries to the query tiers (`rdb`, `hdb`, and any a component adds) over q-IPC and REST |

With every component attached (`-c all -m 2`) the same core carries the processes below. The
streaming path is unchanged; the save moves to the WDB and queries go through a router to
worker triplets.

```mermaid
flowchart LR
  FH --> TP
  TP <--> RTE
  TP --> RDB
  TP --> WDB
  TP --> RDBi["RDB_i (replicas)"]
  WDB -- "flush every few minutes" --> IDB
  WDB -- "end-of-day merge" --> DISK[("HDB partitions")]
  BATCH["BATCH (one-shot loader)"] --> DISK
  INGEST -- "content, vectors" --> DISK
  DISK --- HDB
  DISK --- HDBi["HDB_i (replicas)"]
  Clients["q-IPC clients"] --> GW
  RESTGW["REST_GW_j (HTTP)"] --> GW
  MCP["MCP server (LLM clients)"] --> GW
  RAG["RAG pipeline"] --> INGEST
  GW --> QR
  QR --> QPi["QP_i (workers)"]
  QPi --> RDBi
  QPi --> IDB
  QPi --> HDBi
```

Each component's README carries its own diagram, rendered from the fragment in its `arch/`
directory. [ARCHITECTURE.md](ARCHITECTURE.md) is the design: the core, the component contract,
every component and how they compose.

## Quick start

**Prerequisites.** A licensed KDB-X runtime with `q` on `PATH` and the `kx.log`, `kx.printf`
and `kx.rest` modules under `$QPATH`; Bash 3.2 or later; Python 3 and `curl` for the tests.
Install steps for the modules are in [core/README.md](core/README.md); what each component
needs beyond that (the `kx.ai` module and a Python environment for dual-mode, `uv` for the MCP
server, a GPU host for `gpu`) is in [OPERATIONS.md](OPERATIONS.md).

**Start the core** from the repository root. With no `-e` file it uses the shipped defaults:
ports 5010 to 5016, the sample schemas and feed, runtime state under `app/`.

```bash
./core/scripts/startup.sh
./core/scripts/monitor.sh status          # [OK] / [DEAD] per process
```

**Query it** through the gateway on port 5013. The sample feed publishes one row per table
every `FH_TIMER` (60 s by default), so the first counts may be 0.

```q
h:hopen 5013
h ".kxgw.tiers[]"                                 / `rdb`hdb
h (`.kxgw.query; `rdb; "select from energy")
h (`.kxgw.query; `all; "count energy")            / one result per tier, keyed by tier
```

```bash
curl "localhost:5013/energy/meta"
curl "localhost:5013/energy/rdb?s=BLOWER78_1"
```

**Stop it.**

```bash
./core/scripts/shutdown.sh
```

**Attach components** with `-c name[,name]`. Dependencies are added for you (`-c doc-ingest`
brings `dual-mode`, `query-api` and `batch-ingest`), `-m N` sizes the components that scale,
and `-n` is a dry run that validates everything and prints what would start.

```bash
./core/scripts/startup.sh -c intraday-writedown             # TP RDB HDB FH RTE GW + IDB WDB
./core/scripts/startup.sh -c query-scaling,query-api -m 2   # two worker triplets behind a router
./core/scripts/startup.sh -c all -m 2 -n                    # dry run of every component
RA_SKIP_MODULE_CHECK=1 ./core/scripts/startup.sh -c all -m 2 -n   # the same on a host without the gpu modules
```

Every `-c all` line needs the modules of every component, `kx.cuvs` and `kx.gpu` for `gpu`
among them; without them `startup.sh` stops before it validates anything else and names the
missing module. `RA_SKIP_MODULE_CHECK=1` skips that check, and the stack then runs without the
GPU index ([OPERATIONS.md](OPERATIONS.md), "Per component").

`restart.sh <PROC>` restarts one process, `monitor.sh` relaunches anything that died, and
`shutdown.sh` stops only this stack. All of them take the same `-e` file as `startup.sh`.
[OPERATIONS.md](OPERATIONS.md) is the operator's guide: the attach recipe, every process and
port, what to check after startup, storage, the WDB, and troubleshooting.

## Components

| Component | What it adds | Requires |
| --- | --- | --- |
| [intraday-writedown](components/intraday-writedown/README.md) | A standalone writedown database (WDB) that flushes the day to disk every few minutes, merges it into the HDB at end of day and rebuilds a day it missed from the TP log; an IDB that serves the flushed rows as the `idb` tier; the RDB keeps only the rows not yet flushed | core |
| [query-scaling](components/query-scaling/README.md) | A query router, N worker triplets (query processor with its own replica RDB and HDB), a gateway that does not block on a query, a pool of REST adapters, leader election among the RDBs | core |
| [query-api](components/query-api/README.md) | A validated query surface on the gateway: `.api.query`, read-only `.api.qsql`, `.api.meta`, `.api.compareWindows` | core |
| [batch-ingest](components/batch-ingest/README.md) | A one-shot loader of delimited files into date partitions, and a tool that refreshes every running HDB | core |
| [dual-mode](components/dual-mode/README.md) | Text and embeddings stored beside the structured tables, HNSW and BM25 indexes on the HDB, `.api.searchVec` and `.api.searchTokens`, an offline embedding pipeline | query-api, batch-ingest |
| [doc-ingest](components/doc-ingest/README.md) | A listener for the NVIDIA `.rag.*` q-IPC protocol that writes documents into today's text and vector partitions as they arrive | dual-mode |
| [gpu](components/gpu/README.md) | A GPU CAGRA index (`kx.cuvs`) as a second dense-search backend, and `kx.gpu` benchmarks of structured analytics | dual-mode |
| [mcp](components/mcp/README.md) | A Python MCP server that exposes the gateway to LLM clients as tools, with live schema discovery | query-api |
| [deploy](components/deploy/README.md) | Dockerfiles, a Compose stack, a Helm chart and Terraform that package the core and the components. Not attachable with `-c` | none |

[components/README.md](components/README.md) is the catalogue, and `components/_template/` is
the skeleton a new component starts from.

## Configure it for your own data

Configuration is composed from three layers: your own file passed with `-e` (plain
`export X=value` lines, only what you change), then
[`samples/env/core.env`](samples/env/core.env) with every core default, then the
`component.env` of each attached component. A deployment supplies five things, each with a
shipped sample to copy:

| What | Setting | Sample |
| --- | --- | --- |
| Table schemas | `SCHEMA_DIR` | `samples/schemas/sample-schemas.q` |
| The deployment catalog: which tiers serve each table, which tables are streamed and partitioned, and which writer owns each one | `CATALOG_FILE` | `config/catalog.q` |
| Feed publishers | `FH_ANALYTIC_DIR` | `samples/data/fh-analytics/publish-synthetic.q` |
| Enrichments | `RTE_ENRICH_FILE` | `samples/enrichments/enrich-sample.q` |
| REST endpoints | `ANALYTIC_DIR` | `samples/analytics/` |

The catalog is required and is validated in every process before it starts. Generate a
starting point from your schemas with
`q core/utils/catalog-gen.q -schemaDir <dir> > <your catalog.q>`. Ports, data directories, log
settings, TLS and metrics are env variables too: [core/README.md](core/README.md) lists the
core's, each component README lists its own, and [samples/README.md](samples/README.md)
describes the sample material.

## Tests and CI

| Layer | Command | Needs |
| --- | --- | --- |
| Contract tests: manifests, env fragments, READMEs, hooks, the launcher | `python3 -m unittest discover -s tests` | Python 3 |
| Unit tests of the core and every component, no stack | `q tests/unit/run-unit.q -q` | q |
| End-to-end, core: a disposable stack on free ports through the lifecycle scripts | `python3 core/tests/run_e2e.py` | q, curl |
| End-to-end, one component with its dependencies | `python3 components/<name>/tests/run_e2e.py` | the component's prerequisites |
| Oracle: the fully composed stack against the dual-mode reference's recorded baselines | `python3 tests/oracle/run_oracle.py --with-mcp` | `kx.ai`, the dual-mode Python environment, `uv` |

Run the end-to-end harnesses one at a time on a host.

`.gitlab-ci.yml` runs all of this in the `test` stage:

- `contract` runs on every push and merge request, in a plain Python image with no KDB-X.
- `unit`, `e2e`, `e2e-ai` and `oracle` need KDB-X. They run on a runner tagged `kdbx` and exist
  only when the CI/CD variable `KDBX_RUNNER` is `1`. `e2e` is one job per suite (core,
  intraday-writedown, query-scaling, query-api, batch-ingest, composition); `e2e-ai` covers the
  suites that also need `kx.ai` and Python (dual-mode, doc-ingest, mcp, composition-ai).
  Setting `KDBX_RUNNER_AI` to `0` leaves out `e2e-ai` and `oracle`.
- The stack jobs run on merge requests and on the default branch, are manual on other
  branches, and run one at a time.
- `pages` in the `deploy` stage publishes the documentation site from the default branch.

The gpu end-to-end suite, image builds and cluster installs of `deploy`, and the drivers in
`tests/live/` are not in CI. [CONTRIBUTING.md](CONTRIBUTING.md) describes each layer and what
must pass before a change is merged.

## Repository layout

```
kdbx-tick-reference-architecture/
├── core/             the core tick stack: src/ (TP, RDB, HDB, FH, RTE, GW), utils/, scripts/
│                     (startup, shutdown, restart, monitor, log rotation), tests/, VERSION
├── components/       one directory per component: component.q (manifest), component.env,
│                     src/, scripts/hooks.sh, tests/, arch/fragment.drawio, README.md;
│                     _template/ is the skeleton for a new one
├── config/           catalog.q, the deployment catalog for the shipped samples
├── samples/          schemas, feed publishers, sample data, enrichments, REST analytics,
│                     env/core.env
├── tests/            contract tests (test_*.py), unit/ (runner and core suites), oracle/,
│                     ci/ (what the CI jobs run), live/ (long-running Linux drivers)
├── arch/             architecture diagrams, their sources and the composer (compose.sh)
├── scripts/          documentation-site tooling
├── mkdocs.yml, requirements-docs.txt      the documentation site
├── .gitlab-ci.yml    the test jobs and the documentation site job
└── *.md              README, ARCHITECTURE, OPERATIONS, CONTRIBUTING, IMPLEMENTATION, AGENT, CLAUDE
```

Runtime state (`app/`), test results and the generated documentation tree (`docs/`, `site/`)
are not part of the repository.

## Where to read next

| To | Read |
| --- | --- |
| Understand the design: the core, the component contract, each component, how they compose | [ARCHITECTURE.md](ARCHITECTURE.md) |
| Run a stack: prerequisites, the attach recipe, ports, storage, the WDB, troubleshooting | [OPERATIONS.md](OPERATIONS.md) |
| Learn the core: settings, the catalog, data flow, querying, extension points | [core/README.md](core/README.md) |
| Decide whether to attach a component, and how it behaves with the others | [components/README.md](components/README.md) and each component's README |
| Replace the samples with your own data | [samples/README.md](samples/README.md) |
| Write a component or change the core | [CONTRIBUTING.md](CONTRIBUTING.md) |
| Read the implementation notes | [IMPLEMENTATION.md](IMPLEMENTATION.md) |

The documentation site is built from these same files:
`pip install -r requirements-docs.txt && ./scripts/gen-docs-symlinks.sh && mkdocs serve`.

Copyright 2026 KX Systems, Inc
