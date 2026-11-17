import logging
from typing import Any, Dict, List, Optional

import pykx as kx

from mcp_server.utils.kdbx import async_kdbx_connection
from mcp_server.utils.where import wrap_where_strings
from mcp_server.utils.validate import require_date_filter_on_hdb
from mcp_server.utils.toon import render_tool_output
from mcp_server.utils.errors import (ENCODE, VALIDATION, decode, decoded_error_response,
                                     exception_response, tiers_response)

logger = logging.getLogger(__name__)
MAX_ROWS_RETURNED = 1000      # hard ceiling — a caller can never exceed this
DEFAULT_ROWS_RETURNED = 50    # sample size when `limit` is not given

# Build the params dict on the GW, then dispatch it as a DIRECT call of .api.query:
# `conn('.api.query', params)` sends the list (".api.query"; params), which the
# gateway evaluates as .api.query[params].
#
# Why a direct call and not a wrapper lambda: under query-scaling the gateway
# suspends a client's sync message (-30!) only when the message is a direct call
# of a registered entry point (.kxgw.entryPoints — .api.query is one). A wrapper
# such as `{.api.query -9!x}` is not, so the gateway would run it synchronously
# over its own tier connections: correct result, but the GW blocks for the
# duration and the query bypasses the workers. The direct call keeps LLM traffic
# on the workers and the GW free.
#
# The params dict travels back through pykx as a K object (not -8!-serialised):
# an earlier pykx build signalled `nyi wrapping a returned dict whose `where`
# was a tag-dict alongside other keys; the pinned pykx round-trips every shape
# the e2e suite sends (where tag-dicts with cols/by/aggs), and the dict is only
# ever handed straight back to q, never converted to Python.
#
# Schema-driven coercion of `where` values lives in .api.castFilterValues
# (api.q) — legacy shapes (scalar/2-list) AND the tag-dict form. `by`/`aggs`
# are coerced to symbols here; .api.castFilterValues handles `where`.
_BUILD_PARAMS = """
{[t;tg;w;c;b;a;h]
 if[count w;
   k:$[11h=type key w; key w; `$key w];
   w:.api.castFilterValues[.api.schema t; k!value w]];
 if[count c; c:$[11h=type c; c; `$c]];
 if[count b; b:$[11h=type b; b; -11h=type b; b; `$b]];
 if[count a;
   ak:$[11h=type key a; key a; `$key a];
   toSym:{$[10h=type x; `$x; -11h=type x; x; '"agg value must be string or symbol"]};
   av:{[s;v] (s v 0; s v 1)}[toSym;] each value a;
   a:ak!av];
 // Dict-merge instead of mutation: `p[`cols]:c` errors with `type when the
 // dict's existing values are atoms and the new value is a list. Merging a
 // singleton dict with `,` builds a generic-list-of-values dict cleanly.
 p:`table`target!(t;tg);
 if[count w; p:p,(enlist `where)!enlist w];
 if[count c; p:p,(enlist `cols)!enlist c];
 if[count b; p:p,(enlist `by)!enlist b];
 if[count a; p:p,(enlist `aggs)!enlist a];
 if[h; p:p,(enlist `includeHeavy)!enlist h];
 p}
"""

# The dispatch is a direct call of the entry point (see above); under query-scaling
# the gateway's -30! deferral owns the IPC response.
_DISPATCH = ".api.query"

# Classify the shape on the gateway, truncate and JSON-encode (utils/errors.py ENCODE): a
# table, an `error`msg dictionary, or for target="all" a tier-keyed dictionary whose slots may
# be error dictionaries. Plain sync evaluation — .api.query has already resolved by this point,
# so no -30! is involved in this call.
_ENCODE = ENCODE


def _validation_hint(msg: str) -> str:
    if "must include a `date` filter" in msg:
        return "Date-partitioned HDB tables (content, vectors, trade) need a `date` predicate so q can prune partitions."
    if "Invalid target" in msg or "Unknown target" in msg or "Table is not available" in msg:
        return "target must be one of: rdb, hdb, all (or a tier a component registered) and the table must be placed on it — see kdbx://schemas."
    return "Use the kdbx://schemas resource to discover valid tables, columns, and allowed agg functions."


# tool-specific hints per error class (the class defaults apply to the rest)
_HINTS = {VALIDATION: _validation_hint}


