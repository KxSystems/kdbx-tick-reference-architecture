"""TOON (Token-Oriented Object Notation) encoder — shared across the KDBX tools.

The MCP tools return one object with a list of row-objects inside (`data` /
`records`). Serialized as JSON that repeats every column name on every row —
the single biggest waste of an LLM's context window. TOON writes the column
names ONCE as a header, then one comma-separated line per row, so N rows cost
~1 copy of the keys instead of N (≈60% saving at a few hundred rows).

This lives in the server package (not the client bridge) so EVERY consumer —
the NIM bridge, a direct `curl` against the MCP endpoint, any MCP client — gets
the compact form. `render_tool_output` is the entry point tools call; set
MCP_TOON_OUTPUT=0 to fall back to plain JSON.

Pure stdlib on purpose: no new install dependency (offline KDBX boxes), and the
output shape stays under our control.
"""
from __future__ import annotations

import json
import os

# TOON is the default output. Set MCP_TOON_OUTPUT=0 (or false) for raw JSON.
TOON_ENABLED = os.environ.get("MCP_TOON_OUTPUT", "1") not in ("0", "false", "False", "")


def _scalar(v) -> str:
    if v is None:
        return ""
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return str(v)
    s = str(v).replace("\r\n", "\n").replace("\r", "\n")
    # Quote (CSV-style) if the value would break the one-record-per-line layout.
    if ("," in s) or ('"' in s) or ("\n" in s) or (s.strip() != s):
        s = '"' + s.replace('"', '""').replace("\n", "\\n") + '"'
    return s


def _cell(v) -> str:
    # Non-scalar cell (e.g. content.vectorID is a list) — inline as compact JSON.
    if isinstance(v, (dict, list)):
        return _scalar(json.dumps(v, separators=(",", ":")))
    return _scalar(v)


def _uniform_keys(v):
    """Return the shared key list if `v` is a non-empty list of dicts that all
    share the same keys (i.e. a table), else None."""
    if not isinstance(v, list) or not v or not all(isinstance(e, dict) for e in v):
        return None
    keys = list(v[0].keys())
    kset = set(keys)
    return keys if all(set(e.keys()) == kset for e in v[1:]) else None


def to_toon(obj, indent: int = 0) -> str:
    """Render a JSON-ish object as TOON. Falls back to compact JSON for shapes
    that don't compress (non-uniform lists)."""
    pad = "  " * indent

    def table(keys, rows, name=""):
        # Quote column names too: agg output names are caller/LLM-chosen and may
        # contain the ',' header delimiter, which would misread the column count.
        head = f"{pad}{name}[{len(rows)}]{{{','.join(_scalar(k) for k in keys)}}}:"
        body = [f"{pad}  " + ",".join(_cell(r[k]) for k in keys) for r in rows]
        return "\n".join([head, *body])

    if isinstance(obj, dict):
        lines = []
        for k, v in obj.items():
            keys = _uniform_keys(v)
            if keys is not None:
                lines.append(table(keys, v, name=k))
            elif isinstance(v, dict):
                lines.append(f"{pad}{k}:")
                lines.append(to_toon(v, indent + 1))
            elif isinstance(v, list):
                if all(not isinstance(e, (dict, list)) for e in v):
                    lines.append(f"{pad}{k}[{len(v)}]: " + ",".join(_cell(e) for e in v))
                else:
                    lines.append(f"{pad}{k}: " + json.dumps(v, separators=(",", ":")))
            else:
                lines.append(f"{pad}{k}: {_scalar(v)}")
        return "\n".join(lines)

    keys = _uniform_keys(obj)
    if keys is not None:
        return table(keys, obj)
    if isinstance(obj, list):
        return f"{pad}" + json.dumps(obj, separators=(",", ":"))
    return f"{pad}{_scalar(obj)}"


def render_tool_output(data) -> str:
    """Entry point for tools: render a result to the string a tool should return.

    TOON by default; raw pretty JSON when MCP_TOON_OUTPUT is off. A value that is
    already a string is passed through untouched (some tools pre-format their
    output). Returning a string makes FastMCP put it verbatim in the response
    `content`, so every consumer sees this exact text."""
    if isinstance(data, str):
        return data
    if not TOON_ENABLED:
        return json.dumps(data, indent=2, default=str)
    return to_toon(data)
