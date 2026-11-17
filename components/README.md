# Components

Each directory here is a self-contained, pluggable component that attaches to the
[core](../core/README.md) through its documented hooks and extends it along one axis. A component
owns its processes, its additions to core processes (extension files), its `component.env`
fragment, scripts, tests, README and diagram fragment, and declares what it needs in
`component.q`. See [ARCHITECTURE.md](../ARCHITECTURE.md) for the contract and the full catalogue,
and [CONTRIBUTING.md](../CONTRIBUTING.md) for the step-by-step guide to writing one.

| Component | Adds | Depends on | Status |
| --- | --- | --- | --- |
| [`intraday-writedown/`](intraday-writedown/README.md) | periodic flush to int-partitions, chained query RDB, `idb` tier (the former tick-x) | core | implemented |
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

Every manifest carries three version fields (see [ARCHITECTURE.md §5.1](../ARCHITECTURE.md)):

| Field | Meaning | Checked by |
| --- | --- | --- |
| `.comp.version:"0.1.0"` | the component's own semver | `test_components.py` (semver) |
| `.comp.core:"1.0.0"` | minimum `core/VERSION` it was built against; the MAJOR must equal the core's | launcher at attach time (fail fast), `test_components.py` |
| `.comp.modules:`kx.ai` | KDB-X modules it `use`s beyond the core's own `kx.log` / `kx.rest`; only KX-shipped `kx.*` names are allowed | launcher checks each is installed under `$QHOME/mod/kx` / `~/.kx/mod/kx` (`RA_SKIP_MODULE_CHECK=1` skips), `test_components.py` cross-checks the sources |

The core exposes its version to every process as `.ra.coreVersion`. Bump `.comp.version` when
a component changes what it declares or exposes; bump `.comp.core` when it starts relying on a
newer core hook. A component whose `.comp.core` major does not match the running core is
refused by `startup.sh` with a message naming both versions. Only the major is compared:
`core/VERSION` is 1.4.0 today (1.1.0 added `.kxgw.addRoutedTarget`, 1.2.0 added
`.kxgw.queryThen`, `.kxgw.addEntryPoint`, `.rdb.fillPartitions` and the `scales` / `topology`
launcher hooks, 1.3.0 the priority election and fenced end of day, 1.4.0 the shared TP
subscriber `core/utils/sub.q`, all additive) and every shipped manifest still pins
`.comp.core:"1.0.0"`, which the launcher accepts; a component built on `.sub.*` pins `"1.4.0"`.
