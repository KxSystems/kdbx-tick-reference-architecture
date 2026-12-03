# Components

Each directory here is a self-contained, pluggable component that attaches to the
[core](../core/README.md) through its documented hooks and extends it along one axis. A component
owns its processes, its additions to core processes (extension files), its `component.env`
fragment, scripts, tests, README and diagram fragment, and declares what it needs in
`component.q`. See [ARCHITECTURE.md](../ARCHITECTURE.md) for the contract and the full catalogue,
and [CONTRIBUTING.md](../CONTRIBUTING.md) for the step-by-step guide to writing one.

| Component | Adds | Depends on | Status |
| --- | --- | --- | --- |
| [`intraday-writedown/`](intraday-writedown/README.md) | a standalone writedown database (WDB) that flushes int-partitions every few minutes, merges them at end of day and rebuilds days it missed from the TP log; an IDB serving the flushed rows on the `idb` tier; the core RDB as a query-only RDB (the former tick-x, rebuilt on the WDB in core 1.5) | core | implemented |
| [`query-scaling/`](query-scaling/README.md) | query router, N worker triplets (QP + replica RDB/HDB), deferred-sync GW, REST adapter pool, leader failover | core | implemented |
| [`query-api/`](query-api/README.md) | validated structured query API (`.api.query`, `.api.qsql`, `.api.meta`, `.api.compareWindows`) on the GW | core | implemented |
| [`batch-ingest/`](batch-ingest/README.md) | one-shot loader of delimited files into date partitions, HDB refresh tooling | core | implemented |
| [`dual-mode/`](dual-mode/README.md) | content/vectors text contract beside the structured tables, HNSW + BM25 indexes on the HDB, `.api.searchVec/searchTokens`, offline embedding pipeline | query-api, batch-ingest | implemented |
| [`doc-ingest/`](doc-ingest/README.md) | `INGEST` listener for the NVIDIA `.rag.*` q-IPC protocol: live document inserts into today's content/vectors partitions, tokenize-on-write, writer-first index refresh | dual-mode | implemented |
| [`gpu/`](gpu/README.md) | GPU CAGRA index (`cagra0`, kx.cuvs) on designated HDBs as a second dense backend, `searchVecGpu` routing, `kx.gpu` structured-analytics benchmarks | dual-mode | implemented; CAGRA proven on an NVIDIA L4 on 2026-10-30 (harness 61/61 plain, 66/66 scaled, `reports/2026-10-30-cagra.md`) |
| [`mcp/`](mcp/README.md) | Python MCP server exposing the gateway to LLM clients: `kdbx_query`, `kdbx_meta`, `kdbx_run_q_sql_query` always, the five search tools (`kdbx_search`, `kdbx_search_tokens`, `kdbx_hybrid_search`, `kdbx_search_content`, `kdbx_list_indexes`) when `.api.searchVec` exists; every tool is gated on the capability it needs, so `kdbx_run_sql_query` is never offered against the gateway; live `kdbx://schemas`; `mcp.sh` scoped to one stack | query-api (dual-mode optional) | implemented |
| [`deploy/`](deploy/README.md) | Dockerfiles, Compose profiles, Helm chart with `components.<name>.enabled` gates, Terraform — packaging per component; not attachable with `-c` | — | implemented (lint/template/config validated; no cluster apply) |
| `_template/` | the skeleton every component starts from | — | reference |

Before composing a new deployment, run the requirements interview
(`.claude/skills/tickx-interview/SKILL.md`, `/tickx-interview` in Claude Code): it settles the
corpus, index, sizing, scaling, ingest, GPU and MCP decisions and emits the `-c` list, env
fragment and harness commands that construction starts from.

Attach components at startup:

```bash
./core/scripts/startup.sh -e .env -c <name>[,<name>...]     # or -c all (everything but deploy)
./core/scripts/monitor.sh status -e .env
./core/scripts/shutdown.sh -e .env
```

[OPERATIONS.md](../OPERATIONS.md) is the operator's guide: prerequisites per component, the
attach recipe, every process and port, what to check after startup, and the compositions that
have been run end to end.