async def kdbx_query_impl(table: str, target: str,
                         where: Optional[Dict[str, Any]] = None,
                         cols: Optional[List[str]] = None,
                         by: Optional[Any] = None,
                         aggs: Optional[Dict[str, List[str]]] = None,
                         include_heavy: bool = False,
                         limit: Optional[int] = None) -> Dict[str, Any]:
    try:
        # Default to a small sample; a caller can raise `limit` up to the hard
        # ceiling. Keeps unbounded "select from t" calls from shipping (and an
        # LLM from ingesting) thousands of rows.
        if limit is None:
            effective = DEFAULT_ROWS_RETURNED
        else:
            try:
                lim = int(limit)
            except (TypeError, ValueError):
                lim = DEFAULT_ROWS_RETURNED
            effective = DEFAULT_ROWS_RETURNED if lim <= 0 else min(lim, MAX_ROWS_RETURNED)
        # Hard rule: HDB-targeted queries on date-partitioned tables must
        # carry a `date` predicate. Caught here (before any IPC) so the
        # caller sees a precise message instead of waiting for a full scan.

        where_arg = wrap_where_strings(where) if where else kx.q('()!()')
        cols_arg = kx.SymbolVector(cols) if cols else kx.SymbolVector([])
        # by may arrive as str or list-of-str
        if by is None or by == [] or by == "":
            by_arg = kx.SymbolVector([])
        elif isinstance(by, str):
            by_arg = kx.SymbolAtom(by)
        else:
            by_arg = kx.SymbolVector(list(by))
        # aggs: pass through as Python dict; q-side _BUILD_PARAMS coerces
        # string func/col into symbols.
        aggs_arg = aggs if aggs else kx.q('()!()')
        heavy_arg = kx.BooleanAtom(bool(include_heavy))

        async with async_kdbx_connection() as conn:
            partitioned = (await conn(".api.partitionedTables")).py()
            partitioned = [x.decode() if isinstance(x, bytes) else str(x) for x in partitioned]
            require_date_filter_on_hdb(table, target, where, partitioned)
            params = await conn(
                _BUILD_PARAMS,
                kx.SymbolAtom(table),
                kx.SymbolAtom(target),
                where_arg,
                cols_arg,
                by_arg,
                aggs_arg,
                heavy_arg,
            )
            # (".api.query"; params): a direct entry-point call, so under
            # query-scaling the gateway defers it to a worker and stays free.
            result = await conn(_DISPATCH, params)
            encoded = await conn(_ENCODE, result, effective)

        decoded = decode(encoded)
        if decoded["shape"] == "error":
            # the gateway RETURNED the error dictionary (every .api.* entry point does; an
            # older gateway signals instead and lands in the except below — same classification)
            logger.warning(f"kdbx_query: gateway error: {decoded['error']} {decoded['msg']}")
            return decoded_error_response(decoded, hints=_HINTS)
        if decoded["shape"] == "tiers":
            # target="all": every tier failed -> error; some failed -> partial success
            return tiers_response(decoded, effective, hints=_HINTS)

        total = decoded["total"]
        if total == 0:
            return {"status": "success", "data": [], "message": "No rows returned"}

        rows = decoded["rows"]
        if total > effective:
            logger.info(f"kdbx_query: returning {effective} of {total} rows")
            return {
                "status": "success",
                "data": rows,
                "message": (
                    f"Showing first {effective} of {total} matching rows. "
                    f"Raise `limit` (max {MAX_ROWS_RETURNED}) for more, or use "
                    f"`by`/`aggs` to summarise instead of pulling raw rows."
                ),
            }
        logger.info(f"kdbx_query: returning {total} rows")
        return {"status": "success", "data": rows}

    except Exception as e:
        # an old gateway's signal, the client-side date rule, or a connection failure:
        # classified exactly like a returned error dictionary (utils/errors.py)
        logger.error(f"kdbx_query failed: {e}")
        return exception_response(e, hints=_HINTS)


