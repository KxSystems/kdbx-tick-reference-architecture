import json
import logging
from typing import Any, Dict, List, Optional

import pykx as kx

from mcp_server.utils.kdbx import async_kdbx_connection
from mcp_server.utils.embeddings import kdbx_embed_query
from mcp_server.utils.where import wrap_where_strings
from mcp_server.utils.validate import warn_if_no_date_filter
from mcp_server.utils.toon import render_tool_output

logger = logging.getLogger(__name__)
REQUIRES_SEARCH = True   # registered only when .api.searchVec exists on the gateway (dual-mode)
MAX_ROWS_RETURNED = 1000

# Content columns returned by default (the output projection, applied in Python).
# `date` is always appended. The chunk->message fuse reads each row's vectorID
# internally, but the full query fetches every column, so no projection is
# needed for the fuse to work.
DEFAULT_CONTENT_COLS = [
    "eventTime", "sourceID", "recordID", "content", "sourceType", "sourceURI", "metadata",
]


_BUILD_SEARCH_PARAMS = """
{[v;q;tbl;idx;n;w;ov;sp]
 p:`vector`query`table`index!(v;q;`$tbl;`$idx);
 if[not null n; p:p,(enlist `n)!enlist n];
 if[count w;
   wk:$[11h=type key w; key w; `$key w];
   p:p,(enlist `where)!enlist .api.castFilterValues[.api.searchVecResultSchema; wk!value w]];
 if[not null ov; p:p,(enlist `n_overfetch)!enlist ov];
 if[count sp; p:p,(enlist `searchParams)!enlist sp];
 p}
"""

