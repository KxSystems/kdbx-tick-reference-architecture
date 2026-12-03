// components/mcp/component.q — manifest (pure data, one definition per line)
//
// MCP interface: a Python MCP server (kdb-x-mcp-server/) that exposes the gateway to LLM clients
// as tools — kdbx_query / kdbx_meta / kdbx_run_q_sql_query over the structured API, and the
// search tools (kdbx_search, kdbx_search_tokens, kdbx_hybrid_search, kdbx_search_content,
// kdbx_list_indexes) only when the gateway exposes .api.searchVec (dual-mode attached) — with a
// live kdbx://schemas resource read from the deployment catalog. It embeds query text locally
// with the same model as the enrichment pipeline. Not a q process: the lifecycle hooks drive
// scripts/mcp.sh. Nothing in q changes.
.comp.name:`mcp;
.comp.requires:enlist `query-api;
.comp.processes:`symbol$();
.comp.overrides:`symbol$();
.comp.extends:`symbol$();
.comp.env:`MCP_HOST`MCP_PORT`MCP_TRANSPORT`MCP_LOG_LEVEL`MCP_SERVER_NAME`MCP_TOON_OUTPUT`MCP_AUTOSTART`MCP_UV`EMBED_DEVICE;
.comp.tiers:`symbol$();
.comp.version:"0.1.0";
.comp.core:"1.0.0";
.comp.modules:`symbol$();
.comp.writers:`symbol$();
.comp.owns:`symbol$();
