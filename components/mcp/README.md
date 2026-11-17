# MCP interface

Exposes the gateway to LLM clients as MCP tools: structured queries, table metadata and
allowlisted q-SQL over the query-api, and — when dual-mode is attached — dense, lexical and
hybrid search with the query text embedded in the server with the same model as the
enrichment pipeline. Schema discovery is live, read from the deployment catalog. The server is
a Python process (`kdb-x-mcp-server/`); nothing in q changes.

## Value to the system

An LLM assistant can only use what it can discover and call safely. The gateway already has
the right shape for that — a validated structured API, a parse-tree-allowlisted q-SQL
passthrough, a catalog that says which table lives on which tier — but it speaks q-IPC. This
component wraps it in the Model Context Protocol so any MCP client (Claude Desktop, an agent
framework, an OpenAI-compatible bridge) sees typed tools with guidance, a `kdbx://schemas`
resource built from the live catalog, and compact TOON results sized for a context window. It
adds:

- **Structured tools.** `kdbx_query` (filters, projection, aggregations, `rdb`/`hdb`/`all`
  targets with the date-filter rule enforced client-side and server-side), `kdbx_meta`,
  `kdbx_run_q_sql_query` (through `.api.qsql`, so `exec sym from energy` works and
  `exec .q.system from energy` does not).
- **Tools only when they can work.** Every tool module names the capability it needs
  (`REQUIRES_SEARCH`, `REQUIRES_SQL`, `REQUIRES_AI_LIBS`); at startup the server probes the
  gateway once for each and registers a module only when its capability is present. The search
  tools (`kdbx_search`, `kdbx_search_tokens`, `kdbx_hybrid_search`, `kdbx_search_content`,
  `kdbx_list_indexes`) need `.api.searchVec` (dual-mode attached) — and the embedding model is
  loaded only then. `kdbx_run_sql_query` needs the SQL interface (`.s.e`) on the connected
  process, which the gateway never has (it holds no data), so against this architecture it is
  absent; the raw-table similarity module (`kdbx_sim_search.py`) needs `.ai` on the connected
  process and is absent for the same reason. What the client lists is what it can call.
- **Lifecycle with the stack.** `startup.sh -c mcp` starts the server against this stack's
  gateway with the deployment's `EMBED_*` settings and waits for `/health`; `restart.sh MCP`
  restarts it and waits for `/health` again; `shutdown.sh` stops it. `mcp.sh` is the standalone
  wrapper (`start|stop|restart|status`; the action is required, no action prints the usage and exits 1). `stop` and `status` act on **this stack's** server
  only — the pid in the stack's `PROCESS_LOG_DIR/MCP.pid`, or, without a pid file, the process
  listening on the stack's `MCP_PORT` when it is this user's copy of this checkout's server
  binary — so several stacks from one checkout can be stopped and restarted independently.

Cost: a Python environment with torch and sentence-transformers (several hundred MB; `uv sync`
on first start), the model resident in the server (CPU by default, `EMBED_DEVICE=cuda` to
share a GPU), and one more port to secure. Do not attach it on a stack that must not be
reachable by anything but q-IPC.

## What it adds

| | Core + query-api | With mcp |
|---|---|---|
| Processes | q processes only | + the Python MCP server on `MCP_PORT` (not a `-procName` process) |
| Interfaces | q-IPC, REST analytics | + MCP over streamable HTTP (or stdio) |
| Tools | — | `kdbx_query`, `kdbx_meta`, `kdbx_run_q_sql_query`; + the five search tools with dual-mode (`kdbx_run_sql_query` only against a process that has `.s.e` — never the gateway) |
| Resources / prompts | — | `kdbx://schemas` (live catalog), query guidance, a table-analysis prompt |
| Configuration | — | `MCP_HOST`, `MCP_PORT`, `MCP_TRANSPORT`, `MCP_LOG_LEVEL`, `MCP_SERVER_NAME`, `MCP_TOON_OUTPUT`, `MCP_AUTOSTART`, `MCP_UV`, `EMBED_DEVICE` |

## How it attaches

| Hook | File | Effect |
|---|---|---|
| `start` / `verify` / `stop` / `restart` / `owns` / `port` | `scripts/hooks.sh` | `mcp.sh start` after the core (`MCP_AUTOSTART=1`), wait for `/health`, `mcp.sh stop` at shutdown; `restart.sh MCP` = `mcp.sh restart` + the same `/health` wait (returns 1 if it never answers) |
| composed environment | `scripts/mcp.sh` | `KDBX_DB_PORT=$GW_PORT`, `KDBX_MCP_*` from `MCP_*`, `EMBED_MODEL/EMBED_DIMS/EMBED_QUERY_PREFIX` from dual-mode's fragment, `KDBX_DB_TLS` from `TLS_MODE`; pid file and `MCP_<timestamp>.log` in `PROCESS_LOG_DIR`; `stop`/`status` scoped to that pid file and this stack's `MCP_PORT` (no pattern kill) |
| GW (read only) | `kdb-x-mcp-server/src/mcp_server` | `.api.query/qsql/meta`, `.api.tables/schema/partitionedTables`, `.catalog.placement`, `.catalog.roles`content`vectors`; with dual-mode `.api.searchVec/searchTokens/listIndexes` |