_ENCODE_SEARCH = """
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

# Build the content-lookup .api.query params. `date` MUST be the FIRST key in the
# where dict: content is date-partitioned and q applies where sub-phrases
# left-to-right, so the partition (`date`) constraint has to lead or q can't
# eliminate partitions before the vectorID membership test runs. dates + vids
# are harvested from the search hits; both go in as `in` filters (date prunes
# to exactly the hit partitions; vectorID is a list column → membership via
# .api.i.cellMatchFn). `dates` arrive as ISO strings from .j.j and are cast by
# .api.castFilterValues.
#
# We deliberately do NOT put `cols` in this params dict. pykx fails to wrap a
# returned params dict that carries BOTH a tag-dict `where` (in/within/...) AND
# another key (`cols`) — the result-factory signals `nyi. A where-only (3-key)
# dict wraps fine. So we fetch all content columns and project to `content_cols`
# in Python (`_fuse`). content has no heavy vector columns, so this is cheap.
#
# `rt` (sourceType) is optional corpus scoping: since ingested documents and
# records share the `content` table (discriminated by `sourceType` — `content` vs
# `doc`), passing rt="doc"/"content" restricts the lookup to one corpus. It's added
# as an `in`-tag-dict (not a scalar) so every `where` value stays a 99h tag-dict
# — a uniform inner dict wraps cleanly; mixing a scalar atom in risks the pykx
# result-factory `nyi seen with heterogeneous returned param dicts.
_BUILD_CHAT_PARAMS = """
{[vids;dates;rt]
 w:`date`vectorID!((enlist`in)!enlist dates; (enlist`in)!enlist vids);
 if[count rt; w:w,(enlist`sourceType)!enlist (enlist`in)!enlist enlist rt];
 w:.api.castFilterValues[.api.schema .catalog.roles`content; w];
 `table`target`where!(.catalog.roles`content;`hdb;w)}
"""

_ENCODE_CHAT = "{[r;m] `rowCount`data!(count r; .j.j m sublist r)}"


def _decode(x: Any) -> str:
    p = x.py() if hasattr(x, "py") else x
    return p.decode("utf-8") if isinstance(p, (bytes, bytearray)) else str(p)


def _fuse(search_rows: List[Dict[str, Any]],
          chat_rows: List[Dict[str, Any]],
          projection: List[str]) -> List[Dict[str, Any]]:
    """Attach each matched content message to its best-ranked chunk, projecting
    each output row to `projection` (+ the three fuse-added fields).

    The search hits are already ordered best-first by the index, so chunk
    rank = position. A message matches if any id in its vectorID list is a
    returned chunk; it inherits the best (lowest) rank — and that chunk's
    distance — among its matches. Rank-based ranking is metric-agnostic, so
    we don't have to know whether higher or lower `distance` means closer.
    chat_rows carry every column (the q params omit `cols` — see
    _BUILD_CHAT_PARAMS), so projection happens here."""
    chunk_rank: Dict[str, Dict[str, Any]] = {}
    for rank, hit in enumerate(search_rows):
        vid = hit.get("vectorID")
        if vid is not None and vid not in chunk_rank:
            chunk_rank[vid] = {"rank": rank, "distance": hit.get("distance")}

    fused: List[tuple] = []
    for row in chat_rows:
        vids = row.get("vectorID") or []
        if isinstance(vids, str):           # defensive: single-id cell
            vids = [vids]
        matched = [(chunk_rank[v]["rank"], chunk_rank[v]["distance"], v)
                   for v in vids if v in chunk_rank]
        if not matched:
            continue
        best_rank, best_dist, best_vid = min(matched, key=lambda t: t[0])
        out = {k: row.get(k) for k in projection if k in row}
        out["distance"] = best_dist
        out["matchedVectorID"] = best_vid
        out["matchedChunkCount"] = len(matched)
        fused.append((best_rank, out))

    fused.sort(key=lambda t: t[0])
    return [r for _, r in fused]


async def kdbx_search_content_impl(
    query: str,
    index: str = "hnsw0",
    search_table: Optional[str] = None,
    n: Optional[int] = None,
    where: Optional[Dict[str, Any]] = None,
    n_overfetch: Optional[int] = None,
    content_cols: Optional[List[str]] = None,
    record_type: Optional[str] = None,
    search_params: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    # Resolve the two storage roles from the connected gateway.
    content_table = None
    try:
        warn_if_no_date_filter("kdbx_search_content", where)

        # Embed outside the kdb scope (first-call model load can be slow).
        query_vector = await kdbx_embed_query(query)

        n_arg = kx.LongAtom(int(n)) if n is not None else kx.q("0N")
        ov_arg = kx.LongAtom(int(n_overfetch)) if n_overfetch is not None else kx.q("0N")
        where_arg = wrap_where_strings(where) if where else kx.q("()!()")
        search_params_arg = search_params if search_params else kx.q("()!()")

        # Output projection (applied in Python — the q params can't carry
        # `cols`, see _BUILD_CHAT_PARAMS). Always include `date`: it's the
        # partition key, cheap, and handy for the caller.
        projection = list(content_cols) if content_cols else list(DEFAULT_CONTENT_COLS)
        if "date" not in projection:
            projection.append("date")

        async with async_kdbx_connection() as conn:
            roles = (await conn(".catalog.roles`content`vectors")).py()
            content_table, vector_table = [_decode(x) for x in roles]
            if search_table is not None and search_table != vector_table:
                raise ValueError("search_table must match the configured vector role")
            search_table = vector_table
            # ── Leg 1: dense search → chunk ids + dates + distance ──────────
            sp = await conn(
                _BUILD_SEARCH_PARAMS,
                kx.FloatVector(query_vector),
                kx.CharVector(query),
                kx.CharVector(search_table),
                kx.CharVector(index),
                n_arg,
                where_arg,
                ov_arg,
                search_params_arg,
            )
            search_res = await conn(".api.searchVec", sp)   # sole expr → -30! owns it
            search_enc = await conn(_ENCODE_SEARCH, search_res, MAX_ROWS_RETURNED)

            if not bool(search_enc["ok"]):
                return {"status": "error", "table": content_table, "searchTable": search_table,
                        "message": _decode(search_enc["message"])}

            search_rows = json.loads(_decode(search_enc["data"]))
            if not search_rows:
                return {"status": "success", "table": content_table, "searchTable": search_table,
                        "query": query, "chunkHits": 0, "messageCount": 0,
                        "records": [], "message": "No results from index search"}

            vids = sorted({r["vectorID"] for r in search_rows if r.get("vectorID") is not None})
            dates = sorted({r["date"] for r in search_rows if r.get("date") is not None})

            # ── Leg 2: pull the messages those chunks map to ───────────────
            # Wrap each id/date as a CharVector so pykx forwards raw chars
            # (a bare list of str would auto-convert to a symbol vector); the
            # q side then casts via .api.castFilterValues. Same reasoning as
            # utils/where.wrap_where_strings.
            cp = await conn(
                _BUILD_CHAT_PARAMS,
                [kx.CharVector(v) for v in vids],
                [kx.CharVector(d) for d in dates],
                kx.CharVector(record_type) if record_type else kx.CharVector(""),
            )
            chat_res = await conn(".api.query", cp)         # sole expr → -30! owns it
            chat_enc = await conn(_ENCODE_CHAT, chat_res, MAX_ROWS_RETURNED)

        chat_rows = json.loads(_decode(chat_enc["data"]))
        records = _fuse(search_rows, chat_rows, projection)

        out: Dict[str, Any] = {
            "status": "success",
            "table": content_table,
            "searchTable": search_table,
            "query": query,
            "chunkHits": len(search_rows),
            "messageCount": len(records),
            "records": records,
        }
        if int(chat_enc["rowCount"]) > MAX_ROWS_RETURNED:
            out["message"] = (
                f"content lookup hit the {MAX_ROWS_RETURNED}-row cap — "
                f"narrow the date range or lower n"
            )
        return out

    except Exception as e:
        logger.error(f"kdbx_search_content failed: {e}")
        msg = str(e)
        if "EMBED_MODEL" in msg:
            return {"status": "error", "error_type": "config", "message": msg,
                    "hint": "Set EMBED_MODEL (and EMBED_DIMS) to match the indexer."}
        if any(s in msg for s in (
            "Unknown table", "Missing required param", "must be a symbol",
            "index not found", "does not exist", "Unknown where col",
            "Unknown filter operator",
        )):
            return {"status": "error", "error_type": "validation", "table": content_table,
                    "message": msg,
                    "hint": "Check kdbx://schemas and kdbx_list_indexes for valid index names."}
        return {"status": "error", "table": content_table, "message": msg}


def register_tools(mcp_server):
    # structured_output=False → FastMCP puts the returned string verbatim in
    # the response content, so every consumer gets the compact TOON rendering.
    @mcp_server.tool(structured_output=False)
    async def kdbx_search_content(
        query: str,
        index: str = "hnsw0",
        search_table: Optional[str] = None,
        n: Optional[int] = None,
        where: Optional[Dict[str, Any]] = None,
        n_overfetch: Optional[int] = None,
        content_cols: Optional[List[str]] = None,
        record_type: Optional[str] = None,
        search_params: Optional[Dict[str, Any]] = None,
    ) -> str:
        """Search normalized content through the deployment's configured vector role.

        Embeds query, retrieves ranked chunks and joins their content records using
        vectorID and hit dates. Defaults to live catalog roles; search_table, if
        supplied, must match the vector role. index defaults to hnsw0; discover
        alternatives with kdbx_list_indexes. n counts chunks; messageCount counts
        matching source records and may differ. content_cols controls projection.
        record_type optionally filters sourceType during the content lookup;
        it is a post-search filter, so fewer than n results may remain. where
        filters index result columns (date/vectorID/distance), not arbitrary
        content metadata. n_overfetch expands the candidate set (maximum 32).
        search_params supplies optional CAGRA tuning. Returns status, query,
        table, searchTable, chunkHits, messageCount and records, or an error.

        Example: kdbx_search_content(query="cooling system maintenance", n=10)
        """
        return render_tool_output(await kdbx_search_content_impl(
            query, index, search_table, n, where, n_overfetch, content_cols,
            record_type, search_params))

    return ['kdbx_search_content']
