"""Shared error handling for the KDB-X tools.

Every gateway entry point (.kxgw.query, .api.query, .api.qsql, .api.meta, .api.searchVec ...)
reports a failure as an ``error`msg`` dictionary — ``error`` the message, ``msg`` the q error
when a query failed on a tier — and never (any more) as a signal; an older gateway still signals
the validation texts. A tool therefore meets three shapes:

  * an ``error`msg`` dictionary where a table was expected (one tier, or a GW-level error),
  * for ``target="all"``, a tier-keyed dictionary in which SOME or EVERY slot is such a
    dictionary (``rdb`hdb!(table; `error`msg!("No available HDB";""))``),
  * a raised exception (old gateways, pykx connection errors, Python-side validation).

This module gives all of them one classification and one response shape::

    {"status": "error", "error_type": <class>, "message": <text>, "hint": <text>, ...}

with ``error_type`` one of

  validation    the request was wrong: unknown table / column / target / tier, a missing or
                mistyped parameter, a forbidden or unparseable query, a table not placed on the
                requested target, a missing date filter
  unavailable   the gateway could not reach what it needed: no live tier connection, router
                or gateway not connected, no workers, queue full (query-scaling backpressure),
                a refused connection
  timeout       the request or the database timed out
  runtime       the query ran and failed on the tier ("RDB query failed: nosuchtable"), or an
                unexpected failure — the message carries the q error
  config        the MCP server itself is misconfigured (the embedding tools set this)

A tier-keyed result in which EVERY tier failed is an error (``errors`` holds the per-tier
entries); one in which only some failed is ``status: success`` with ``partial: true``, the
failed tiers under ``errors`` and the answering tiers under the data key, so a caller never
mistakes a failure for rows and never loses the rows that did come back.

ENCODE is the q-side envelope the structured tools evaluate on the gateway over the raw result,
decode() turns it into Python, and tiers_response() applies the all/partial rule.
"""
from __future__ import annotations

import json
from typing import Any, Callable, Dict, Mapping, Optional, Union

VALIDATION = "validation"
UNAVAILABLE = "unavailable"
TIMEOUT = "timeout"
RUNTIME = "runtime"
CONFIG = "config"

# Substrings (case-sensitive, as the gateway spells them) that place a message in a class.
# Order matters: the first class with a hit wins, validation before unavailable before timeout.
_MARKERS = (
    (VALIDATION, (
        "Unknown target", "Unknown tier", "Unknown table", "Unknown filter", "Unknown select column",
        "Unknown by column", "Unknown agg column", "Unknown where col", "Missing required param",
        "Invalid target", "Invalid kdb+ literal", "Forbidden", "Only select/exec", "Parse error",
        "Table is not available on requested target", "A tier!query dictionary", "must be a",
        "must be (", "must be >=", "must be <=", "must include a `date` filter", "cannot be empty",
        "params must be", "index not found", "does not exist", "No BM25 index", "BAD_REQUEST",
        "tokenized to zero tokens", "query must be a non-empty string", "Only q-SQL select/exec",
        "Multiple statements are not allowed", "Only read-only SELECT", "statement-modifying keyword",
    )),
    (UNAVAILABLE, (
        "No available", "No QP workers", "not connected", "disconnected", "Server busy",
        "gateway not connected", "Connection refused", "Connection reset", "connect failed",
        "UNAVAIL:", "BUSY:",
    )),
    (TIMEOUT, ("timed out", "Timed out", "timeout", "TIMEOUT:")),
    (CONFIG, ("EMBED_MODEL",)),
)

DEFAULT_HINTS: Dict[str, str] = {
    VALIDATION: "Check the arguments against the kdbx://schemas resource (tables, columns, allowed "
                "targets and aggregation functions) and the query guidance.",
    UNAVAILABLE: "The tier, router or gateway is down or busy. The gateway reconnects on its own "
                 "within a few seconds; retry shortly, or try another target.",
    TIMEOUT: "The request exceeded the gateway's or the database's timeout. Narrow the date range "
             "or the filters, or aggregate with by/aggs instead of pulling rows.",
    RUNTIME: "The query reached the tier and failed there; the message carries the q error.",
}


def classify(message: Any) -> str:
    """The error class of a message text (``runtime`` when no marker matches)."""
    text = message if isinstance(message, str) else str(message)
    for cls, markers in _MARKERS:
        if any(m in text for m in markers):
            return cls
    return RUNTIME


Hints = Optional[Mapping[str, Union[str, Callable[[str], Optional[str]]]]]


def error_response(message: Any, *, error_type: Optional[str] = None, hint: Optional[str] = None,
                   hints: Hints = None, **extra: Any) -> Dict[str, Any]:
    """The error dictionary a tool returns. ``hints`` maps a class to a tool-specific hint (a
    string or a callable of the message); the class default applies otherwise."""
    text = message if isinstance(message, str) else str(message)
    cls = error_type or classify(text)
    if hint is None and hints is not None:
        h = hints.get(cls)
        hint = h(text) if callable(h) else h
    if hint is None:
        hint = DEFAULT_HINTS.get(cls)
    out: Dict[str, Any] = {"status": "error", "error_type": cls, "message": text}
    if hint:
        out["hint"] = hint
    out.update(extra)
    return out


def exception_response(exc: BaseException, **kw: Any) -> Dict[str, Any]:
    """error_response for a caught exception (an old gateway's signal, a pykx error ...)."""
    return error_response(str(exc), **kw)


def is_error_dict(value: Any) -> bool:
    """A decoded (JSON) value that is a gateway error dictionary."""
    return isinstance(value, dict) and "error" in value