Requires `query-api` (resolved automatically); `dual-mode` is optional and detected at runtime:

```bash
./core/scripts/startup.sh -e .env -c mcp              # structured tools only
./core/scripts/startup.sh -e .env -c mcp,dual-mode    # + search tools
```

`monitor.sh` watches q processes only; `components/mcp/scripts/mcp.sh status -e .env` reports
the server, and `/health`, `/ready` and `/metrics` are served on `MCP_PORT`.

## Mechanics

**Startup.** `mcp.sh` composes the environment exactly as the lifecycle scripts do (your `-e`
file, `core.env`, the attached components' fragments), derives the server's `KDBX_*` settings
and launches `kdb-x-mcp-server/.venv/bin/mcp-server` (created by `uv sync --frozen` on the
first start). The server probes the gateway once for each capability (`.api.query` present;
`.api.searchVec` → `SEARCH`; `.s.e` → `SQL`; `.ai` → `AI_LIBS`) and registers the modules in
`src/mcp_server/tools/` whose `REQUIRES_<CAPABILITY>` flags are all satisfied (the table of
capabilities is in `tools/__init__.py`; a module naming an unknown one is refused, not
registered). The embedding model is warmed only when the search tools exist. The startup log
says, per capability, which tools will and will not be registered.

**Queries.** `kdbx_query` builds the params on the gateway (`.api.castFilterValues` casts
`where` values against the schema) and sends them back as a **direct call** of the entry point,
`(".api.query"; params)`. That shape matters under query-scaling: the gateway suspends a
client's message (`-30!`) only for a direct call of a registered entry point, so the query
runs on a worker and the gateway stays free; a wrapper lambda would be evaluated synchronously
on the gateway instead (correct, but blocking it). `kdbx_search` dispatches `.api.searchVec`
the same way; `kdbx_meta`, `kdbx_run_q_sql_query` and the other search tools already did. HDB
and `all` targets on a partitioned table must carry a `date` predicate; the client rejects the
call before the gateway does. `kdbx_run_q_sql_query` passes the string to `.api.qsql`.

**Errors.** A gateway entry point never signals: a validation failure (unknown table, column
or key, a forbidden q-SQL node, a table not placed on the target, a bad literal) is returned as
`` `error`msg!(text;"") `` and a tier or worker failure as `` `error`msg!("RDB query failed";"type") ``.
Every tool reports both — and the signal an older gateway still raises — through one helper,
`src/mcp_server/utils/errors.py`: the reply is tested for the `` `error `` key on the gateway
(the shared q envelope `ENCODE`, so a dict with that key is never encoded as rows) and the text
is classified into `error_type` `validation` (`Unknown ...`, `Missing required param`, `Invalid
target`, `Table is not available on requested target`, `Forbidden ...`, `Only select/exec ...`,
`Parse error ...`, `Invalid kdb+ literal ...`, `must include a `date` filter`), `unavailable`
(`No available <TIER>`, `QR not connected`, `No QP workers`, `Server busy`, a refused
connection), `timeout` or `runtime` (`RDB query failed: <q error>`), with a hint per class
(tool-specific where it helps). The response is always
`{"status": "error", "error_type", "message", "hint"}`. For `target="all"` a tier-keyed
result in which every tier failed is an error carrying the per-tier `errors`; one in which only
some failed is `status: success` with `partial: true`, the failed tiers under `errors` and the
answering tiers under `data`, so rows are never lost and a failure is never mistaken for rows.
A PyKX exception means a transport or gateway fault and is classified the same way.

**SQL.** KDB-X ships an SQL interface (`.s.init[]`, `~/.kx/mod/kx/sql.k_`), and the upstream
`kdbx_run_sql_query` tool runs `.s.e` on the process it is connected to. In this architecture
that process is the gateway, which holds no tables and never loads `.s`, so the tool is not
registered rather than registered and failing. Offering SQL would mean loading `.s` on the data
tiers and routing statements through the query-api — a q-side change outside this component.

**Search.** `kdbx_search` embeds the text with `EMBED_MODEL` (`EMBED_QUERY_PREFIX` empty for the
MiniLM default; set both sides together when changing models), calls `.api.searchVec`, and
returns `vectorID/date/distance` rows; `index="cagra0"` and `search_params` reach the gpu
component unchanged. `kdbx_search_tokens` tokenizes with the same tokenizer and calls
`.api.searchTokens`; `kdbx_hybrid_search` fuses both with reciprocal-rank fusion;
`kdbx_search_content` joins hits back to the content role for text and provenance.

**Schemas.** `kdbx://schemas` lists `.api.tables` with column types, the catalog placement,
the partitioned tables and the content/vectors roles (or says there is no text contract).

Run the client by hand:

```bash
cd components/mcp/kdb-x-mcp-server
MCP_TEST_URL=http://127.0.0.1:8000/mcp .venv/bin/python mcp-tests/test_client.py list
MCP_TEST_URL=http://127.0.0.1:8000/mcp .venv/bin/python mcp-tests/test_client.py suite
.venv/bin/python mcp-tests/test_client.py call kdbx_query --args '{"table":"energy","target":"rdb","aggs":{"n":["count","i"]}}'
```

## Composed with

- **query-api**: required; every structured tool ends in `.api.*`.
- **dual-mode**: enables the search tools and the model warm-up; the server's `EMBED_*` come
  from dual-mode's fragment so the two sides cannot drift within one env file.
- **gpu**: `index="cagra0"` routes to the GPU index; `search_params` are validated on the
  gateway.
- **query-scaling**: every tool dispatches a registered entry point directly (`.api.query`,
  `.api.qsql`, `.api.meta`, `.api.searchVec`, `.api.searchTokens`, `.api.listIndexes`), so the
  gateway defers each call to a worker and serves concurrent tool calls without blocking.
- **doc-ingest**: ingested chunks are searchable through the same tools after the refresh.
- **deploy**: `mcp.Dockerfile`, the Compose `mcp` profile and the chart's `mcp` block.

## Trade-offs

- The server embeds queries itself, so it needs the model weights offline
  (`prestage-models.sh`) and enough memory for torch; on a GPU host `EMBED_DEVICE=cuda` shares
  VRAM with a `cagra0` HDB.
- It is not a q process: the watchdog does not restart it (`mcp.sh status` / a process
  supervisor does), and it needs `uv`. `mcp.sh` finds the server through the pid file or the
  listener on `MCP_PORT`; with the `stdio` transport there is no listener, so a lost pid file
  means stopping the server by hand.
- No SQL: `kdbx_run_sql_query` is absent against the gateway (see **SQL** above); LLM clients
  get q-SQL through `kdbx_run_q_sql_query` and structured queries through `kdbx_query`.
- PyKX in licensed mode: the server host needs the KDB-X licence visible (`QLIC`).
- TOON output is compact but positional; set `MCP_TOON_OUTPUT=0` for clients that parse JSON.

## Testing

```bash
python3 components/mcp/tests/run_e2e.py                   # core + query-api + mcp: search tools absent
python3 components/mcp/tests/run_e2e.py --with-dual-mode  # + batch-ingest + dual-mode: search tools present
q tests/unit/run-unit.q -suite mcp -q                     # unit: manifest, capability gating, mcp.sh scoping
components/mcp/kdb-x-mcp-server/.venv/bin/python -m unittest discover \
    -s components/mcp/kdb-x-mcp-server/mcp-tests -p test_gating.py   # the Python gate alone (no q needed)
components/mcp/kdb-x-mcp-server/.venv/bin/python -m unittest discover \
    -s components/mcp/kdb-x-mcp-server/mcp-tests -p test_errors.py   # the error contract (pykx licence, no stack)
```

The e2e suite checks `/health` and `/ready`, the tool list seen by a real MCP client (search
tools present exactly when the gateway has `.api.searchVec`; `kdbx_run_sql_query` and the
raw-table similarity tools listed exactly when the gateway has `.s.e` / `.ai`, i.e. never),
the canned client suite against the sample schema (cases whose tool or table is absent are
skipped by the client), a few direct calls (`exec sym from energy` allowed, hdb without date
rejected), the live `kdbx://schemas` resource, a restart through `mcp.sh`, and — Phase 5 — two
servers from one checkout: a second one on `MCP_PORT_B` with its own env file and
`PROCESS_LOG_DIR`, `restart.sh MCP` on the first returning only once its `/health` answers and
leaving the second alone, `mcp.sh stop` on the second leaving the first serving, status/stop
without a pid file resolved through the stack's own port, and a foreign listener on the port
reported and left alone. With dual-mode and a Python that has sentence-transformers it embeds
the DUKES corpus with the real model and runs the search tools end to end.

The unit layer (`components/mcp/tests/unit/`) pins the contract in the sources — every tool
module's `REQUIRES_*` flag names a capability the registry probes, the SQL tool is gated on
`.s.e` and the raw-table module on `.ai`, `kdbx_query`/`kdbx_search` dispatch the entry point
directly, `mcp.sh` has no pattern kill and `restart.sh MCP` waits for `/health` — and runs
`mcp-tests/test_gating.py` (fake FastMCP, injected probes: which tools register under each
combination of capabilities) when the server venv exists. `errors-test.q` pins the error
contract the same way (every gateway tool goes through `utils/errors.py`, no bare
status/message dictionary left, the class table names the gateway's texts) and runs
`mcp-tests/test_errors.py`: a fake connection answers the entry points with a returned
`` `error`msg `` dictionary, a tier dictionary with some or every slot failed, a table, or the
signal an old gateway raises, and the q envelope is evaluated locally with pykx; each tool must
give the same `status`/`error_type`/`message` for the returned and the signalled form.

## Diagram

![mcp](../../arch/mcp.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c mcp`.
