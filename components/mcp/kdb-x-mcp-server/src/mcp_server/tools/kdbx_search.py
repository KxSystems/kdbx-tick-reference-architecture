import json
import logging
from typing import Any, Dict, Optional

import pykx as kx

from mcp_server.utils.kdbx import async_kdbx_connection
from mcp_server.utils.embeddings import kdbx_embed_query
from mcp_server.utils.where import wrap_where_strings
from mcp_server.utils.validate import warn_if_no_date_filter
from mcp_server.utils.toon import render_tool_output

logger = logging.getLogger(__name__)
REQUIRES_SEARCH = True   # registered only when .api.searchVec exists on the gateway (dual-mode)
MAX_ROWS_RETURNED = 1000


# Build the .api.searchVec params dict on GW, then dispatch. The dense `vector`
# payload is dropped on the HDB by default (the QP's execSearchVec) — pass
# includeVector=1b to keep it. table/index coerce to symbols; vector/query/n
# flow as natural types; `where` is cast against .api.searchVecResultSchema.
#
# Returns the params dict as a K object; the dispatch is then the DIRECT call
# (".api.searchVec"; params). Under query-scaling the gateway suspends a sync
# message (-30!) only for a direct call of a registered entry point — a wrapper
# lambda such as `{.api.searchVec -9!x}` would run synchronously on the GW,
# blocking it and bypassing the workers (see kdbx_query.py for the full note).
# `ovIv` bundles (n_overfetch; includeVector; searchParams) into one arg: q
# caps IPC calls at 8 parameters and this builder is already at the limit.
_BUILD_PARAMS = """
{[v;q;tbl;idx;db;n;w;ovIv]
 p:`vector`query`table`index!(v;q;`$tbl;`$idx);
 if[count db; p:p,(enlist `database)!enlist `$db];
 if[not null n; p:p,(enlist `n)!enlist n];
 if[count w;
   wk:$[11h=type key w; key w; `$key w];
   p:p,(enlist `where)!enlist .api.castFilterValues[.api.searchVecResultSchema; wk!value w]];
 ov:ovIv 0; iv:ovIv 1; sp:ovIv 2;
 if[not null ov; p:p,(enlist `n_overfetch)!enlist ov];
 p:p,(enlist `includeVector)!enlist iv;
 if[count sp; p:p,(enlist `searchParams)!enlist sp];
 p}
"""

_DISPATCH = ".api.searchVec"   # direct entry-point call (deferred under query-scaling)

# .aiu.search returns either:
#   `success`result`error!(1b; <table>;     "")     — success
#   `success`result`error!(0b; ();          "...")  — aiu-level error
# OR a GW-level error dict before reaching .aiu (e.g. "QR not connected"):
#   `error`msg!("...";"...")
# Guard `key r` behind a `99h=type r` check — q's `and` is not short-circuit,
# so `(99h=type r) and `success in key r` would signal 'type if r is ever a
# regular table (98h). The QP wraps .aiu.search's `success`result`error dict;
# this encoder handles that envelope plus the legacy GW-error dict shape.
# (The `vector` payload is dropped QP-side by default, so no trim here.)
_ENCODE = """
{[r;m]
 $[99h=type r;
   $[`success in key r;
     $[r`success;
       `ok`rowCount`data!(1b; count r`result; .j.j m sublist r`result);
       `ok`message!(0b; r`error)];
     $[`error in key r;
       `ok`message!(0b; "GW error: ", $[10h=type r`error; r`error; -3!r`error]);
       `ok`message!(0b; "Unexpected dict response from .api.searchVec")]];
   `ok`message!(0b; "Unexpected response shape from .api.searchVec")]}
"""


async def kdbx_search_impl(table: str, query: str,
                          index: str = "hnsw0",
                          n: Optional[int] = None,
                          database: Optional[str] = None,
                          where: Optional[Dict[str, Any]] = None,
                          n_overfetch: Optional[int] = None,
                          include_vector: bool = False,
                          search_params: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    try:
        # Soft nudge: log when search runs without a date bound. The search
        # itself doesn't scan partitions (HNSW is in-memory), but in
        # production we generally want to keep results time-bounded.
        warn_if_no_date_filter("kdbx_search", where)

        # Embed first (out of the kdb connection scope so a slow first-call
        # model load doesn't hold a connection)
        query_vector = await kdbx_embed_query(query)

        n_arg = kx.LongAtom(int(n)) if n is not None else kx.q('0N')
        db_arg = kx.CharVector(database) if database else kx.CharVector("")
        vec_arg = kx.FloatVector(query_vector)
        where_arg = wrap_where_strings(where) if where else kx.q('()!()')
        ov_arg = kx.LongAtom(int(n_overfetch)) if n_overfetch is not None else kx.q('0N')
        iv_arg = kx.BooleanAtom(bool(include_vector))
        sp_arg = search_params if search_params else kx.q('()!()')

        async with async_kdbx_connection() as conn:
            params = await conn(
                _BUILD_PARAMS,
                vec_arg,
                kx.CharVector(query),
                kx.CharVector(table),
                kx.CharVector(index),
                db_arg,
                n_arg,
                where_arg,
                [ov_arg, iv_arg, sp_arg],
            )
            # (".api.searchVec"; params): a direct entry-point call, so under
            # query-scaling the gateway defers it to a worker and stays free.
            result = await conn(_DISPATCH, params)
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
                "message": "No results from index search",
            }

        data_py = encoded['data'].py()
        data_str = data_py.decode('utf-8') if isinstance(data_py, (bytes, bytearray)) else str(data_py)
        rows = json.loads(data_str)

        out: Dict[str, Any] = {
            "status": "success",
            "table": table,
            "recordsCount": total,
            "records": rows,
        }
        if total > MAX_ROWS_RETURNED:
            out["message"] = f"Showing first {MAX_ROWS_RETURNED} of {total} rows"
        return out

    except Exception as e:
        logger.error(f"kdbx_search failed: {e}")
        msg = str(e)
        if any(s in msg for s in (
            "Unknown table", "Missing required param", "must be a symbol",
            "must be a real or float list", "n must be", "vector cannot be empty",
            "index not found", "does not exist",
            "Unknown where col", "Unknown filter operator", "where must be a dict",
            "n_overfetch must be",
        )):
            return {
                "status": "error",
                "error_type": "validation",
                "table": table,
                "message": msg,
                "hint": "Check kdbx://schemas for valid tables and their registered index names.",
            }
        if "EMBED_MODEL" in msg:
            return {
                "status": "error",
                "error_type": "config",
                "message": msg,
                "hint": "Set EMBED_MODEL (and EMBED_DIMS) in the MCP server's environment to match the indexer.",
            }
        return {"status": "error", "table": table, "message": msg}


