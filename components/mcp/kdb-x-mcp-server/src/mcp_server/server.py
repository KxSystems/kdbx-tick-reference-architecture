import os
import sys
import logging
import socket

# Load .env into os.environ early — pykx reads its TLS config (SSL_CA_CERT_FILE,
# SSL_CERT_FILE, SSL_KEY_FILE, SSL_VERIFY_SERVER) via getenv at the q-runtime
# level. pydantic-settings reads the same .env into Settings objects but does
# NOT propagate to os.environ, so we need this explicit step to make TLS env
# vars visible to pykx. Must run before any pykx import.
from dotenv import load_dotenv
load_dotenv()

# deliberately after load_dotenv(): these modules import pykx, which reads its TLS env at import
from packaging import version  # noqa: E402
from mcp.server.fastmcp import FastMCP  # noqa: E402
from mcp_server.utils.logging import setup_logging  # noqa: E402
from mcp_server.settings import AppSettings  # noqa: E402
from mcp_server.tools import register_tools  # noqa: E402
from mcp_server.prompts import register_prompts  # noqa: E402
from mcp_server.resources import register_resources  # noqa: E402

# Ensure pykx throws error on import if license is not valid
os.environ["PYKX_LICENSED"] = "true"

KDBX_INSTRUCTIONS = """\
You are a data assistant for the KDBX KDB-X platform: a realtime (RDB) and \
historical (HDB) kdb+ database queried through these MCP tools. Answer questions \
by calling the tools, then summarise the result for the user.

Workflow — follow in order:
1. The KDBX schema (tables, columns, indexes) is available via the kdbx://schemas \
resource. Use those EXACT table and column names. Do not guess names.
2. To return data, call kdbx_query. For "how many"/totals/averages set `aggs` \
(compute in the DB); otherwise set a small `limit` (10-20 rows).
3. ALWAYS include a `date` predicate in `where`, listed first, for the \
date-partitioned tables identified by the live catalog when target is "hdb" or "all" \
— e.g. where={"date": "2026.04.17"} or where={"date": {"within": \
["2026.04.01","2026.04.30"]}}. Without it the query is rejected. The RDB \
(target="rdb") is not partitioned and needs no date.
4. Never fetch thousands of rows to eyeball them, and never set include_heavy \
(raw vectors/tokens) — both overflow the context window.
5. If the user is vague about dates ("recently", "a day in 2026"), ask for a date range or use an explicit user-approved default.

Tool results may arrive as compact TOON: a header line `name[N]{col1,col2,...}:` \
then N indented rows, one comma-separated record per line. Read values \
positionally against the header columns."""

# Global flag to track AI Libs availability
_ai_libs_available = False

def set_ai_libs_available(available: bool):
    global _ai_libs_available
    _ai_libs_available = available

def is_ai_libs_available() -> bool:
    return _ai_libs_available

# Whether the gateway exposes the dual-mode search API (.api.searchVec); search tools are
# registered only when it does
_search_available = False

def set_search_available(available: bool):
    global _search_available
    _search_available = available

def is_search_available() -> bool:
    return _search_available

# Whether the connected process has the SQL interface (.s.e); kdbx_run_sql_query is registered
# only when it does. The reference architecture's gateway never has it (it holds no data), so
# the tool is absent there by design — see the capability table in tools/__init__.py.
_sql_available = False

def set_sql_available(available: bool):
    global _sql_available
    _sql_available = available

def is_sql_available() -> bool:
    return _sql_available

