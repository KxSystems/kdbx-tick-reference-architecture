"""Where-dict helpers shared by kdbx_query / kdbx_search / kdbx_search_tokens.

Wraps strings (and strings inside structured op-dicts like
{"in": [...]} / {"within": [a, b]} / {"gte": "..."}) in kx.CharVector so
pykx forwards the raw chars instead of auto-converting them to q time types
(e.g. "20:00:00" -> q `second). The q-side .api.castFilterValues helper
then casts each char vector to the column's q type using the relevant
schema (.api.schema[tab] for structured query; .api.searchVecResultSchema /
.api.searchTokensResultSchema for the search dispatch).
"""
from __future__ import annotations

from typing import Any, Dict, Optional

import pykx as kx


WHERE_OPS = frozenset({"in", "within", "gte", "lte", "gt", "lt", "eq"})


def _wrap_scalar(v: Any) -> Any:
    if isinstance(v, str):
        return kx.CharVector(v)
    if isinstance(v, (list, tuple)):
        return [_wrap_scalar(x) for x in v]
    return v


def wrap_where_strings(where: Optional[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    if not where:
        return where
    out: Dict[str, Any] = {}
    for k, v in where.items():
        if isinstance(v, dict) and v and set(v.keys()).issubset(WHERE_OPS):
            out[k] = {op: _wrap_scalar(arg) for op, arg in v.items()}
        elif isinstance(v, (list, tuple)):
            out[k] = [_wrap_scalar(x) for x in v]
        elif isinstance(v, str):
            out[k] = kx.CharVector(v)
        else:
            out[k] = v
    return out
