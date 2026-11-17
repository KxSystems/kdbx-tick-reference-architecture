import json
import logging
from typing import Any, Dict, Optional

import pykx as kx

from mcp_server.utils.kdbx import async_kdbx_connection
from mcp_server.utils.toon import render_tool_output
from mcp_server.utils.errors import REASON_Q, VALIDATION, error_response, exception_response

logger = logging.getLogger(__name__)


# Build the .api.meta params dict. With no table, sends an empty dict and
# the gateway returns the HDB's tables[]. With a table, sends a single-key
# dict and the gateway returns 0!meta tab.
_BUILD_PARAMS = """
{[tbl]
 $[count tbl;
   (enlist `table)!enlist `$tbl;
   ()!()]}
"""

# Encode a kdb table result as JSON via .j.j. The result of .api.meta is a regular (98h)
# table — either the tables list or unkeyed meta — or the `error`msg dictionary every entry
# point returns on a rejected request (the reason text is error[: msg], utils/errors.py).
# Guard `key r` behind a `99h=type r` check — q's `and` is not short-circuit
# so the original `(99h=type r) and `error in key r` would signal 'type when
# r is a regular table (98h).
_ENCODE = """
{[r]
 $[99h=type r;
   $[`error in key r;
     `ok`message!(0b; (__REASON__) r);
     `ok`data!(1b; .j.j r)];
   `ok`data!(1b; .j.j r)]}
""".replace("__REASON__", REASON_Q)

_HINTS = {VALIDATION: "Call kdbx_meta() with no arg to list available tables."}


async def kdbx_meta_impl(table: Optional[str] = None) -> Dict[str, Any]:
    try:
        tbl_arg = kx.CharVector(table) if table else kx.CharVector("")
        indexes_for_table = None

        async with async_kdbx_connection() as conn:
            params = await conn(_BUILD_PARAMS, tbl_arg)
            # .api.meta alone — gateway's -30! deferred-sync owns this response
            result = await conn('.api.meta', params)
            encoded = await conn(_ENCODE, result)

            # When a specific table is requested, additionally attach any
            # registered search indexes. Same connection so the LLM gets the
            # full picture (columns + indexes) in one tool call.
            from mcp_server.server import is_search_available
            if table is not None and is_search_available():
                try:
                    idx_result = await conn('.api.listIndexes', kx.q('()!()'))
                    idx_encoded = await conn(_ENCODE, idx_result)
                    if bool(idx_encoded['ok']):
                        idx_py = idx_encoded['data'].py()
                        idx_str = (idx_py.decode('utf-8')
                                   if isinstance(idx_py, (bytes, bytearray))
                                   else str(idx_py))
                        all_indexes = json.loads(idx_str)
                        indexes_for_table = [i for i in all_indexes
                                             if i.get('table') == table]
                except Exception as ie:  # never let index-discovery sink the meta call
                    logger.warning(f"kdbx_meta: index discovery failed for {table}: {ie}")

        if not bool(encoded['ok']):
            msg = encoded['message']
            msg_str = msg.decode('utf-8') if isinstance(msg, (bytes, bytearray)) else str(msg)
            return error_response(msg_str, hints=_HINTS)

        data_py = encoded['data'].py()
        data_str = data_py.decode('utf-8') if isinstance(data_py, (bytes, bytearray)) else str(data_py)
        rows = json.loads(data_str)

        if table is None:
            # No-arg .api.meta returns `([] table:tables`.)` — one row per table,
            # column named `table` (singular). See components/query-api/src/api.q .api.meta.
            tables_list = [row.get('table') for row in rows]
            return {"status": "success", "tables": tables_list}
        out: Dict[str, Any] = {"status": "success", "table": table, "meta": rows}
        if indexes_for_table:
            out["indexes"] = indexes_for_table
        return out

    except Exception as e:
        logger.error(f"kdbx_meta failed: {e}")
        return exception_response(e, hints=_HINTS)


def register_tools(mcp_server):
    # structured_output=False → FastMCP puts the returned string verbatim in
    # the response content, so every consumer gets the compact TOON rendering.
    @mcp_server.tool(structured_output=False)
    async def kdbx_meta(table: Optional[str] = None) -> str:
        """
        Inspect HDB table structure on the KDB-X platform.

        Routes MCP → GW → QR → QP → HDB → meta. The HDB is the source of
        truth for table shape (column types, attributes, foreign keys).

        Args:
            table: Optional table name. If omitted, returns the list of
                   available tables on the HDB. If provided, returns the
                   meta of that specific table — one row per column with
                   fields:
                     c: column name
                     t: type character (e.g. "s" symbol, "p" timestamp,
                        "n" timespan, "f" float, "j" long, "g" guid,
                        " " (empty) for nested list cols like denseVector)
                     f: foreign key (if any)
                     a: attribute (e.g. "p" parted, "s" sorted, "u" unique)

        Returns:
            With no `table`:    {"status": "success", "tables": ["content", "trade", ...]}
            With a `table`:     {"status": "success", "table": "energy",
                                 "meta": [{"c": "time", "t": "n", ...}, ...],
                                 "indexes": [...]}  # only if the table carries one
            On error:           {"status": "error", "error_type": "validation|unavailable|timeout|runtime",
                                 "message": "...", "hint": "..."}

        When a specific table is requested, registered search indexes on that
        table (HNSW, BM25, etc.) are attached under `indexes`, so a single
        call gives the LLM enough to drive both `kdbx_query` and `kdbx_search`
        without a second discovery step. The full list across all tables is
        also available via `kdbx_list_indexes`.

        Examples:
            kdbx_meta()                # list HDB tables
            kdbx_meta(table="energy")   # describe the trade table
        """
        return render_tool_output(await kdbx_meta_impl(table))

    return ['kdbx_meta']
