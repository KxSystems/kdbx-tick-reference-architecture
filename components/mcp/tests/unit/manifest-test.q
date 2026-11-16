// components/mcp/tests/unit/manifest-test.q — the mcp component's q-side contract. The MCP
// server is Python (kdb-x-mcp-server/), so the component's q surface is its manifest, its env
// fragment and the lifecycle scripts the hooks drive: this suite pins that the manifest declares
// no q process and depends on query-api, that every declared MCP_* variable is exported by
// component.env with a default, that scripts/mcp.sh derives the KDBX_* server settings from the
// composed environment, and that the Python project is where the manifest says it is.
// Run through: q tests/unit/run-unit.q -suite mcp -q
root:.ut.home,"/components/mcp";
rd:{[f] read0 hsym `$root,"/",f};
field:{[ls;f] l:first ls where ls like ".comp.",f,":*"; value (1+l?":")_(-1_l)};   / manifest value by field (no hyphenated symbols here)
mf:rd "component.q";
env:trim each rd "component.env";
exports:env where env like "export *";
exportNames:`${(x?"=")#x} each 7_/:exports;

.ut.feature "manifest";
.ut.match["name"; {field[mf;"name"]}; `mcp];
.ut.true["requires query-api (the tools call .api.*)"; {any mf like ".comp.requires:enlist `query-api;"}];
.ut.match["no q process, nothing overridden, nothing extended"; {field[mf;] each ("processes";"overrides";"extends")}; 3#enlist `symbol$()];
.ut.match["no tiers, no KDB-X modules"; {field[mf;] each ("tiers";"modules")}; 2#enlist `symbol$()];
.ut.match["env declares the MCP_* settings and EMBED_DEVICE"; {field[mf;"env"]}; `MCP_HOST`MCP_PORT`MCP_TRANSPORT`MCP_LOG_LEVEL`MCP_SERVER_NAME`MCP_TOON_OUTPUT`MCP_AUTOSTART`MCP_UV`EMBED_DEVICE];
.ut.match["core contract major 1"; {first "." vs field[mf;"core"]}; enlist "1"];

.ut.feature "component.env";
.ut.match["every declared variable is exported"; {field[mf;"env"] except exportNames}; `symbol$()];
.ut.match["nothing undeclared is exported"; {exportNames except field[mf;"env"]}; `symbol$()];
.ut.true["every export fills a gap only (${VAR:-default} or ${VAR-default})"; {all {.ut.like[x; "export *=\"${*}\"*"]} each exports}];
.ut.true["the transport default is one the server accepts"; {any exports like "export MCP_TRANSPORT=\"${MCP_TRANSPORT:-streamable-http}\"*"}];
.ut.true["the port default is numeric"; {l:first exports where exports like "export MCP_PORT=*"; v:(2+first l ss ":-")_l; not null "J"$(v?"}")#v}];
.ut.true["EMBED_DEVICE keeps an explicit empty value (auto) rather than overriding it"; {any exports like "export EMBED_DEVICE=\"${EMBED_DEVICE-cpu}\"*"}];

.ut.feature "scripts and server";
.ut.true["scripts/mcp.sh exists"; {not ()~key hsym `$root,"/scripts/mcp.sh"}];
.ut.true["scripts/hooks.sh exists (the lifecycle hooks drive mcp.sh)"; {not ()~key hsym `$root,"/scripts/hooks.sh"}];
.ut.true["mcp.sh derives the server's DB port from the gateway port"; {any .ut.like[;"*KDBX_DB_PORT*GW_PORT*"] each rd "scripts/mcp.sh"}];
.ut.true["mcp.sh passes the MCP_* settings through as KDBX_MCP_*"; {any .ut.like[;"*KDBX_MCP_*MCP_*"] each rd "scripts/mcp.sh"}];
.ut.true["the Python project is vendored at kdb-x-mcp-server/"; {all not ()~/:key each hsym each `$(root,"/kdb-x-mcp-server/"),/:("pyproject.toml";"src/mcp_server")}];
.ut.true["the README documents the search tools gate on dual-mode"; {any (rd "README.md") like "*dual-mode*"}];