def reason(err: Mapping[str, Any]) -> str:
    """The text of an error dictionary: the error, with the q error when there is one
    ("HDB query failed: nosuchtable")."""
    e = err.get("error", "")
    e = e if isinstance(e, str) else str(e)
    m = err.get("msg", "")
    m = m if isinstance(m, str) else ("" if m is None else str(m))
    return f"{e}: {m}" if m else e


def error_entry(err: Mapping[str, Any]) -> Dict[str, Any]:
    """A per-tier error entry: the dictionary plus its class."""
    r = reason(err)
    return {"error": err.get("error", ""), "msg": err.get("msg", ""), "error_type": classify(r)}


# ── the q-side envelope ───────────────────────────────────────────────────
# Evaluated on the gateway over the raw result of an entry point: classifies the shape there,
# where q types are visible, and JSON-encodes only what the tool needs. ``m`` caps the rows.
#   `error`msg dictionary          -> shape `error, error/msg as strings
#   tier!result (an `all result)   -> shape `tiers, the tier names, per-tier row counts (0 for
#                                     an error slot) and the JSON of tier!(rows or error dict)
#   anything else                  -> shape `table, the row count (1 for an atom) and the JSON
# A keyed table's key is a table, not symbols, so it is not mistaken for a tier dictionary. No
# non-short-circuit ``and``: every ``key r`` sits behind its own type test.
REASON_Q = ('{[e] s:{$[10h=type x; x; -11h=type x; string x; .Q.s1 x]}; '
            'r:s e`error; m:$[`msg in key e; s e`msg; ""]; $[count m; r,": ",m; r]}')

ENCODE = """
{[r;m]
 str:{$[10h=type x; x; -11h=type x; string x; .Q.s1 x]};
 isErr:{$[99h=type x; $[11h=type key x; `error in key x; 0b]; 0b]};
 if[isErr r; :`shape`error`msg!(`error; str r`error; $[`msg in key r; str r`msg; ""])];
 if[99h=type r;
   if[11h=type key r;
     :`shape`tiers`counts`data!(`tiers; key r;
        {[isErr;v] $[isErr v; 0; count v]}[isErr] each value r;
        .j.j {[isErr;m;v] $[isErr v; v; m sublist v]}[isErr;m] each r)]];
 `shape`rowCount`data!(`table; $[0>type r; 1; count r]; .j.j $[0>type r; r; m sublist r])}
"""


def _text(x: Any) -> str:
    p = x.py() if hasattr(x, "py") else x
    return p.decode("utf-8") if isinstance(p, (bytes, bytearray)) else str(p)


def decode(encoded: Any) -> Dict[str, Any]:
    """The ENCODE envelope (a pykx dictionary) as Python:
    ``{"shape": "error", "error": str, "msg": str}``,
    ``{"shape": "tiers", "tiers": {tier: rows | error dict}, "counts": {tier: int}}`` or
    ``{"shape": "table", "total": int, "rows": list}``."""
    shape = _text(encoded["shape"])
    if shape == "error":
        return {"shape": "error", "error": _text(encoded["error"]), "msg": _text(encoded["msg"])}
    if shape == "tiers":
        names = [_text(t) for t in encoded["tiers"].py()]
        counts = [int(c) for c in encoded["counts"].py()]
        data = json.loads(_text(encoded["data"]))
        return {"shape": "tiers", "tiers": {t: data.get(t) for t in names}, "counts": dict(zip(names, counts))}
    return {"shape": "table", "total": int(encoded["rowCount"]), "rows": json.loads(_text(encoded["data"]))}


def decoded_error_response(decoded: Mapping[str, Any], *, hints: Hints = None, **extra: Any) -> Dict[str, Any]:
    """error_response for a decoded shape ``error``."""
    return error_response(reason({"error": decoded.get("error", ""), "msg": decoded.get("msg", "")}),
                          hints=hints, **extra)


def tiers_response(decoded: Mapping[str, Any], limit: int, *, data_key: str = "data",
                   hints: Hints = None, **extra: Any) -> Dict[str, Any]:
    """The tool response for a decoded shape ``tiers`` (``target="all"``):
    every tier failed -> status error (one class when the tiers agree, else runtime) with the
    per-tier ``errors``; some failed -> status success, ``partial: true``, ``errors`` for the
    failed tiers, the rows of the others under ``data_key``; none failed -> status success."""
    tiers: Dict[str, Any] = dict(decoded["tiers"])
    counts: Dict[str, int] = dict(decoded.get("counts", {}))
    errors = {t: v for t, v in tiers.items() if is_error_dict(v)}
    if tiers and len(errors) == len(tiers):
        classes = {classify(reason(e)) for e in errors.values()}
        cls = classes.pop() if len(classes) == 1 else RUNTIME
        message = "every tier failed: " + "; ".join(f"{t}: {reason(e)}" for t, e in errors.items())
        out = error_response(message, error_type=cls, hints=hints, **extra)
        out["errors"] = {t: error_entry(e) for t, e in errors.items()}
        return out
    data = {t: v for t, v in tiers.items() if t not in errors}
    out: Dict[str, Any] = {"status": "success", **extra, data_key: data}
    notes = []
    if errors:
        out["partial"] = True
        out["errors"] = {t: error_entry(e) for t, e in errors.items()}
        notes.append(f"{len(errors)} of {len(tiers)} tiers failed ({', '.join(errors)}); "
                     f"{data_key} covers {', '.join(data)} only.")
    truncated = {t: counts.get(t, 0) for t in data if counts.get(t, 0) > limit}
    if truncated:
        notes.append("Truncated to the first " + str(limit) + " rows per tier: "
                     + ", ".join(f"{t} has {n}" for t, n in truncated.items()) + ".")
    if notes:
        out["message"] = " ".join(notes)
    return out
