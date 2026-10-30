import json
import logging
from typing import Any, Dict, Optional

import pykx as kx

from mcp_server.utils.kdbx import async_kdbx_connection
from mcp_server.utils.embeddings import kdbx_tokenize_query
from mcp_server.utils.where import wrap_where_strings
from mcp_server.utils.validate import warn_if_no_date_filter
from mcp_server.utils.toon import render_tool_output

logger = logging.getLogger(__name__)
REQUIRES_SEARCH = True   # registered only when .api.searchVec exists on the gateway (dual-mode)
MAX_ROWS_RETURNED = 1000


# Build the .api.searchTokens params dict on GW. ids/counts come over as long
# vectors and are zipped to a dict server-side; query/table flow as their
# natural types. When `where` is set, it's cast against
# .api.searchTokensResultSchema (vectorID/date/score) — the GW pre-builds
# the parse-tree clause so QP can apply it without a second IPC.
_BUILD_PARAMS = """
{[ids;cnts;q;tbl;n;w;ov]
 d:ids!cnts;
 p:`tokens`query`table!(d;q;`$tbl);
 if[not null n; p:p,(enlist `n)!enlist n];
 if[count w;
   wk:$[11h=type key w; key w; `$key w];
   p:p,(enlist `where)!enlist .api.castFilterValues[.api.searchTokensResultSchema; wk!value w]];
 if[not null ov; p:p,(enlist `n_overfetch)!enlist ov];
 p}
"""

_ENCODE = """
{[r;m]
 $[98h=type r;
   `ok`rowCount`data!(1b; count r; .j.j m sublist r);
   (99h=type r) and `error in key r;
     `ok`message!(0b; "GW error: ", $[10h=type r`error; r`error; -3!r`error]);
   `ok`message!(0b; "Unexpected response shape from .api.searchTokens")]}
"""


async def kdbx_search_tokens_impl(
    table: str,
    query: str,
    n: Optional[int] = None,
    where: Optional[Dict[str, Any]] = None,
    n_overfetch: Optional[int] = None,
) -> Dict[str, Any]:
    try:
        warn_if_no_date_filter("kdbx_search_tokens", where)
        tok_counts = await kdbx_tokenize_query(query)
        if not tok_counts:
            return {
                "status": "error",
                "table": table,
                "message": "Query tokenized to zero tokens — nothing to search.",
            }

        ids = list(tok_counts.keys())
        counts = list(tok_counts.values())

        n_arg = kx.LongAtom(int(n)) if n is not None else kx.q('0N')
        where_arg = wrap_where_strings(where) if where else kx.q('()!()')
        ov_arg = kx.LongAtom(int(n_overfetch)) if n_overfetch is not None else kx.q('0N')

        async with async_kdbx_connection() as conn:
            params = await conn(
                _BUILD_PARAMS,
                kx.LongVector(ids),
                kx.LongVector(counts),
                kx.CharVector(query),
                kx.CharVector(table),
                n_arg,
                where_arg,
                ov_arg,
            )
            result = await conn('.api.searchTokens', params)
            encoded = await conn(_ENCODE, result, MAX_ROWS_RETURNED)

        if not bool(encoded['ok']):
            msg = encoded['message']
            msg_str = msg.decode('utf-8') if isinstance(msg, (bytes, bytearray)) else str(msg)
            return {"status": "error", "table": table, "message": msg_str}

        total = int(encoded['rowCount'])
        if total == 0:
            return {
                "status": "success",
                "table": table,
                "recordsCount": 0,
                "records": [],
                "message": "No results from BM25 search",
            }

        data_py = encoded['data'].py()
        data_str = data_py.decode('utf-8') if isinstance(data_py, (bytes, bytearray)) else str(data_py)
        rows = json.loads(data_str)

        out: Dict[str, Any] = {
            "status": "success",
            "table": table,
            "recordsCount": total,
            "records": rows,
            "uniqueQueryTokens": len(tok_counts),
        }
        if total > MAX_ROWS_RETURNED:
            out["message"] = f"Showing first {MAX_ROWS_RETURNED} of {total} rows"
        return out

    except Exception as e:
        logger.error(f"kdbx_search_tokens failed: {e}")
        msg = str(e)
        if any(s in msg for s in (
            "Unknown table", "Missing required param", "must be a symbol",
            "tokens must be", "tokens cannot be empty", "n must be",
            "BM25 index not built",
            "Unknown where col", "Unknown filter operator", "where must be a dict",
            "n_overfetch must be",
        )):
            return {
                "status": "error",
                "error_type": "validation",
                "table": table,
                "message": msg,
                "hint": "Confirm vectors has tokenized rows (run components/dual-mode/scripts/enrich.sh --rebuild) and the HDB was started with -buildIndex 1.",
            }
        if "EMBED_MODEL" in msg:
            return {
                "status": "error",
                "error_type": "config",
                "message": msg,
                "hint": "Set EMBED_MODEL in the MCP server's environment to match the tokenizer that produced vectors.tokens.",
            }
        return {"status": "error", "table": table, "message": msg}


def register_tools(mcp_server):
    # structured_output=False → FastMCP puts the returned string verbatim in
    # the response content, so every consumer gets the compact TOON rendering.
    @mcp_server.tool(structured_output=False)
    async def kdbx_search_tokens(
        table: str,
        query: str,
        n: Optional[int] = None,
        where: Optional[Dict[str, Any]] = None,
        n_overfetch: Optional[int] = None,
    ) -> str:
        """
        Run a sparse-token / BM25 lexical search against a KDB-X platform table.

        The query is tokenized **here in the MCP server** with the same
        AutoTokenizer that produced the on-disk `tokens` column on vectors
        (driven by EMBED_MODEL), collapsed to a `{token_id: count}` sparse
        dict, and sent to the gateway via .api.searchTokens. Routing:
        MCP → GW → QR → QP → HDB → .hdb.bm25.search → .ai.bm25.score.

        Use this when the user's question is a lexical / keyword match — exact
        terminology, ticker symbols, IDs, named entities — where dense
        semantic search may dilute the signal. For natural-language semantic
        retrieval, use `kdbx_search` (dense / HNSW). For both at once with
        reciprocal-rank fusion, use `kdbx_hybrid_search`.

        Result rows include `vectorID`, `date`, and `score` — **higher
        score = closer match** (BM25 is a similarity score, not a distance).

        Args:
            table:       Table to search (currently only `vectors` is wired up).
            query:       Natural-language text. Tokenized in this MCP server.
            n:           Optional top-K. Default 10 at the QP.
            where:       Optional post-BM25 filter on the SEARCH RESULT columns
                         (vectorID, date, score). Same shape as `kdbx_query`'s
                         where — scalar / 2-list within / {op: arg} tag-dict.
                         Common usage:
                           where={"date": {"within": ["2026.04.01","2026.04.30"]}}
                           where={"score": {"gte": 0.5}}
            n_overfetch: Multiplier on n when `where` is set (default 4, max 32).

        Returns:
            {"status": "success", "table": ..., "recordsCount": N,
             "records": [...], "uniqueQueryTokens": K} on success, or
            {"status": "error", "message": "..."} on failure.
            Records are capped at 1000 rows.

        Examples:
            kdbx_search_tokens(table="vectors", query="ACME counterparty exposure", n=10)
            kdbx_search_tokens(table="vectors", query="USDCAD hedge ticket",
                              where={"date": {"gte": "2026.04.01"}})
        """
        return render_tool_output(await kdbx_search_tokens_impl(table, query, n, where, n_overfetch))

    return ['kdbx_search_tokens']
