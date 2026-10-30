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
- **Search tools, only when they can work.** At startup the server asks the gateway whether
  `.api.searchVec` exists; the search tools (`kdbx_search`, `kdbx_search_tokens`,
  `kdbx_hybrid_search`, `kdbx_search_content`, `kdbx_list_indexes`, `kdbx_sim_search`) are
  registered only then, and the embedding model is loaded only then. A client of a core +
  query-api stack never sees a tool that would fail.
- **Lifecycle with the stack.** `startup.sh -c mcp` starts the server against this stack's
  gateway with the deployment's `EMBED_*` settings, waits for `/health`, and `shutdown.sh`
  stops it; `mcp.sh` is the standalone wrapper (`start|stop|restart|status`).

Cost: a Python environment with torch and sentence-transformers (several hundred MB; `uv sync`
on first start), the model resident in the server (CPU by default, `EMBED_DEVICE=cuda` to
share a GPU), and one more port to secure. Do not attach it on a stack that must not be
reachable by anything but q-IPC.

## What it adds

| | Core + query-api | With mcp |
|---|---|---|
| Processes | q processes only | + the Python MCP server on `MCP_PORT` (not a `-procName` process) |
| Interfaces | q-IPC, REST analytics | + MCP over streamable HTTP (or stdio) |
| Tools | — | `kdbx_query`, `kdbx_meta`, `kdbx_run_q_sql_query`, `kdbx_run_sql_query`; + search tools with dual-mode |
| Resources / prompts | — | `kdbx://schemas` (live catalog), query guidance, a table-analysis prompt |
| Configuration | — | `MCP_HOST`, `MCP_PORT`, `MCP_TRANSPORT`, `MCP_LOG_LEVEL`, `MCP_SERVER_NAME`, `MCP_TOON_OUTPUT`, `MCP_AUTOSTART`, `MCP_UV`, `EMBED_DEVICE` |

## How it attaches

| Hook | File | Effect |
|---|---|---|
| `start` / `verify` / `stop` / `restart` / `owns` / `port` | `scripts/hooks.sh` | `mcp.sh start` after the core (`MCP_AUTOSTART=1`), wait for `/health`, `mcp.sh stop` at shutdown; `restart.sh MCP` |
| composed environment | `scripts/mcp.sh` | `KDBX_DB_PORT=$GW_PORT`, `KDBX_MCP_*` from `MCP_*`, `EMBED_MODEL/EMBED_DIMS/EMBED_QUERY_PREFIX` from dual-mode's fragment, `KDBX_DB_TLS` from `TLS_MODE`; pid file and `MCP_<timestamp>.log` in `PROCESS_LOG_DIR` |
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
first start). The server checks the gateway (`.api.query` present, `.api.searchVec` present,
SQL interface loaded), registers tools from the modules in `src/mcp_server/tools/` — skipping
those marked `REQUIRES_SEARCH` when the search API is absent — and warms the embedding model
only when the search tools exist.

**Queries.** `kdbx_query` builds the params on the gateway (`.api.castFilterValues` casts
`where` values against the schema), sends them `-8!`-serialised and runs `.api.query` as the
last expression so the gateway's deferred-sync (with query-scaling) owns the response. HDB and
`all` targets on a partitioned table must carry a `date` predicate; the client rejects the call
before the gateway does. `kdbx_run_q_sql_query` passes the string to `.api.qsql`.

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
- **query-scaling**: transparent; the deferred-sync gateway serves concurrent tool calls.
- **doc-ingest**: ingested chunks are searchable through the same tools after the refresh.
- **deploy**: `mcp.Dockerfile`, the Compose `mcp` profile and the chart's `mcp` block.

## Trade-offs

- The server embeds queries itself, so it needs the model weights offline
  (`prestage-models.sh`) and enough memory for torch; on a GPU host `EMBED_DEVICE=cuda` shares
  VRAM with a `cagra0` HDB.
- It is not a q process: the watchdog does not restart it (`mcp.sh status` / a process
  supervisor does), and it needs `uv`.
- PyKX in licensed mode: the server host needs the KDB-X licence visible (`QLIC`).
- TOON output is compact but positional; set `MCP_TOON_OUTPUT=0` for clients that parse JSON.

## Testing

```bash
python3 components/mcp/tests/run_e2e.py                   # core + query-api + mcp: search tools absent
python3 components/mcp/tests/run_e2e.py --with-dual-mode  # + batch-ingest + dual-mode: search tools present
```

The suite checks `/health` and `/ready`, the tool list seen by a real MCP client (search tools
present exactly when the gateway has `.api.searchVec`), the canned client suite against the
sample schema (cases whose tool or table is absent are skipped by the client), a few direct
calls (`exec sym from energy` allowed, hdb without date rejected), the live `kdbx://schemas`
resource, and a restart through `mcp.sh`. With dual-mode and a Python that has
sentence-transformers it embeds the DUKES corpus with the real model and runs the search
tools end to end.

## Diagram

![mcp](../../arch/mcp.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c mcp`.
