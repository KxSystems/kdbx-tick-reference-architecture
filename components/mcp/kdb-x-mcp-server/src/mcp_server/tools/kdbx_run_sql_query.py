import logging
import re
import pykx as kx
import json
from typing import Dict, Any
from mcp_server.utils.kdbx import get_kdb_connection
from mcp_server.utils.errors import exception_response
from mcp_server.utils.toon import render_tool_output

logger = logging.getLogger(__name__)
MAX_ROWS_RETURNED = 1000
# Registered only when the connected process has the SQL interface (.s.e): the tool sends
# .s.e to it, so on a gateway (no data, no .s) it could never succeed and is left out.
REQUIRES_SQL = True

# Statement-modifying keywords. Matched on word boundaries so an identifier that
# merely contains one (a "created" column, a "dropped_flag") isn't rejected.
_DANGEROUS_RE = re.compile(
    r'\b(INSERT|UPDATE|DELETE|DROP|TRUNCATE|ALTER|CREATE|GRANT|REVOKE|MERGE|UPSERT|EXEC|CALL|COPY|ATTACH)\b'
)


def _validate_select(sqlSelectQuery: str) -> None:
    """Reject anything that isn't a single read-only SELECT/WITH statement.

    The previous check was vacuous:

        for keyword in dangerous_keywords:
            if keyword in query_upper and not query_upper.startswith('SELECT'):
                raise ValueError(...)

    Any query beginning with SELECT skipped EVERY keyword check and was passed
    verbatim to .s.e, so `SELECT 1; DROP TABLE t` sailed through. Unlike
    .api.qsql there is no parse-tree guard behind this at all — .s.e gets the
    raw string.
    """
    q = sqlSelectQuery.strip().rstrip(';').strip()
    if not q:
        raise ValueError("Empty query")

    upper = q.upper()
    if not (upper.startswith('SELECT') or upper.startswith('WITH')):
        raise ValueError("Only read-only SELECT (or WITH ... SELECT) queries are allowed")

    # No statement chaining: one trailing ';' was stripped above, so anything
    # left means a second statement.
    if ';' in q:
        raise ValueError("Multiple statements are not allowed")

    hit = _DANGEROUS_RE.search(upper)
    if hit:
        raise ValueError(f"Query contains a statement-modifying keyword: {hit.group(1)}")


async def run_query_impl(sqlSelectQuery: str) -> Dict[str, Any]:
    try:
        _validate_select(sqlSelectQuery)

        conn = get_kdb_connection()
        result = conn('{r:.s.e x;`rowCount`data!(count r;.j.j y sublist r)}', kx.CharVector(sqlSelectQuery), MAX_ROWS_RETURNED)
        total = int(result['rowCount'])
        if 0==total:
            return {"status": "success", "data": [], "message": "No rows returned"}
        # parse json result
        rows = json.loads(result['data'].py().decode('utf-8'))
        if total > MAX_ROWS_RETURNED:
            logger.info(f"Table has {total} rows. Query returned truncated data to {MAX_ROWS_RETURNED} rows.")
            return {
                "status": "success",
                "data": rows,
                "message": f"Showing first {MAX_ROWS_RETURNED} of {total} rows",
            }

        logger.info(f"Query returned {total} rows.")
        return {"status": "success", "data": rows}

    except Exception as e:
        logger.error(f"Query failed: {e}")
        if ".s.e" in str(e):
            logger.error("It looks like the SQL interface is not loaded. You can load it manually by running .s.init[]:")
            return {
                "status": "error",
                "error_type": "sql_interface_not_loaded",
                "message": "It looks like the SQL interface is not loaded in the KDB-X database. Please initialize it by running `.s.init[]` in your KDB-X session, or contact your system administrator.",
                "technical_details": str(e)
            }
        return exception_response(e)


def register_tools(mcp_server):
    # structured_output=False → FastMCP puts the returned string verbatim in
    # the response content, so every consumer gets the compact TOON rendering.
    @mcp_server.tool(structured_output=False)
    async def kdbx_run_sql_query(query: str) -> str:
        """
        Execute a SQL query and return structured results only to be used on kdb and not on kdbai.

        This function processes SQL SELECT statements to retrieve data from the underlying
        database. It parses the query, executes it against the data source, and returns
        the results in a structured format suitable for further analysis or display.

        Use the kdbx_sql_query_guidance resource when creating queries


        Supported query types:
            - SELECT statements with column specifications
            - WHERE clauses for filtering
            - ORDER BY for result sorting
            - LIMIT for result pagination
            - Basic aggregation functions (COUNT, SUM, AVG, etc.)

        For query syntax and examples, see: file://guidance/kdbx-sql-queries

        Args:
            query (str): SQL SELECT query string to execute. Must be a valid SQL statement
                        following standard SQL syntax conventions.

        Returns:
            Dict[str, Any]: Query execution results.
        """
        return render_tool_output(await run_query_impl(sqlSelectQuery=query))

    return ['kdbx_run_sql_query']