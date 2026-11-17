
import logging
import importlib
from typing import Callable, Dict, List, Optional
from pathlib import Path
from mcp.server.fastmcp import FastMCP

logger = logging.getLogger(__name__)

# Capability gating. A tool module declares what the connected process must provide with
# module-level flags REQUIRES_<CAPABILITY> = True; the module is registered only when every
# capability it names was found by server._check_kdb_connection, so an MCP client never sees a
# tool that cannot work on this gateway. Known capabilities:
#   SEARCH   .api.searchVec on the gateway (the dual-mode component is attached)
#   SQL      the SQL interface (.s.e) on the connected process — never the case on the GW,
#            which holds no data; see components/mcp/README.md
#   AI_LIBS  the KDB-X AI libraries (.ai) on the connected process (raw-table similarity search)
# A module that names a capability this table does not know is NOT registered (and logged as
# an error): a typo must fail loud, not hand the client a broken tool.
REQUIRES_PREFIX = 'REQUIRES_'


def _capability_probes() -> Dict[str, Callable[[], bool]]:
    from mcp_server import server
    return {
        'SEARCH': server.is_search_available,
        'SQL': server.is_sql_available,
        'AI_LIBS': server.is_ai_libs_available,
    }


def required_capabilities(module) -> List[str]:
    """The capabilities a tool module declares (REQUIRES_X = True), sorted."""
    return sorted(name[len(REQUIRES_PREFIX):] for name in dir(module)
                  if name.startswith(REQUIRES_PREFIX) and getattr(module, name) is True)


def missing_capabilities(module, probes: Optional[Dict[str, Callable[[], bool]]] = None) -> List[str]:
    """The declared capabilities the connected process lacks; an unknown name counts as missing
    (reported as 'X (unknown capability)')."""
    probes = _capability_probes() if probes is None else probes
    missing = []
    for cap in required_capabilities(module):
        probe = probes.get(cap)
        if probe is None:
            missing.append(f'{cap} (unknown capability)')
        elif not probe():
            missing.append(cap)
    return missing


def _discover_tool_modules() -> List[str]:
    tools_dir = Path(__file__).parent

    tool_modules = []
    for file_path in tools_dir.glob("*.py"):
        # Name tools with a leading _ to disable them
        if file_path.name != "__init__.py" and not file_path.name.startswith('_'):
            module_name = file_path.stem
            tool_modules.append(module_name)

    return sorted(tool_modules)


def register_tools(mcp_server: FastMCP, probes: Optional[Dict[str, Callable[[], bool]]] = None) -> List[str]:
    """Register every tool module whose declared capabilities the connected process has.

    `probes` overrides the capability table (tests); the default asks mcp_server.server.
    """
    registered_tools = []
    failed_modules = []
    skipped_modules = []

    logger.info(("=" * 30, "Starting tool registration process", "=" * 30))

    tool_modules = _discover_tool_modules()
    logger.info(f"Discovered tool modules: {tool_modules}")

    if not tool_modules:
        logger.warning("No tool modules found in tools directory")
        return registered_tools

    for module_name in tool_modules:
        try:
            logger.info(f"Processing module: {module_name}")

            # Import the module dynamically
            module = importlib.import_module(f'.{module_name}', package=__name__)

            missing = missing_capabilities(module, probes)
            if missing:
                unknown = [m for m in missing if m.endswith('(unknown capability)')]
                if unknown:
                    logger.error(f"Module '{module_name}' declares {unknown}: not a capability this server probes; the module is NOT registered")
                    failed_modules.append(module_name)
                else:
                    logger.info(f"Skipping module '{module_name}': the connected process lacks {missing}")
                    skipped_modules.append(module_name)
                continue

            # Register tools from this module
            register_func = getattr(module, 'register_tools')
            tools = register_func(mcp_server)

            if tools:
                tools_list = tools if isinstance(tools, list) else [tools]
                for tool in tools_list:
                    if tool in registered_tools:
                        # FastMCP keeps the first registration, so a repeated name is one tool, not two
                        logger.error(f"Duplicate tool name '{tool}' from module '{module_name}': already registered; not counted twice")
                        continue
                    registered_tools.append(tool)
                    logger.info(f"Registered tool: '{tool}' from module '{module_name}'")
            else:
                logger.warning(f"Module '{module_name}' returned no tools")
                skipped_modules.append(module_name)

        except ImportError as e:
            logger.error(f"Failed to import module '{module_name}': {e}")
            failed_modules.append(module_name)
        except Exception as e:
            logger.error(f"Error processing module '{module_name}': {e}")
            failed_modules.append(module_name)

    logger.info(("=" * 30, "Tools registration summary", "=" * 30))
    logger.info(f"Successfully registered: {len(registered_tools)} tools")
    logger.info(f"Failed modules: {len(failed_modules)} - {failed_modules}")
    logger.info(f"Skipped modules: {len(skipped_modules)} - {skipped_modules}")

    if registered_tools:
        logger.info(f"Registered tools: {registered_tools}")

    logger.info("=" * 60)

    return registered_tools

def get_available_tools() -> List[str]:
    return _discover_tool_modules()