`tests/test_components.py` checks every component against the contract (manifest fields,
dependency tree, declared environment, no legacy load paths, README title and sections,
namespaced hooks, contract version fields). The docs nav lists every `components/*/README.md`
automatically (`scripts/mkdocs_hooks.py`, in the order of the table above), so a new component
never edits `mkdocs.yml`.

## Contract version

Every manifest carries three contract-version fields (see [ARCHITECTURE.md §5.1](../ARCHITECTURE.md)):

| Field | Meaning | Checked by |
| --- | --- | --- |
| `.comp.version:"0.1.0"` | the component's own semver | `test_components.py` (semver) |
| `.comp.core:"1.0.0"` | minimum `core/VERSION` it was built against; the MAJOR must equal the core's | launcher at attach time (fail fast), `test_components.py` |
| `.comp.modules:`kx.ai` | KDB-X modules it `use`s beyond the core's own `kx.log` / `kx.rest`; only KX-shipped `kx.*` names are allowed | launcher checks each is installed under `$QHOME/mod/kx` / `~/.kx/mod/kx` (`RA_SKIP_MODULE_CHECK=1` skips), `test_components.py` cross-checks the sources |

The core exposes its version to every process as `.ra.coreVersion`. Bump `.comp.version` when
a component changes what it declares or exposes; bump `.comp.core` when it starts relying on a
newer core hook. A component whose `.comp.core` major does not match the running core is
refused by `startup.sh` with a message naming both versions. Only the major is compared:
`core/VERSION` is 1.5.0 today (1.1.0 added `.kxgw.addRoutedTarget`, 1.2.0 added
`.kxgw.queryThen`, `.kxgw.addEntryPoint`, `.rdb.fillPartitions` and the `scales` / `topology`
launcher hooks, 1.3.0 the priority election and fenced end of day, 1.4.0 the shared TP
subscriber `core/utils/sub.q`, 1.5.0 per-table storage ownership and the partition primitives
`core/utils/part.q`, all additive). The components built on 1.5 (intraday-writedown,
query-scaling, batch-ingest, doc-ingest, dual-mode) pin `.comp.core:"1.5.0"`; the others still
pin `"1.0.0"`, which the launcher accepts; a component built on `.sub.*` pins `"1.4.0"`.

## Storage ownership

Since core 1.5 every manifest also carries two ownership fields, twelve fields in all:

| Field | Meaning |
| --- | --- |
| `.comp.writers` | the writer roles the component brings: the roles of its processes that write HDB partitions; `` `symbol$() `` for none |
| `.comp.owns` | the tables those roles own, as `<role>.<selector>` symbols (`persisted`, `rest`, a key of `.catalog.roles`, or a table name); `` `symbol$() `` for none |

| Component | `.comp.writers` | `.comp.owns` | Claim at run time |
| --- | --- | --- | --- |
| intraday-writedown | `wdb` | `wdb.persisted` | `src/catalog-ext.q`: the persisted tables go to the WDB; the core RDB then owns nothing and never saves |
| batch-ingest | `batch` | `batch.rest` | none needed: the core default (every partitioned table nobody else claims) |
| doc-ingest | `ingest` | `ingest.content`, `ingest.vectors` | `src/catalog-ext.q`: the two text tables go to the INGEST listener |
| query-scaling, query-api, dual-mode, gpu, mcp, deploy | none | none | none (dual-mode's embedding loader runs as the `batch` role) |

Each partitioned table has exactly one owning role. Two roles claiming one table stops every
process at start-up; a role never writes a table it does not own, except that the `batch` role
may write another role's table for a closed date, as a delegate. With doc-ingest attached, a
batch load or an enrichment of `content` or `vectors` for the current day is therefore
refused. The rule, the on-disk markers and the per-date closure record are described in
[OPERATIONS.md](../OPERATIONS.md#storage-who-writes-what-and-when-a-day-is-saved);
[CONTRIBUTING.md §4.1](../CONTRIBUTING.md#41-a-component-that-writes-the-hdb) is the guide for
a component that writes.
