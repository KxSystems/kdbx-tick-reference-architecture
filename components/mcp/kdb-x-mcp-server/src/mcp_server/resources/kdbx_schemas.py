import logging
from typing import List

from mcp.types import TextContent

from mcp_server.utils.kdbx import async_kdbx_connection

logger = logging.getLogger(__name__)


def _decode(v) -> str:
    return v.decode() if isinstance(v, (bytes, bytearray)) else str(v)


async def kdbx_schemas_impl() -> List[TextContent]:
    try:
        async with async_kdbx_connection() as conn:
            tables = (await conn('.api.tables')).py()
            schema = (await conn('.api.schema')).py()
            placement = (await conn('.catalog.placement')).py()
            partitioned = (await conn('.api.partitionedTables')).py()
            roles = (await conn('.catalog.roles`content`vectors')).py() if (await conn('all `content`vectors in key .catalog.roles')).py() else None

        out = [
            "KDBX QUERYABLE TABLES (via kdbx_query → .api.query)",
            "=" * 60,
            "",
        ]
        if not tables:
            out.append("No tables registered on the gateway.")
            return [TextContent(type="text", text="\n".join(out))]

        for t in tables:
            tname = _decode(t)
            out.append(f"{tname}")
            cols = schema.get(t, {})
            for col, typ in cols.items():
                cname = _decode(col)
                tch = chr(typ) if isinstance(typ, int) else _decode(typ)
                out.append(f"  {cname:<24s} {tch}")
            out.append("")

        out.extend([
            f"Allowed read tiers by table: {placement}",
            f"Date-partitioned tables (HDB queries require date): {partitioned}",
            (f"Content and vector roles, respectively: {roles}" if roles else "No text contract (content/vectors roles) on this gateway: search tools are not registered."),
            "Use kdbx_list_indexes for indexes actually advertised by the selected HDB.",
            "Filters: equality, within, in, comparison tags; discover columns above.",
            "Aggregations: avg, sum, min, max, count, dev, var, first, last, med.",
            "Raw staging tables are not part of the public query catalog.",
        ])
        return [TextContent(type="text", text="\n".join(out))]
    except Exception as e:
        logger.error(f"kdbx://schemas failed: {e}")
        return [TextContent(
            type="text",
            text=(
                "KDBX SCHEMA LOOKUP FAILED\n"
                + "=" * 60
                + f"\nError: {e}\n"
                "Verify the MCP server is pointed at GW and that .api.query is loaded."
            ),
        )]


def register_resources(mcp_server):
    @mcp_server.resource("kdbx://schemas")
    async def kdbx_schemas() -> List[TextContent]:
        """KDB-X platform table schemas, allowed aggregations, and known vector indexes —
        what `kdbx_query` and `kdbx_search` can target."""
        return await kdbx_schemas_impl()

    return ['kdbx://schemas']