class McpServer:

    def __init__(self, config: AppSettings):
        self.logger = logging.getLogger(__name__)

        self.db_config = config.db
        self.logger.info(f"KDBConfig: {self.db_config=}")

        self.mcp_config = config.mcp
        self.logger.info(f"ServerConfig: {self.mcp_config=}")

        # Initialize server
        self.mcp = FastMCP(
            self.mcp_config.server_name,
            port=self.mcp_config.port,
            host=self.mcp_config.host,
            instructions=KDBX_INSTRUCTIONS,
        )

        self._check_port_availability()
        self._check_kdb_connection()
        self._register_tools()
        self._register_prompts()
        self._register_resources()
        self._install_round_trip_timer()
        self._register_health_routes()
        self._install_tool_metrics()
        if is_ai_libs_available():
            self._preload_embedding_models()
        if is_search_available():
            self._warm_kdbx_shared_model()

    def _check_port_availability(self):
        """Check if the configured mcp-port is available for HTTP transports."""
        if self.mcp_config.transport in ["streamable-http"]:
            try:
                with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                    sock.bind((self.mcp_config.host, self.mcp_config.port))
                self.logger.info(
                    f"KDB-X MCP port availability check: SUCCESS - {self.mcp_config.host}:{self.mcp_config.port} is available"
                )
            except OSError:
                self.logger.error(f"KDB-X MCP port {self.mcp_config.port} is already in use on {self.mcp_config.host}")
                self.logger.error("Solutions:")
                self.logger.error(f"  - Try a different port: --mcp.port {self.mcp_config.port + 1}")
                self.logger.error(f"  - Stop the service using port {self.mcp_config.port}")
                sys.exit(1)

    def _check_kdb_connection(self):
        """Check if KDB-X service is reachable and accessible."""
        try:
            import pykx as kx
            from pykx.exceptions import QError
        except Exception as e:
            self.logger.error(f"Failed to import pykx: {e}")
            self.logger.error("KDB-X Python is required to connect to KDB-X. Please ensure you have a valid license.")
            self.logger.error("Set the QLIC environment variable to point to your license directory.")
            sys.exit(1)

        try:
            conn = kx.SyncQConnection(
                host=self.db_config.host,
                port=self.db_config.port,
                username=self.db_config.username,
                password=self.db_config.password.get_secret_value(),
                timeout=self.db_config.timeout,
                tls=self.db_config.tls,

            )
            try:
                kdb_version = conn('.z.v`version').py().decode('utf-8')
                kdb_type = "KDB-X"
            except (QError, AttributeError):
                kdb_version = str(conn('.z.K').py())
                kdb_type = "KDB+"

            self.logger.info(f"KDB-X connectivity check with 'tls={self.db_config.tls}': SUCCESS - {self.db_config.host}:{self.db_config.port} is accessible. You are running {kdb_type} version: {kdb_version}")

            # The SQL tool runs .s.e on the connected process: registered only when .s.e exists
            # there (a gateway holds no data and never loads it; the tool is absent by design)
            sql_available = bool(conn('@[{100h=type get `.s.e};(::);{0b}]').py())
            if not sql_available:
                self.logger.warning("KDB-X SQL interface check: NOT LOADED - .s.e is absent on the connected process; kdbx_run_sql_query will NOT be registered (on a gateway this is expected)")
            else:
                self.logger.info("KDB-X SQL interface check: SUCCESS - .s.e is available; kdbx_run_sql_query will be registered")
            set_sql_available(sql_available)

            if conn('@[{100h=type get `.api.query};(::);{0b}]').py():
                self.logger.info("KDBX API layer check: SUCCESS - .api.query is available (looks like a GW process)")
            else:
                self.logger.warning("KDBX API layer check: NOT LOADED - kdbx_query tool will be unavailable. Point the MCP server at GW (KDBX_DB_PORT=$GW_PORT) to enable it.")

            # Search tools need the dual-mode component on the gateway (.api.searchVec etc.);
            # without it they are not registered at all, so an LLM client never sees them.
            search_available = bool(conn('@[{100h=type get `.api.searchVec};(::);{0b}]').py())
            if search_available:
                self.logger.info("KDBX search API check: SUCCESS - .api.searchVec is available (dual-mode attached); search tools will be registered")
            else:
                self.logger.warning("KDBX search API check: NOT LOADED - .api.searchVec is absent (attach the dual-mode component); search tools (kdbx_search, kdbx_search_tokens, kdbx_hybrid_search, kdbx_search_content, kdbx_list_indexes) will NOT be registered")
            set_search_available(search_available)

            # check if AI libs are loaded on KDB-X service
            ai_libs_available = conn('@[{2< count .ai};(::);{0b}]').py()
            if not ai_libs_available:

                # check if KDB-X version supports loading AI libs as a module
                if kdb_type == "KDB-X" and version.parse(kdb_version) < version.parse("0.1.2"):
                    self.logger.warning("KDB-X AI Libs check: NOT AVAILABLE - AI-powered tools (kdbx_similarity_search, kdbx_raw_hybrid_search) will be disabled.")
                    self.logger.warning(f"To use AI tools, you need at least KDB-X version '0.1.2'. Your version is '{kdb_version}'. Please update to the latest KDB-X version.")
                elif kdb_type == "KDB+":
                    self.logger.warning("KDB-X AI Libs check: NOT AVAILABLE - AI-powered tools (kdbx_similarity_search, kdbx_raw_hybrid_search) are only available in KDB-X.")
                else:
                    self.logger.warning("KDB-X AI Libs check: NOT LOADED - AI-powered tools (kdbx_similarity_search, kdbx_raw_hybrid_search) will be disabled.")
                    self.logger.warning(r"To enable AI tools, load the KDB-X AI libraries by running: .ai:use`kx.ai in your KDB-X Session and then restart the MCP server")
            else:
                self.logger.info("KDB-X AI Libs check: SUCCESS - AI Libs are loaded, AI tools will be available")

            set_ai_libs_available(ai_libs_available)
            conn.close()

        except QError as e:
            self.logger.error(f"KDB-X self.connectivity check with 'tls={self.db_config.tls}': FAILED - {self.db_config.host}:{self.db_config.port} ({e})")

            if "Connection refused" in str(e):
                self.logger.error(f"Verify KDB-X service is running and accessible on {self.db_config.host}:{self.db_config.port}")

            if "invalid username/password" in str(e):
                self.logger.error("Verify your KDBX_DB_USERNAME and KDBX_DB_PASSWORD are correct")

            self.logger.error("KDB-X MCP server cannot function without connection to a KDB-X database. Exiting...")
            sys.exit(1)

    def _register_tools(self):
        try:
            registered_tools = register_tools(self.mcp)
            self.logger.info(f"Successfully registered {len(registered_tools)} tools")

            for tool_name in registered_tools:
                self.logger.debug(f"Registered tool: {tool_name}")

        except Exception as e:
            self.logger.error(f"Failed to register tools: {e}")
            raise

    def _register_prompts(self):
        try:
            registered_prompts = register_prompts(self.mcp)
            self.logger.info(f"Successfully registered {len(registered_prompts)} prompts")

            for prompt_name in registered_prompts:
                self.logger.debug(f"Registered prompt: {prompt_name}")

        except Exception as e:
            self.logger.error(f"Failed to register prompts: {e}")
            raise

    def _register_resources(self):
        try:
            registered_resources = register_resources(self.mcp)
            self.logger.info(f"Successfully registered {len(registered_resources)} resources")

            for resource_name in registered_resources:
                self.logger.debug(f"Registered resource: {resource_name}")

        except Exception as e:
            self.logger.error(f"Failed to register resources: {e}")
            raise

    def _install_round_trip_timer(self):
        """Optional per-tool-call round-trip timing (MCP_TOOL_ROUND_TRIP_DEBUG)."""
        try:
            from mcp_server.utils.round_trip import install_round_trip_timer
            install_round_trip_timer(self.mcp)
        except Exception as e:
            self.logger.warning(f"Failed to install round-trip timer: {e}")

    def _register_health_routes(self):
        """/health, /ready, /healthz and /metrics on the MCP server's own port.

        Not fatal if it fails: the MCP tool surface is the product, and losing
        the probe endpoints should degrade observability rather than take the
        server down. It does mean a k8s readinessProbe would then fail the pod,
        which is the correct outcome — but only after the tools were genuinely
        unavailable to register.
        """
        try:
            from mcp_server.utils.health import register_health_routes
            if register_health_routes(self.mcp, self.db_config):
                self.logger.info(
                    "Health routes registered: /health (liveness), /ready + /healthz "
                    "(readiness: gateway reachable AND embedder resident), /metrics"
                )
        except Exception as e:
            self.logger.warning(f"Failed to register health routes: {e}")

    def _install_tool_metrics(self):
        """Always-on tool-call counters and a latency histogram.

        Distinct from the round-trip timer above, which is a debug LOG behind an
        env flag. This is the scrapeable counterpart and wraps the same handler,
        so the two compose.
        """
        try:
            from mcp_server.utils.health import install_tool_metrics
            install_tool_metrics(self.mcp)
        except Exception as e:
            self.logger.warning(f"Failed to install tool metrics: {e}")

    def _preload_embedding_models(self):
        """Preload embedding models to avoid first-request delays."""
        try:
            import asyncio
            from mcp_server.utils.embeddings import preload_models_from_config

            # Run the async preload function
            loop = asyncio.new_event_loop()
            asyncio.set_event_loop(loop)
            try:
                loop.run_until_complete(preload_models_from_config(self.db_config.embedding_csv_path))
                self.logger.info("Embedding models preloaded successfully")
            finally:
                loop.close()

        except Exception as e:
            self.logger.warning(f"Failed to preload embedding models: {e}")
            self.logger.warning("Models will be loaded on first use, which may cause delays")

    def _warm_kdbx_shared_model(self):
        """Warm the local dense model kdbx_search uses — independent of server-side .ai."""
        try:
            from mcp_server.utils.embeddings import warm_kdbx_shared_model
            warm_kdbx_shared_model()
        except Exception as e:
            self.logger.warning(f"Failed to warm KDBX shared model: {e}")
            self.logger.warning("Model will be loaded on first search, which may cause a delay")

    def run(self):
        """Start the MCP server."""
        try:
            self.logger.info(f"Starting {self.mcp_config.server_name} MCP Server with {self.mcp_config.transport} transport")
            self.mcp.run(transport=self.mcp_config.transport)
        except KeyboardInterrupt:
            self.logger.info("Server shutdown requested")
        except Exception as e:
            self.logger.error(f"Server error: {e}")
            raise
        finally:
            self.logger.info("Server stopped")


app_settings = AppSettings()


def main():
    """Main entry point for the KDB-X MCP Server."""

    # Setup logging with configured level
    setup_logging(app_settings.mcp.log_level)

    server = McpServer(app_settings)
    server.run()
