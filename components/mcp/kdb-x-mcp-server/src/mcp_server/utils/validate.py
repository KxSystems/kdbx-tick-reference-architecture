"""Validation using the gateway deployment catalog, supplied by the caller."""
from __future__ import annotations

import logging
from typing import Any, Dict, Optional

logger = logging.getLogger(__name__)

HDB_TARGETS = frozenset({"hdb", "all"})


def _has_date_filter(where: Optional[Dict[str, Any]]) -> bool:
    """Returns True if `where` carries any predicate on the virtual `date`
    column. Accepts every supported shape — scalar, 2-list within, structured
    tag-dict — because the q-side where-builder handles all of them."""
    if not where:
        return False
    if "date" not in where:
        return False
    v = where["date"]
    # Tag-dict form: at least one op must be present (an empty {} is not a filter).
    if isinstance(v, dict):
        return len(v) > 0
    # Bare scalar or list: counts as a filter regardless of value.
    return v is not None


def require_date_filter_on_hdb(
    table: str,
    target: str,
    where: Optional[Dict[str, Any]],
    partitioned_tables=(),
) -> None:
    """Raise ValueError when an HDB-targeted query on a date-partitioned
    table is missing a `date` predicate. No-op for RDB targets, non-
    partitioned tables, or queries that already include `date`."""
    if table not in partitioned_tables:
        return
    if target not in HDB_TARGETS:
        return
    if _has_date_filter(where):
        return
    raise ValueError(
        f"HDB queries on '{table}' must include a `date` filter to avoid scanning "
        f"every partition. Add a `date` predicate to `where`, for example:\n"
        f"  where={{\"date\": {{\"gte\": \"2026.04.01\"}}}}\n"
        f"  where={{\"date\": {{\"within\": [\"2026.04.01\", \"2026.04.30\"]}}}}\n"
        f"  where={{\"date\": \"2026.04.17\"}}              # single day"
    )


def warn_if_no_date_filter(
    tool: str,
    where: Optional[Dict[str, Any]],
) -> None:
    """Log (don't raise) when a search-style tool runs without a date
    predicate. Useful for observability: most production traffic should
    bound results to a recent window, even though the search index itself
    isn't partition-scanned."""
    if _has_date_filter(where):
        return
    logger.info(
        "%s: no `date` filter — search is unbounded in time. "
        "Consider where={\"date\": {\"gte\": \"...\"}} for production traffic.",
        tool,
    )
