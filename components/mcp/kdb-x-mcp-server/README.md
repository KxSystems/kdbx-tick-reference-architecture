# KDB-X MCP server

The Python MCP server behind the [mcp component](../README.md). It calls the gateway's
structured API (`.api.query`, `.api.qsql`, `.api.meta`) and, when the gateway exposes the
dual-mode search API (`.api.searchVec`), the search tools — embedding query text locally with
the same model as the enrichment pipeline. The lifecycle wrapper runs it for an attached stack:

```bash
./core/scripts/startup.sh -e .env -c mcp              # starts the server (MCP_AUTOSTART=1)
./components/mcp/scripts/mcp.sh status -e .env
./components/mcp/scripts/mcp.sh restart -e .env
```

To run it by hand from this directory (Python 3.11–3.13, `uv`):

```bash
cp sample_env .env       # KDBX_DB_PORT = the gateway port, EMBED_* = the dual-mode settings
uv sync --frozen
uv run mcp-server
```

| Tool | Purpose | Needs |
| --- | --- | --- |
| kdbx_query | Structured filters, projection and aggregations through `.api.query` | query-api |
| kdbx_meta | Table schema (and index metadata when available) | query-api |
| kdbx_run_q_sql_query | Allowlisted q-SQL through `.api.qsql` | query-api |
| kdbx_run_sql_query | SQL for a backend with `.s.e` loaded | a SQL-enabled backend |
| kdbx_list_indexes | Indexes advertised by the HDB | dual-mode |
| kdbx_search | Embed text locally, dense search (`hnsw0`, or `cagra0` with the gpu component) | dual-mode |
| kdbx_search_tokens | Tokenize locally, BM25 search | dual-mode |
| kdbx_hybrid_search | Reciprocal-rank fusion of the two | dual-mode |
| kdbx_search_content | Dense hits joined back to the content role (text, provenance) | dual-mode |
| `kdbx_sim_search.py` module (`kdbx_similarity_search`, raw-table `kdbx_raw_hybrid_search`) | `.ai.flat.search` on the connected process | a direct `.ai` backend (never the gateway) |

Each module is registered only when the capability its `REQUIRES_<CAP>` flag names is present
on the connected process (`SEARCH` = `.api.searchVec`, `SQL` = `.s.e`, `AI_LIBS` = `.ai`; the
table is `src/mcp_server/tools/__init__.py`), so against this architecture's gateway the
search tools appear with dual-mode and `kdbx_run_sql_query` and the raw-table module never do.
The `kdbx://schemas` resource is read live from the deployment catalog (`.catalog.roles` for
the content/vectors roles). The [query guidance](src/mcp_server/resources/kdbx_query_guidance.txt)
describes arguments, result shapes and errors; `target` is `rdb`, `hdb` or `all` (every
registered tier). Tools are discovered from the modules in `src/mcp_server/tools/`. Every tool
reports a failure as `{"status": "error", "error_type", "message", "hint"}` through
`src/mcp_server/utils/errors.py`, whether the gateway returned its `` `error`msg `` dictionary
or (an older gateway) signalled it: `error_type` is `validation`, `unavailable`, `timeout` or
`runtime` (`config` for the server's own embedding settings). With `target="all"`, every tier
failing is an error with per-tier `errors`; some tiers failing is `status: success` with
`partial: true`, `errors` for the failed tiers and `data` for the rest.

`mcp-tests/test_client.py` exercises a live server (`list`, `call`, `suite`, `qsuite`,
`accuracy`, `chat`); its canned suite skips the cases whose tool or table is not on the
connected gateway. `mcp-tests/test_gating.py` (capability gating) and `mcp-tests/test_errors.py`
(the error contract, with a fake gateway connection) need no server. `mcp-clients/nim_bridge.py` is an optional OpenAI-compatible bridge; supply
its endpoint and credentials locally.
