import asyncio
import json
import logging
from typing import Any, Dict, List, Optional

import pykx as kx

from mcp_server.utils.kdbx import async_kdbx_connection
from mcp_server.utils.embeddings import kdbx_embed_query, kdbx_tokenize_query
from mcp_server.utils.where import wrap_where_strings
from mcp_server.utils.validate import warn_if_no_date_filter
from mcp_server.utils.toon import render_tool_output
from mcp_server.utils.errors import REASON_Q, VALIDATION, error_response, exception_response

logger = logging.getLogger(__name__)
REQUIRES_SEARCH = True   # registered only when .api.searchVec exists on the gateway (dual-mode)
MAX_ROWS_RETURNED = 1000


_BUILD_VEC_PARAMS = """
{[v;q;tbl;idx;n;w;sp]
 p:`vector`query`table`index!(v;q;`$tbl;`$idx);
 if[not null n; p:p,(enlist `n)!enlist n];
 if[count w;
   wk:$[11h=type key w; key w; `$key w];
   p:p,(enlist `where)!enlist .api.castFilterValues[.api.searchVecResultSchema; wk!value w]];
 if[count sp; p:p,(enlist `searchParams)!enlist sp];
 p}
"""

_BUILD_TOK_PARAMS = """
{[ids;cnts;q;tbl;n;w]
 d:ids!cnts;
 p:`tokens`query`table!(d;q;`$tbl);
 if[not null n; p:p,(enlist `n)!enlist n];
 if[count w;
   wk:$[11h=type key w; key w; `$key w];
   p:p,(enlist `where)!enlist .api.castFilterValues[.api.searchTokensResultSchema; wk!value w]];
 p}
"""

# Shared encoder — handles three shapes the two legs can return:
#   - bare table (98h): the BM25 leg returns this directly from .hdb.bm25.search
#   - `success`result`error envelope (99h): the dense leg's QP proj wraps
#     .aiu.search's result in this shape
#   - bare `error`msg error dict (99h): any GW/QP-level failure (e.g. QR
#     disconnected, query exec failed) bubbles up in this shape
# `key r` is only reached inside a `99h=type r` guard so the encoder is safe
# against q's non-short-circuit `and`.
_ENCODE = """
{[r;m]
 $[98h=type r;
   `ok`data!(1b; .j.j m sublist r);
   99h=type r;
     $[`success in key r;
       $[r`success;
         `ok`data!(1b; .j.j m sublist r`result);
         `ok`message!(0b; r`error)];
       $[`error in key r;
         `ok`message!(0b; (__REASON__) r);
         `ok`message!(0b; "Unexpected dict response from search leg")]];
   `ok`message!(0b; "Unexpected response shape")]}
""".replace("__REASON__", REASON_Q)

_HINTS = {VALIDATION: "Check kdbx://schemas for valid tables and their registered index names."}


def _decode_text(x: Any) -> str:
    p = x.py() if hasattr(x, 'py') else x
    return p.decode('utf-8') if isinstance(p, (bytes, bytearray)) else str(p)


def _err_msg(enc) -> str:
    return _decode_text(enc['message'])


def _rrf_fuse(dense_rows: List[Dict[str, Any]],
              sparse_rows: List[Dict[str, Any]],
              k: int,
              n_top: int) -> List[Dict[str, Any]]:
    """Reciprocal Rank Fusion (Cormack et al.). For each candidate document
    d, score(d) = sum_i 1/(k + rank_i(d)) across the two ranked lists.
    Tie-break by dense rank ascending. k=60 is the standard default — large
    enough that ranks > 60 still contribute, small enough that top-of-list
    items dominate."""
    bucket: Dict[Any, Dict[str, Any]] = {}

    def _ingest(rows, leg: str):
        for i, row in enumerate(rows, start=1):
            vid = row.get('vectorID')
            if vid is None:
                continue
            entry = bucket.setdefault(vid, {
                'vectorID': vid,
                'date': row.get('date'),
                'dense_rank': None,
                'sparse_rank': None,
                'rrf_score': 0.0,
            })
            if entry.get('date') is None and row.get('date') is not None:
                entry['date'] = row.get('date')
            entry[f'{leg}_rank'] = i
            entry['rrf_score'] += 1.0 / (k + i)

    _ingest(dense_rows, 'dense')
    _ingest(sparse_rows, 'sparse')

    fused = sorted(
        bucket.values(),
        key=lambda e: (-e['rrf_score'], e['dense_rank'] or 10**9),
    )
    return fused[:n_top]