def register_tools(mcp_server):
    # structured_output=False → FastMCP puts the returned string verbatim in
    # the response content, so every consumer gets the compact TOON rendering.
    @mcp_server.tool(structured_output=False)
    async def kdbx_search(
        table: str,
        query: str,
        index: str = "hnsw0",
        n: Optional[int] = None,
        database: Optional[str] = None,
        where: Optional[Dict[str, Any]] = None,
        n_overfetch: Optional[int] = None,
        include_vector: bool = False,
        search_params: Optional[Dict[str, Any]] = None,
    ) -> str:
        """
        Run a vector similarity search against a KDB-X platform table.

        The query text is embedded **here in the MCP server** (sentence-transformers
        with trust_remote_code + Matryoshka truncate_dim, mirroring the indexer
        side), and the resulting vector is sent to the gateway via .api.searchVec.
        Routing: MCP → GW → QR → QP → HDB → .aiu.search.

        The chosen `index` already has its dimensionality, metric, and type
        baked in (flat / hnsw / ivf / ivfpq / bm25 / qFlat) — you do not pass
        any of those here. Result rows include `vectorID`, `date`, and a
        `distance` column ranking match quality (renamed from .aiu's
        internal `__distance` at the QP boundary).

        Use this when the user asks a natural-language question and you want
        the top-K most semantically similar rows from an indexed table —
        e.g. "find chats discussing counterparty exposure to ACME". For
        precise structured filters, grouping, or aggregations on the underlying
        table, take vectorID from this result and follow up with `kdbx_query`.

        For full syntax and worked examples, see: file://guidance/kdbx-queries

        Args:
            table:       Indexed vector table to search (e.g. "vectors") —
                         must be the table the `.aiu` index is registered on,
                         NOT "content". Use `kdbx_list_indexes` to see indexed
                         tables. Take the resulting vectorIDs into `kdbx_query`
                         to join back to `content` message text.
            query:       Natural-language text. Embedded in this MCP server.
            index:       Registered index name on the HDB's .aiu.registry.
                         Defaults to "hnsw0" (the standard dense index on
                         vectors) — omit it unless you specifically need a
                         different index. Only call `kdbx_list_indexes` if the
                         default fails or the user asks about other indexes.
            n:           Optional top-K. Default 10 at the QP.
            database:    Optional .aiu database name. Default "default" — only
                         override if the platform has been configured with
                         multiple .aiu databases.
            where:       Optional post-ANN filter on the SEARCH RESULT columns
                         (vectorID, date, distance). Same shape as
                         `kdbx_query`'s where — scalar / 2-list within /
                         {op: arg} tag-dict. Common case is bounding to a
                         time range, e.g.
                           where={"date": {"within": ["2026.04.01","2026.04.30"]}}
                         or
                           where={"date": {"gte": "2026.04.01"}}
                         Filters that need other vectors cols (denseModel,
                         etc.) must be applied via a follow-up `kdbx_query`
                         keyed by the vectorIDs this tool returns.
            n_overfetch: Multiplier on n used when `where` is set so enough
                         candidates survive the filter (default 4, max 32).
            include_vector: When True, each result row includes the matched
                         chunk's dense `vector` (2048 floats). Default False —
                         the QP drops it on the HDB so the big column never
                         crosses the wire. Only set this for programmatic /
                         debug callers that do their own vector math (e.g.
                         MMR re-ranking); it bloats an LLM's context badly.
            search_params: cagra0 only. Per-call override of the CAGRA
                         search-time params, e.g. {"algo": "MULTI_CTA"} vs the
                         default "SINGLE_CTA", or {"search_width": 4}. Ignored
                         by hnsw0.

        Returns:
            {"status": "success", "table": ..., "recordsCount": N, "records": [...]}
            on success, or {"status": "error", "message": "..."} on failure.
            Records are capped at 1000 rows.

        Examples:
            kdbx_search(table="vectors", query="counterparty exposure to ACME",
                       index="hnsw0", n=10)
            kdbx_search(table="vectors", query="usdcad hedge ticket",
                       index="hnsw0", n=10,
                       where={"date": {"within": ["2026.04.01", "2026.04.30"]}})
        """
        return render_tool_output(await kdbx_search_impl(table, query, index, n, database, where,
                                     n_overfetch, include_vector, search_params))

    return ['kdbx_search']
