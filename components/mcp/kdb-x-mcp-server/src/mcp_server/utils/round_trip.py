"""Per-tool-call round-trip timing, gated by MCP_TOOL_ROUND_TRIP_DEBUG.

Wraps the low-level MCP CallToolRequest handler, so the measured span covers
everything the server does for one tool invocation — argument validation, the
tool body (including the kdb-x round trip), result normalisation and output
validation — ending with the CallToolResult that goes back to the client.

Timings land in mcp.log at INFO so they show up at the default log level.
"""

import json
import logging
import os
from time import perf_counter

logger = logging.getLogger(__name__)

def round_trip_enabled() -> bool:
    return os.environ.get("MCP_TOOL_ROUND_TRIP_DEBUG", "0") not in ("0", "false", "False", "")


def _result_size(result) -> int:
    """Approximate wire size of a ServerResult, best-effort."""
    try:
        return len(result.root.model_dump_json(exclude_none=True))
    except Exception:
        return -1


def install_round_trip_timer(mcp) -> bool:
    """Wrap the CallToolRequest handler with a millisecond timer. No-op when off."""
    if not round_trip_enabled():
        return False

    from mcp import types

    server = mcp._mcp_server
    inner = server.request_handlers.get(types.CallToolRequest)
    if inner is None:
        logger.warning("Round-trip timer not installed: no CallToolRequest handler registered")
        return False

    async def timed_handler(req: types.CallToolRequest):
        start = perf_counter()
        try:
            result = await inner(req)
        except Exception:
            elapsed_ms = (perf_counter() - start) * 1000
            logger.info(f"ROUND_TRIP tool={req.params.name} elapsed_ms={elapsed_ms:.3f} outcome=exception")
            raise

        elapsed_ms = (perf_counter() - start) * 1000
        outcome = "error" if getattr(result.root, "isError", False) else "ok"
        try:
            request_id = server.request_context.request_id
        except Exception:
            request_id = "?"

        logger.info(
            f"ROUND_TRIP tool={req.params.name} request_id={request_id} "
            f"elapsed_ms={elapsed_ms:.3f} outcome={outcome} "
            f"result_bytes={_result_size(result)} args={_args_repr(req.params.arguments)}"
        )
        return result

    server.request_handlers[types.CallToolRequest] = timed_handler
    logger.info("Round-trip timer ENABLED (MCP_TOOL_ROUND_TRIP_DEBUG) — logging ROUND_TRIP lines per tool call")
    return True


def _args_repr(arguments, limit: int = 300) -> str:
    """Compact, truncated argument echo so a slow call can be attributed."""
    try:
        s = json.dumps(arguments or {}, default=str, separators=(",", ":"))
    except Exception:
        s = str(arguments)
    return s if len(s) <= limit else s[:limit] + "...(truncated)"