def register_tools(mcp_server):
    # structured_output=False → FastMCP puts the tool's returned string verbatim
    # in the response `content`, so every consumer (NIM bridge, direct curl, any
    # MCP client) receives the compact TOON rendering, not repeated-key JSON.
    @mcp_server.tool(structured_output=False)
    async def kdbx_query(
        table: str,
        target: str = "rdb",
        where: Optional[Dict[str, Any]] = None,
        cols: Optional[List[str]] = None,
        by: Optional[Any] = None,
        aggs: Optional[Dict[str, List[str]]] = None,
        include_heavy: bool = False,
        limit: Optional[int] = None,
    ) -> str:
        """
        Query the KDB-X platform via the gateway's structured API (.api.query on GW).

        Builds a safe q parse-tree functional select (`?[t; w; b; c]`) from the
        provided params. The gateway validates every field — unknown tables,
        columns, or aggregation functions are rejected with a clear error before
        any q is executed. **Only select** is allowed: there is no path through
        this tool that can update, upsert, delete, or evaluate arbitrary q.

        HARD RULE for HDB targets: queries against date-partitioned tables
        (content, vectors, energy) on `target="hdb"` or `target="all"` MUST
        include a `date` filter in `where`. Without it, q walks every on-disk
        partition before the filter runs — fatal for chatbot latency on a
        multi-year HDB. The MCP rejects these calls before any IPC happens.
        The RDB has no partitioning so the rule doesn't apply to `target="rdb"`.

        Temporal types accepted (server-side cast via .api.castFilterValues):
          s  symbol         g  guid            p  timestamp 2026.04.17D15:30:00.000
          m  month  2026.04m                   d  date      2026.04.17
          z  datetime (deprecated)             n  timespan  0D15:30:00.000
          u  minute 15:30                      v  second    15:30:00
          t  time   15:30:00.000

        For full syntax and worked examples, see: file://guidance/kdbx-queries

        Args:
            table:  Table name (e.g. "trade", "content"). Must exist in the schema registry.
            target: One of "rdb", "hdb", "all" (every registered tier; a component may add tiers such as "idb").
            where:  Optional column filters. Three accepted shapes (all schema-
                    coerced server-side so strings flow naturally):
                      1. Scalar value:        {"sym": "AAPL"}              (equality)
                      2. 2-element list:      {"time": ["15:34", "15:35"]} (within)
                      3. Structured tag-dict: {"sym":  {"in":     ["AAPL","MSFT"]}}
                                              {"date": {"within": ["2026.04.01","2026.04.30"]}}
                                              {"date": {"gte":    "2026.04.01"}}
                                              {"date": {"gte": "...", "lte": "..."}}
                    Ops: in, within, gte, lte, gt, lt, eq. Unknown ops or
                    columns are rejected with a clear error. For partitioned
                    HDB tables (content / vectors / trade), use the virtual
                    `date` column for partition-pruned range filters.
            cols:   Optional list of columns to project. Empty/null returns all columns
                    EXCEPT heavy ones (see include_heavy). Ignored if `aggs` is
                    provided (aggs define the projection). To get a heavy column,
                    either list it here explicitly or set include_heavy=True.
            by:     Optional group-by column or list of columns. Example: ["sym"] or
                    ["sym", "tradeDate"]. When set, the result is keyed by these columns.
            aggs:   Optional aggregations as {output_name: [func, source_col]}.
                    Allowed funcs: avg, sum, min, max, count, dev, var, first, last, med.
                    Use "i" as the source col for row-count style aggs.
                    Example: {"avgPx": ["avg", "price"], "n": ["count", "i"]}.
            include_heavy: When True, an all-columns query (empty `cols`) keeps the
                    large payload columns — vectors's denseVector (2048 floats)
                    and tokens (sparse dict). Default False: they're dropped so the
                    DB never ships them. Only set this if you specifically need the
                    raw vectors/tokens; it bloats an LLM's context badly.
            limit:  Max rows to return. Default 50 — a SAMPLE, not the full set.
                    Only raise it (up to 1000) when the user genuinely needs more
                    rows. To answer "how many" / totals / averages, do NOT raise
                    the limit and read rows — use `by`/`aggs` to compute it in the
                    DB and return a handful of summary rows instead.

        Returns:
            A compact TOON table (status/message fields, then a `data[N]{cols}:`
            block with one row per line) on success. At most `limit` rows (default
            50, hard ceiling 1000); `message` reports the total when the result was
            truncated to the sample. With target="all", `data` is keyed by tier;
            when some tiers failed the result is still `status: success` with
            `partial: true` and the failed tiers under `errors`, and when every tier
            failed it is an error. On error: status, error_type (validation |
            unavailable | timeout | runtime), message and a hint.

        Examples:
            # All trades for AAPL on RDB:
            kdbx_query(table="energy", where={"sym": "AAPL"})

            # Average price and total notional grouped by sym:
            kdbx_query(table="energy", target="rdb",
                      by=["sym"],
                      aggs={"avgPx": ["avg", "price"], "tot": ["sum", "notional"]})

            # Time-range slice with selected columns from both RDB and HDB:
            kdbx_query(table="energy", target="all",
                      where={"time": ["15:30", "16:00"]},
                      cols=["time", "sym", "notional"])

            # Multi-value scalar membership + open-ended range:
            kdbx_query(table="energy", target="hdb",
                      where={"sym":       {"in":  ["AAPL", "MSFT", "GOOG"]},
                             "tradeDate": {"gte": "2026.04.01"}})

        Discover what's queryable via the kdbx://schemas resource.
        """
        return render_tool_output(
            await kdbx_query_impl(table, target, where, cols, by, aggs, include_heavy, limit))

    return ['kdbx_query']