async def kdbx_hybrid_search_impl(
    table: str,
    query: str,
    index: str,
    n: Optional[int] = None,
    where: Optional[Dict[str, Any]] = None,
    rrf_k: int = 60,
    search_params: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    try:
        warn_if_no_date_filter("kdbx_hybrid_search", where)
        # Embed + tokenize concurrently (first-call model load is the slow path)
        vec_task = asyncio.create_task(kdbx_embed_query(query))
        tok_task = asyncio.create_task(kdbx_tokenize_query(query))
        query_vector = await vec_task
        tok_counts = await tok_task

        n_top = int(n) if n is not None else 10
        # Overfetch per leg so the fusion still has room to surface strong
        # items that aren't simultaneously top-n on both sides.
        leg_n = max(n_top * 2, 20)
        n_arg = kx.LongAtom(leg_n)
        where_wrapped = wrap_where_strings(where) if where else kx.q('()!()')
        search_params_arg = search_params if search_params else kx.q('()!()')

        if not tok_counts:
            # Pure dense fallback — sparse leg has nothing to contribute.
            sparse_rows: List[Dict[str, Any]] = []
        else:
            sparse_rows = None  # populated below

        ids = list(tok_counts.keys()) if tok_counts else [0]
        counts = list(tok_counts.values()) if tok_counts else [0]

        async with async_kdbx_connection() as conn:
            vec_params = await conn(
                _BUILD_VEC_PARAMS,
                kx.FloatVector(query_vector),
                kx.CharVector(query),
                kx.CharVector(table),
                kx.CharVector(index),
                n_arg,
                where_wrapped,
                search_params_arg,
            )
            tok_params = await conn(
                _BUILD_TOK_PARAMS,
                kx.LongVector(ids),
                kx.LongVector(counts),
                kx.CharVector(query),
                kx.CharVector(table),
                n_arg,
                where_wrapped,
            )

            if tok_counts:
                vec_res = await conn('.api.searchVec', vec_params)
                tok_res = await conn('.api.searchTokens', tok_params)
            else:
                vec_res = await conn('.api.searchVec', vec_params)
                tok_res = None

            vec_enc = await conn(_ENCODE, vec_res, MAX_ROWS_RETURNED)
            tok_enc = await conn(_ENCODE, tok_res, MAX_ROWS_RETURNED) if tok_res is not None else None

        if not bool(vec_enc['ok']):
            return error_response(f"dense leg failed: {_err_msg(vec_enc)}", hints=_HINTS, table=table)
        dense_rows = json.loads(_decode_text(vec_enc['data']))

        if tok_enc is not None:
            if not bool(tok_enc['ok']):
                return error_response(f"sparse leg failed: {_err_msg(tok_enc)}", hints=_HINTS, table=table)
            sparse_rows = json.loads(_decode_text(tok_enc['data']))

        fused = _rrf_fuse(dense_rows, sparse_rows, rrf_k, n_top)
        return {
            "status": "success",
            "table": table,
            "recordsCount": len(fused),
            "records": fused,
            "rrfK": rrf_k,
            "denseCount": len(dense_rows),
            "sparseCount": len(sparse_rows),
        }

    except Exception as e:
        logger.error(f"kdbx_hybrid_search failed: {e}")
        if "EMBED_MODEL" in str(e):
            return error_response(str(e), error_type="config", hint="Set EMBED_MODEL in the MCP server's environment.")
        return exception_response(e, hints=_HINTS, table=table)


def register_tools(mcp_server):
    # structured_output=False → FastMCP puts the returned string verbatim in
    # the response content, so every consumer gets the compact TOON rendering.
    @mcp_server.tool(structured_output=False)
    async def kdbx_hybrid_search(
        table: str,
        query: str,
        index: str,
        n: Optional[int] = None,
        where: Optional[Dict[str, Any]] = None,
        rrf_k: int = 60,
        search_params: Optional[Dict[str, Any]] = None,
    ) -> str:
        """
        Hybrid dense + BM25 search with reciprocal-rank-fusion (RRF).

        Runs `kdbx_search` (dense / HNSW) and `kdbx_search_tokens` (sparse /
        BM25) concurrently against the same query (and the same optional
        `where` filter), then fuses the two ranked lists client-side:
            score(d) = sum_i 1/(rrf_k + rank_i(d))

        Use this for "best of both worlds" retrieval: dense catches
        paraphrases / semantic neighbours, BM25 anchors exact terminology
        (ticker symbols, IDs, named entities) that the dense leg can dilute.

        Args:
            table:  Indexed vector table to search (e.g. "vectors"). The
                    dense HNSW and sparse BM25 indexes both live on vectors,
                    so this must be the table those indexes are registered on —
                    NOT "content". Take the resulting vectorIDs into `kdbx_query`
                    (or `kdbx_search_content`) to join back to message text.
            query:  Natural-language text.
            index:  Dense index name (e.g. "hnsw0"). Discover via
                    `kdbx_list_indexes` or `kdbx_meta(table="vectors")`.
            n:      Final top-K after fusion. Each leg overfetches max(2n, 20).
            where:  Optional post-search filter applied symmetrically to
                    both legs. Cols allowed: vectorID, date (and `distance`
                    on the dense leg, `score` on the sparse leg). Same shape
                    as `kdbx_query`/`kdbx_search`'s where.
            rrf_k:  RRF damping constant (default 60). Larger = ranks further
                    down the list contribute more; smaller = the very top
                    dominates.
            search_params: cagra0 only. Per-call override of the CAGRA
                    search-time params on the dense leg, e.g.
                    {"algo": "MULTI_CTA"} vs the default "SINGLE_CTA". Ignored
                    by hnsw0 and by the sparse (BM25) leg.

        Returns:
            {"status": "success", "records": [
                {"vectorID": "...", "date": "...",
                 "dense_rank": 1, "sparse_rank": 3, "rrf_score": 0.0328}, ...
              ], "denseCount": 20, "sparseCount": 20, "rrfK": 60}.
            `dense_rank` / `sparse_rank` can be null if the item only
            appeared on one leg.

        Examples:
            kdbx_hybrid_search(table="vectors", query="ACME counterparty exposure",
                              index="hnsw0", n=10)
            kdbx_hybrid_search(table="vectors", query="USDCAD hedge ticket",
                              index="hnsw0", n=10,
                              where={"date": {"gte": "2026.04.01"}})
        """
        return render_tool_output(await kdbx_hybrid_search_impl(
            table, query, index, n, where, rrf_k, search_params))

    return ['kdbx_hybrid_search']
