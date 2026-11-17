import logging
from typing import Any, Dict

import pykx as kx

from mcp_server.utils.kdbx import async_kdbx_connection
from mcp_server.utils.toon import render_tool_output
from mcp_server.utils.errors import (ENCODE, VALIDATION, decode, decoded_error_response,
                                     error_response, exception_response, tiers_response)

logger = logging.getLogger(__name__)
MAX_ROWS_RETURNED = 1000

# Cheap pre-flight: trimmed query must start with `select ` or `exec `. The
# real safety net is on the GW (.api.qsql) — parse-tree head check + walk for
# forbidden symbols + stringified-tree token check. This Python check is just
# a fast-fail with a friendlier error before the round-trip.
_ALLOWED_PREFIXES = ("select ", "exec ")

# Classify the shape on the gateway, truncate and JSON-encode (utils/errors.py ENCODE): a
# table, or the `error`msg dictionary .api.qsql returns for a rejected or failed query.
# .api.qsql has resolved by the time we hit this, so plain sync evaluation — no -30! involved.
_ENCODE = ENCODE


def _validation_hint(msg: str) -> str:
    if "Invalid target" in msg or "Unknown target" in msg:
        return "target must be one of: rdb, hdb"
    return ("This tool runs read-only q-SQL `select`/`exec` only. "
            "Mutation, IPC, file I/O, and shell-escape primitives are blocked.")


_HINTS = {VALIDATION: _validation_hint}


def _is_qsql_select(query: str) -> bool:
    q = query.lstrip()
    return any(q.startswith(p) for p in _ALLOWED_PREFIXES)


async def run_q_sql_query_impl(query: str, target: str = "rdb") -> Dict[str, Any]:
    if not isinstance(query, str) or not query.strip():
        return error_response("query must be a non-empty string", error_type=VALIDATION,
                              hint="Pass the q-SQL text in `query`.")

    if target not in ("rdb", "hdb"):
        return error_response(f"Invalid target: {target!r}", hints=_HINTS)

    if not _is_qsql_select(query):
        return error_response("Only q-SQL select/exec queries are allowed.", error_type=VALIDATION,
                              hint="Query must begin with `select ` or `exec ` (q-SQL is case-sensitive).")

    try:
        async with async_kdbx_connection() as conn:
            # .api.qsql alone — gateway's -30! deferred-sync owns this response.
            result = await conn(
                ".api.qsql",
                kx.SymbolAtom(target),
                kx.CharVector(query),
            )
            encoded = await conn(_ENCODE, result, MAX_ROWS_RETURNED)

        decoded = decode(encoded)
        if decoded["shape"] == "error":
            # .api.qsql RETURNED the error dictionary (rejected query, failed tier); an older
            # gateway signals instead and lands in the except below — same classification
            logger.warning(f"q-SQL query rejected or failed: {decoded['error']} {decoded['msg']}")
            return decoded_error_response(decoded, hints=_HINTS)
        if decoded["shape"] == "tiers":   # not reachable with target rdb/hdb; kept for a tier!query dict
            return tiers_response(decoded, MAX_ROWS_RETURNED, hints=_HINTS)

        total = decoded["total"]
        if total == 0:
            return {"status": "success", "data": [], "message": "No rows returned"}

        rows = decoded["rows"]
        if total > MAX_ROWS_RETURNED:
            logger.info(f"q-SQL query returned {total} rows; truncated to {MAX_ROWS_RETURNED}")
            return {
                "status": "success",
                "data": rows,
                "message": f"Showing first {MAX_ROWS_RETURNED} of {total} rows",
            }
        logger.info(f"q-SQL query returned {total} rows")
        return {"status": "success", "data": rows}

    except Exception as e:
        # an old gateway's signal or a connection failure: classified like a returned error
        logger.error(f"q-SQL query failed: {e}")
        return exception_response(e, hints=_HINTS)


def register_tools(mcp_server):
    # structured_output=False → FastMCP puts the returned string verbatim in
    # the response content, so every consumer gets the compact TOON rendering.
    @mcp_server.tool(structured_output=False)
    async def kdbx_run_q_sql_query(query: str, target: str = "rdb") -> str:
        """
        Execute a read-only q-SQL `select`/`exec` query via the KDBX gateway.

        This is the q-native counterpart to `kdbx_run_sql_query` (which uses
        the standard SQL interface, `.s.e`). Use this when you want to leverage
        q's native query syntax — `select … by …`, time arithmetic, `within`,
        attribute-aware joins, vector ops in column expressions, etc.

        The gateway validates each query on receipt:
          - Must parse to a `?` (select / exec) at the top.
          - Parse tree is walked for forbidden symbols
            (`system`, `value`, `set`, `hopen`, `hdel`, `delete`, `update`,
             `upsert`, `insert`, `eval`, `read0`, `read1`, `exit`, ...).
          - Stringified parse tree is checked for `0:` / `1:` / `2:` / `\\`.
          Anything matching is rejected before any DB sees the query.

        Args:
            query:  q-SQL query string. Must begin with `select ` or `exec `.
                    Examples:
                      "select from energy where sym=`AAPL"
                      "select count i by sym from energy where date=2026.04.01"
                      "exec distinct sym from energy"
            target: "rdb" or "hdb". (Use `kdbx_query` with target="all" for
                    fan-out queries — that path returns a structured dict and
                    the truncation logic differs from this tool.)

        Returns:
            {"status": "success", "data": [...rows...], "message": "..."} on success,
            or {"status": "error", "error_type": "validation|unavailable|timeout|runtime",
            "message": "...", "hint": "..."} on failure. Capped at 1000 rows.
        """
        return render_tool_output(await run_q_sql_query_impl(query=query, target=target))

    return ["kdbx_run_q_sql_query"]
