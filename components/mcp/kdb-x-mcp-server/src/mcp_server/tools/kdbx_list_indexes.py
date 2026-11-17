import json
import logging
from typing import Any, Dict

import pykx as kx

from mcp_server.utils.kdbx import async_kdbx_connection
from mcp_server.utils.toon import render_tool_output
from mcp_server.utils.errors import REASON_Q, error_response, exception_response

logger = logging.getLogger(__name__)
REQUIRES_SEARCH = True   # registered only when .api.searchVec exists on the gateway (dual-mode)


# .api.listIndexes returns a regular (98h) table — either the listing or
# (if the GW errored before reaching the HDB) the standard `error/msg dict.
# q's `and` is not short-circuit, so `(99h=type r) and `error in key r`
# evaluates `key r` on a regular (98h) table and signals 'type. Use nested
# $[] to guard the `key r` access behind the type check.
_ENCODE = """
{[r]
 $[99h=type r;
   $[`error in key r;
     `ok`message!(0b; (__REASON__) r);
     `ok`data!(1b; .j.j r)];
   `ok`data!(1b; .j.j r)]}
""".replace("__REASON__", REASON_Q)


async def kdbx_list_indexes_impl() -> Dict[str, Any]:
    try:
        async with async_kdbx_connection() as conn:
            result = await conn('.api.listIndexes', kx.q('()!()'))
            encoded = await conn(_ENCODE, result)

        if not bool(encoded['ok']):
            msg = encoded['message']
            msg_str = msg.decode('utf-8') if isinstance(msg, (bytes, bytearray)) else str(msg)
            return error_response(msg_str)

        data_py = encoded['data'].py()
        data_str = data_py.decode('utf-8') if isinstance(data_py, (bytes, bytearray)) else str(data_py)
        rows = json.loads(data_str)
        return {"status": "success", "indexes": rows, "count": len(rows)}

    except Exception as e:
        logger.error(f"kdbx_list_indexes failed: {e}")
        return exception_response(e)


def register_tools(mcp_server):
    # structured_output=False → FastMCP puts the returned string verbatim in
    # the response content, so every consumer gets the compact TOON rendering.
    @mcp_server.tool(structured_output=False)
    async def kdbx_list_indexes() -> str:
        """
        List the search indexes registered on the KDBX HDB.

        Returns one row per in-memory index (HNSW over vectors.denseVector,
        BM25 over vectors.tokens) with metadata the caller needs to drive
        `kdbx_search` and `kdbx_hybrid_search` — no need to hardcode names
        like `hnsw0`.

        Routes MCP → GW → QR → QP → HDB → .hdb.indexList. The HDB is the
        source of truth: an index only shows up here if it actually loaded
        (i.e. BUILD_INDEX=1 on the HDB process and the relevant vectors
        rows are present).

        Returns:
            {"status": "success", "indexes": [
                {"table": "vectors", "index": "hnsw0", "kind": "hnsw",
                 "column": "denseVector", "dims": 1024, "metric": "CS"},
                {"table": "vectors", "index": "bm25",  "kind": "bm25",
                 "column": "tokens",      "dims": null,   "metric": "bm25"},
              ], "count": 2}
            On error: {"status": "error", "error_type": "...", "message": "...", "hint": "..."}.

        Use this before calling `kdbx_search` / `kdbx_hybrid_search` so the
        `index` argument matches one that actually exists on this HDB.
        """
        return render_tool_output(await kdbx_list_indexes_impl())

    return ['kdbx_list_indexes']
