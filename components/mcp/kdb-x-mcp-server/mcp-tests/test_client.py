"""mcp-test — exercise the KDBX MCP server over the wire, like an LLM client.

Connects to a running MCP server (default: streamable-http at
http://127.0.0.1:8000/mcp) and provides four subcommands:

  list                   — dump tools, prompts, resources
  call <tool> --args J   — invoke a single tool with literal JSON args
  suite [--filter S]     — run the canned scenarios in CASES
  qsuite [--file Q]      — run the shared NL query set (queries.json), record
                           pass/fail + latency per query to a results file
  accuracy [--tool T]    — held-out-message retrieval accuracy: recall@k + MRR
                           over auto-labeled samples (ground truth = each
                           message's own content.vectorID). Compare search tools.
  chat "<prompt>"        — LLM-driven loop using Anthropic; needs
                           ANTHROPIC_API_KEY and the optional `llm-test` extra

Every server round-trip prints its wall-time (ms) to stderr, so stdout stays
clean for piping while timings still show on the terminal.

Run from components/mcp/kdb-x-mcp-server/ (or set MCP_TEST_URL / --url):
    uv run python mcp-tests/test_client.py list
    uv run python mcp-tests/test_client.py suite
    uv run python mcp-tests/test_client.py chat "average consumption by sym on the RDB?"
"""
from __future__ import annotations

import argparse
import asyncio
import csv
import json
import os
import random
import sys
import time
from contextlib import asynccontextmanager
from datetime import datetime
from pathlib import Path
from typing import Any

from mcp import ClientSession
from mcp.client.streamable_http import streamablehttp_client


DEFAULT_URL = os.environ.get("MCP_TEST_URL", "http://127.0.0.1:8000/mcp")


# ── canned suite ─────────────────────────────────────────────────────────
# Each case: (label, tool_name, args, validator(parsed_response) -> bool[, requires]).
# Validators take the parsed JSON dict the tool returned (or {} if it didn't return JSON) and
# assert success/error shape — intentionally loose so the suite still passes when a table has
# no rows for a given filter. `requires` is an optional dict: {"table": name} skips the case
# when kdbx_meta does not list that table (the dual-mode text contract is optional), and a case
# whose tool is not registered on the server is skipped too (search tools exist only when the
# gateway exposes .api.searchVec). The tables below are the repository's sample schema
# (energy, weather, weatherHeatIndex) plus dual-mode's content/vectors.
CASES: list[tuple] = [
    ("kdbx_query: energy on rdb",
     "kdbx_query", {"table": "energy", "target": "rdb"},
     lambda r: r.get("status") == "success"),

    ("kdbx_query: content unavailable on rdb (hdb-only role, or no text contract)",
     "kdbx_query", {"table": "content", "target": "rdb"},
     lambda r: r.get("status") == "error"),

    ("kdbx_query: agg by sym",
     "kdbx_query", {"table": "energy", "target": "rdb", "by": ["sym"],
                   "aggs": {"avgC": ["avg", "consumption"], "n": ["count", "i"]}},
     lambda r: r.get("status") == "success"),

    ("kdbx_query: where + cols",
     "kdbx_query", {"table": "energy", "target": "rdb",
                   "where": {"consumption": {"gte": 0}},
                   "cols": ["time", "sym", "consumption"]},
     lambda r: r.get("status") == "success"),

    ("kdbx_query: rdb+hdb fan-out (target all)",
     "kdbx_query", {"table": "energy", "target": "all",
                   "where": {"date": {"gte": "2020.01.01"}}},
     lambda r: r.get("status") == "success"),

    ("kdbx_query: rejects unknown table",
     "kdbx_query", {"table": "definitely_not_a_table", "target": "rdb"},
     lambda r: r.get("status") == "error"),

    ("kdbx_query: rejects bad target",
     "kdbx_query", {"table": "energy", "target": "wrongtarget"},
     lambda r: r.get("status") == "error"),

    ("kdbx_query: rejects the removed target name both",
     "kdbx_query", {"table": "energy", "target": "both"},
     lambda r: r.get("status") == "error"),

    # ── structured WHERE operators (in / gte / within tag-form) ──────────
    ("kdbx_query: where in (multi-value)",
     "kdbx_query", {"table": "weather", "target": "rdb",
                   "where": {"sym": {"in": ["LONDON", "PARIS", "NEWYORK"]}}},
     lambda r: r.get("status") == "success"),

    ("kdbx_query: where gte (open-ended)",
     "kdbx_query", {"table": "energy", "target": "hdb",
                   "where": {"date": {"gte": "2020.01.01"}}},
     lambda r: r.get("status") == "success"),

    ("kdbx_query: where within (tag form)",
     "kdbx_query", {"table": "energy", "target": "rdb",
                   "where": {"time": {"within": ["00:00:00", "23:59:59"]}}},
     lambda r: r.get("status") == "success"),

    ("kdbx_query: where rejects unknown op",
     "kdbx_query", {"table": "energy", "target": "rdb",
                   "where": {"sym": {"like": "A"}}},
     lambda r: r.get("status") == "error"),

    # ── HDB date-filter enforcement ──────────────────────────────────────
    ("kdbx_query: hdb without date is rejected",
     "kdbx_query", {"table": "energy", "target": "hdb"},
     lambda r: r.get("status") == "error"
               and "date" in (r.get("message") or "").lower()),

    ("kdbx_query: all without date is rejected",
     "kdbx_query", {"table": "energy", "target": "all"},
     lambda r: r.get("status") == "error"
               and "date" in (r.get("message") or "").lower()),

    ("kdbx_query: hdb with date passes",
     "kdbx_query", {"table": "energy", "target": "hdb",
                   "where": {"date": {"gte": "2020.01.01"}}},
     lambda r: r.get("status") == "success"),

    ("kdbx_query: rdb without date is fine (no partitions)",
     "kdbx_query", {"table": "energy", "target": "rdb"},
     lambda r: r.get("status") == "success"),

    # ── tag-dict where + extra key (cols/by/aggs) ────────────────────────
    ("kdbx_query: where(gte) + cols",
     "kdbx_query", {"table": "energy", "target": "hdb",
                   "where": {"date": {"gte": "2020.01.01"}},
                   "cols": ["date", "sym", "consumption"]},
     lambda r: r.get("status") == "success"),

    ("kdbx_query: where(gte) + by + aggs",
     "kdbx_query", {"table": "energy", "target": "hdb",
                   "where": {"date": {"gte": "2020.01.01"}},
                   "by": ["sym"],
                   "aggs": {"avgC": ["avg", "consumption"], "n": ["count", "i"]}},
     lambda r: r.get("status") == "success"),

    # ── schema discovery ─────────────────────────────────────────────────
    ("kdbx_meta: lists the tables",
     "kdbx_meta", {},
     lambda r: r.get("status") == "success"),

    ("kdbx_meta: describes energy",
     "kdbx_meta", {"table": "energy"},
     lambda r: r.get("status") == "success" and "meta" in r),

    # ── heavy-column default drop (denseVector/tokens) + opt-in (dual-mode) ──
    ("kdbx_query: vectors default drops denseVector/tokens",
     "kdbx_query", {"table": "vectors", "target": "hdb",
                   "where": {"date": {"gte": "2020.01.01"}}},
     lambda r: r.get("status") == "success" and bool(r.get("data"))
               and "denseVector" not in r["data"][0]
               and "tokens" not in r["data"][0],
     {"table": "vectors"}),

    ("kdbx_query: vectors include_heavy keeps them",
     "kdbx_query", {"table": "vectors", "target": "hdb",
                   "where": {"date": {"gte": "2020.01.01"}}, "include_heavy": True},
     lambda r: r.get("status") == "success" and bool(r.get("data"))
               and "denseVector" in r["data"][0]
               and "tokens" in r["data"][0],
     {"table": "vectors"}),

    ("kdbx_query: vectors explicit denseVector col kept",
     "kdbx_query", {"table": "vectors", "target": "hdb",
                   "where": {"date": {"gte": "2020.01.01"}},
                   "cols": ["date", "vectorID", "denseVector"]},
     lambda r: r.get("status") == "success" and bool(r.get("data"))
               and "denseVector" in r["data"][0],
     {"table": "vectors"}),

    # ── search tools (registered only when the gateway has .api.searchVec) ──
    ("kdbx_list_indexes: returns indexes list",
     "kdbx_list_indexes", {},
     lambda r: r.get("status") == "success" and isinstance(r.get("indexes"), list)),

    ("kdbx_meta: vectors includes indexes when populated",
     "kdbx_meta", {"table": "vectors"},
     lambda r: r.get("status") == "success" and "meta" in r,
     {"table": "vectors"}),

    ("kdbx_search: vectors dense (no vector col)",
     "kdbx_search", {"table": "vectors", "query": "electricity generation from renewable sources",
                    "index": "hnsw0", "n": 5},
     lambda r: r.get("status") == "success"
               and len(r.get("records") or []) > 0
               and "distance" in (r["records"][0] if r.get("records") else {})
               and "vector" not in (r["records"][0] if r.get("records") else {})),

    ("kdbx_search: include_vector returns the vector",
     "kdbx_search", {"table": "vectors", "query": "electricity generation from renewable sources",
                    "index": "hnsw0", "n": 5, "include_vector": True},
     lambda r: r.get("status") == "success"
               and len(r.get("records") or []) > 0
               and "vector" in (r["records"][0] if r.get("records") else {})),

    ("kdbx_search: vectors dense + date filter",
     "kdbx_search", {"table": "vectors", "query": "electricity generation from renewable sources",
                    "index": "hnsw0", "n": 5,
                    "where": {"date": {"gte": "2020.01.01"}}},
     lambda r: r.get("status") == "success"),

    ("kdbx_search_tokens: vectors sparse",
     "kdbx_search_tokens", {"table": "vectors", "query": "electricity generation", "n": 5},
     lambda r: r.get("status") == "success"
               and "score" in (r["records"][0] if r.get("records") else {})),

    ("kdbx_hybrid_search: vectors fused",
     "kdbx_hybrid_search", {"table": "vectors", "query": "electricity generation from renewable sources",
                           "index": "hnsw0", "n": 5},
     lambda r: r.get("status") == "success"
               and "rrf_score" in (r["records"][0] if r.get("records") else {})),

    ("kdbx_search_content: joins hits back to content text",
     "kdbx_search_content", {"query": "electricity generation from renewable sources", "n": 5},
     lambda r: r.get("status") == "success" and len(r.get("records") or []) > 0
               and "content" in r["records"][0]),

    ("kdbx_search: rejects unknown where col",
     "kdbx_search", {"table": "vectors", "query": "x", "index": "hnsw0",
                    "where": {"sym": "A"}},
     lambda r: r.get("status") == "error"),

    # ── q-SQL passthrough (allowlisted) ──────────────────────────────────
    ("kdbx_run_q_sql_query: select rdb",
     "kdbx_run_q_sql_query", {"query": "select from energy", "target": "rdb"},
     lambda r: r.get("status") == "success"),

    ("kdbx_run_q_sql_query: select hdb with date",
     "kdbx_run_q_sql_query", {"query": "select from energy where date=first date", "target": "hdb"},
     lambda r: r.get("status") == "success"),

    ("kdbx_run_q_sql_query: exec bare column (D2)",
     "kdbx_run_q_sql_query", {"query": "exec sym from energy", "target": "rdb"},
     lambda r: r.get("status") == "success"),

    ("kdbx_run_q_sql_query: rejects update",
     "kdbx_run_q_sql_query", {"query": "update consumption:0 from energy", "target": "rdb"},
     lambda r: r.get("status") == "error"),

    ("kdbx_run_q_sql_query: rejects delete",
     "kdbx_run_q_sql_query", {"query": "delete from energy", "target": "rdb"},
     lambda r: r.get("status") == "error"),

    ("kdbx_run_q_sql_query: rejects dynamic dispatch",
     "kdbx_run_q_sql_query", {"query": "exec .q.system from energy", "target": "rdb"},
     lambda r: r.get("status") == "error"),

    # kdbx_run_sql_query is registered only when the connected process has the SQL interface
    # (.s.e); a gateway never does, so against this architecture the case is skipped as "not
    # registered". Where it is registered (a plain KDB-X process with .s.init[] run) the
    # statement must be accepted by the tool's read-only validation and reach .s.e.
    ("kdbx_run_sql_query: SELECT runs where .s.e exists",
     "kdbx_run_sql_query", {"query": "select count(*) from energy"},
     lambda r: r.get("status") == "success"),
]


# ── transport ────────────────────────────────────────────────────────────

@asynccontextmanager
async def open_session(url: str):
    async with streamablehttp_client(url) as (read, write, _):
        async with ClientSession(read, write) as session:
            await session.initialize()
            yield session


def _extract_text(result) -> str:
    parts = []
    for item in result.content or []:
        text = getattr(item, "text", None)
        if text is not None:
            parts.append(text)
    return "\n".join(parts)


def _parse_toon(txt: str) -> Any:
    """Parse the server's TOON tool output (MCP_TOON_OUTPUT=1) into the dict shape the JSON
    output has, so the validators work with either format:
        key: value                       -> {"key": "value"}      (quoted values unquoted)
        name[N]: a,b,c                   -> {"name": ["a","b","c"]}
        name[N]{c1,c2}:  + N indented CSV rows -> {"name": [{"c1":..,"c2":..}, ...]}
    Scalars stay strings; validators only compare status/keys/lengths."""
    import csv as _csv

    def unq(v: str) -> str:
        v = v.strip()
        if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
            v = v[1:-1].replace('""', '"')
        return v

    out: dict[str, Any] = {}
    lines = txt.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        i += 1
        if not line.strip() or line.startswith(" "):
            continue
        key, sep, rest = line.partition(":")
        if not sep:
            continue
        if "[" in key and key.endswith("]"):               # name[N]: a,b,c
            name = key[:key.index("[")]
            vals = rest.strip()
            out[name] = [unq(v) for v in next(_csv.reader([vals]))] if vals else []
            continue
        if "[" in key and "{" in key and key.endswith("}"):  # name[N]{cols}:
            name = key[:key.index("[")]
            cols = key[key.index("{") + 1:-1].split(",")
            rows = []
            while i < len(lines) and lines[i].startswith("  "):
                cells = next(_csv.reader([lines[i].strip()]))
                rows.append(dict(zip(cols, cells)))
                i += 1
            out[name] = rows
            continue
        out[key.strip()] = unq(rest)
    return out


def _extract_json(result) -> Any:
    txt = _extract_text(result)
    try:
        return json.loads(txt)
    except json.JSONDecodeError:
        parsed = _parse_toon(txt)
        return parsed if parsed else txt


def _fmt(value: Any) -> str:
    return json.dumps(value, indent=2, default=str)


async def timeit(label: str, coro: Any) -> Any:
    """Await `coro`, printing its round-trip wall-time (ms) to stderr.

    stderr keeps the timing line out of stdout, which callers pipe through jq.
    """
    t0 = time.perf_counter()
    result = await coro
    dt = (time.perf_counter() - t0) * 1000
    print(f"   time  {label:<20} {dt:8.1f} ms", file=sys.stderr)
    return result


# ── subcommands ──────────────────────────────────────────────────────────

async def cmd_list(url: str) -> int:
    async with open_session(url) as session:
        tools = (await timeit("tools/list", session.list_tools())).tools
        prompts = (await timeit("prompts/list", session.list_prompts())).prompts
        resources = (await timeit("resources/list", session.list_resources())).resources

        print(f"Tools ({len(tools)}):")
        for t in tools:
            first = (t.description or "").strip().splitlines()[0:1]
            blurb = first[0][:120] if first else ""
            print(f"  - {t.name}")
            if blurb:
                print(f"      {blurb}")

        print(f"\nPrompts ({len(prompts)}):")
        for p in prompts:
            print(f"  - {p.name}")

        print(f"\nResources ({len(resources)}):")
        for r in resources:
            print(f"  - {r.uri}  ({r.name})")
    return 0


async def cmd_call(url: str, tool: str, raw_args: str) -> int:
    args = json.loads(raw_args)
    async with open_session(url) as session:
        result = await timeit(tool, session.call_tool(tool, args))
    if result.isError:
        print(f"[error] {tool}", file=sys.stderr)
    print(_fmt(_extract_json(result)))
    return 1 if result.isError else 0


async def _tables(session) -> set[str]:
    """Tables the gateway knows (kdbx_meta with no table); empty on any failure."""
    try:
        data = _extract_json(await session.call_tool("kdbx_meta", {}))
        if isinstance(data, dict) and isinstance(data.get("tables"), list):
            return {str(t) for t in data["tables"]}
    except Exception:
        pass
    return set()


async def cmd_suite(url: str, pattern: str | None) -> int:
    passed = failed = skipped = 0
    async with open_session(url) as session:
        registered = {t.name for t in (await session.list_tools()).tools}
        tables = await _tables(session)
        for case in CASES:
            label, tool, args, ok = case[:4]
            requires = case[4] if len(case) > 4 else {}
            if pattern and pattern not in label:
                continue
            if tool not in registered:
                print(f"  SKIP  {label}  (tool {tool} not registered: the connected process lacks the capability it needs)")
                skipped += 1
                continue
            if requires.get("table") and requires["table"] not in tables:
                print(f"  SKIP  {label}  (table {requires['table']} not on this gateway)")
                skipped += 1
                continue
            try:
                result = await timeit(label, session.call_tool(tool, args))
                data = _extract_json(result)
                ok_input = data if isinstance(data, dict) else {}
                if ok(ok_input):
                    print(f"  PASS  {label}")
                    passed += 1
                else:
                    print(f"  FAIL  {label}")
                    snippet = _fmt(data)
                    print(f"        {snippet[:300]}")
                    failed += 1
            except Exception as e:
                print(f"  FAIL  {label}  ({type(e).__name__}: {e})")
                failed += 1
    total = passed + failed
    print(f"\n{passed}/{total} passed, {failed} failed, {skipped} skipped")
    return 0 if failed == 0 else 1


# ── shared NL query suite (queries.json) ──────────────────────────────────
# The same NL query set that curl-test.sh and nim_bridge.py consume. Here we
# drive each query DETERMINISTICALLY (call its tool directly, no LLM) so the
# result is a stable Phase-4 regression + latency artifact. The search-family
# tools each take the query in a slightly different arg shape — build it here so
# a case only has to name its `query` + `tool`.
DEFAULT_QUERIES = str(Path(__file__).with_name("queries.json"))

# Structured tools take explicit, literal args (table/target/where/by/aggs, or a
# q-SQL string) — the NL `query` in a case is ONLY the human phrasing an LLM
# driver (nim_bridge.py / content) would receive. Unstructured (search-family) tools
# take the NL query text directly, so we inject it into the right arg field.
STRUCTURED_TOOLS = {"kdbx_query", "kdbx_run_q_sql_query", "kdbx_run_sql_query"}


def _build_args(tool: str, query: str, defaults: dict[str, Any],
                extra: dict[str, Any] | None) -> dict[str, Any]:
    if tool in STRUCTURED_TOOLS:
        # deterministic path calls the tool with the case's literal `args`; the
        # NL query is not passed (an LLM driver would phrase the call itself).
        return dict(extra or {})
    table = defaults.get("table", "vectors")
    index = defaults.get("index", "hnsw0")
    n = defaults.get("n", 5)
    if tool == "kdbx_search_content":
        args = {"search_table": table, "query": query, "index": index, "n": n}
    elif tool == "kdbx_search_tokens":
        args = {"table": table, "query": query, "n": n}
    elif tool in ("kdbx_search", "kdbx_hybrid_search"):
        args = {"table": table, "query": query, "index": index, "n": n}
    else:  # generic fallback — pass the query through untouched
        args = {"query": query}
    if extra:
        args.update(extra)
    return args


def _record_count(data: Any) -> int:
    """Count returned rows across the varying result shapes (records/data/messages)."""
    if not isinstance(data, dict):
        return 0
    for key in ("records", "data", "messages", "results"):
        val = data.get(key)
        if isinstance(val, list):
            return len(val)
    return 0


def _eval_expect(data: Any, expect: dict[str, Any], raw_text: str) -> tuple[bool, str]:
    """Loose validation — mirrors the CASES philosophy so the suite still passes
    when a symbol legitimately has no rows. Returns (ok, reason-if-failed)."""
    d = data if isinstance(data, dict) else {}
    want_status = expect.get("status")
    if want_status and d.get("status") != want_status:
        return False, f"status={d.get('status')!r} != {want_status!r}"
    min_records = expect.get("min_records")
    if min_records is not None and _record_count(d) < min_records:
        return False, f"records={_record_count(d)} < {min_records}"
    kw = expect.get("keyword")
    if kw and kw.lower() not in raw_text.lower():
        return False, f"keyword {kw!r} not found"
    return True, ""


async def cmd_qsuite(url: str, path: str, out: str | None,
                     tool_override: str | None, kind: str | None) -> int:
    spec = json.loads(Path(path).read_text())
    defaults = spec.get("defaults", {})
    cases = spec.get("cases", [])
    if kind:
        cases = [c for c in cases if c.get("kind") == kind]
    if not cases:
        print(f"no cases in {path}" + (f" with kind={kind}" if kind else ""),
              file=sys.stderr)
        return 2

    rows: list[dict[str, Any]] = []
    passed = failed = 0
    async with open_session(url) as session:
        for case in cases:
            cid = case.get("id", case.get("query", "")[:30])
            query = case["query"]
            tool = tool_override or case.get("tool", "kdbx_search_content")
            args = _build_args(tool, query, defaults, case.get("args"))
            expect = case.get("expect", {"status": "success"})
            t0 = time.perf_counter()
            try:
                result = await session.call_tool(tool, args)
                dt = (time.perf_counter() - t0) * 1000
                raw = _extract_text(result)
                data = _extract_json(result)
                ok, reason = _eval_expect(data, expect, raw)
                status = data.get("status") if isinstance(data, dict) else "?"
                nrec = _record_count(data)
            except Exception as e:  # noqa: BLE001 — record, don't abort the run
                dt = (time.perf_counter() - t0) * 1000
                ok, reason, status, nrec = False, f"{type(e).__name__}: {e}", "exc", 0
            verdict = "PASS" if ok else "FAIL"
            print(f"  {verdict}  {cid:<24} {tool:<18} {nrec:>4} rec  {dt:8.1f} ms"
                  + (f"   [{reason}]" if not ok else ""))
            rows.append({"id": cid, "kind": case.get("kind", ""), "query": query,
                         "tool": tool, "status": status, "records": nrec,
                         "latency_ms": round(dt, 1), "pass": ok, "reason": reason})
            passed, failed = (passed + 1, failed) if ok else (passed, failed + 1)

    out_path = out or str(Path(path).with_name(
        f"qsuite-results-{datetime.now():%Y%m%d-%H%M%S}.csv"))
    with open(out_path, "w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=list(rows[0].keys()))
        w.writeheader()
        w.writerows(rows)
    lat = sorted(r["latency_ms"] for r in rows)

    def _pct(p: float) -> float:  # nearest-rank percentile (matches bench.q pctMs)
        return lat[min(len(lat) - 1, int(round(p / 100 * (len(lat) - 1))))]
    print(f"\n{passed}/{passed + failed} passed, {failed} failed   "
          f"latency p50={_pct(50):.0f} p95={_pct(95):.0f} p99={_pct(99):.0f} ms")
    print(f"results -> {out_path}")
    return 0 if failed == 0 else 1


ACCURACY_TOOLS = {"kdbx_search", "kdbx_hybrid_search", "kdbx_search_tokens"}


def _sample_query(date_expr: str, min_len: int) -> str:
    # `select ` prefix + `select` parse-head keep both the MCP-side allowlist
    # and GW .api.qsql happy. Push enriched (non-empty vectorID) + min-length
    # filters server-side so we don't drag a whole partition over the wire.
    return (
        "select date,recordID,sourceID,content,vectorID from content "
        f"where date={date_expr}, sourceType=`content, "
        f"0<count each vectorID, {min_len}<count each content"
    )


async def cmd_accuracy(url: str, out: str | None, table: str, index: str,
                       k: int, sample_size: int, seed: int, date_expr: str,
                       min_len: int, tool: str) -> int:
    if tool not in ACCURACY_TOOLS:
        print(f"--tool must be one of {sorted(ACCURACY_TOOLS)} (returns vectorID); "
              f"got {tool!r}", file=sys.stderr)
        return 2

    async with open_session(url) as session:
        # 1. pull the candidate pool of held-out messages
        pool_q = _sample_query(date_expr, min_len)
        res = await timeit("sample-pool", session.call_tool(
            "kdbx_run_q_sql_query", {"query": pool_q, "target": "hdb"}))
        pool_data = _extract_json(res)
        if not isinstance(pool_data, dict) or pool_data.get("status") != "success":
            print(f"pool query failed: {_fmt(pool_data)[:400]}", file=sys.stderr)
            return 1
        pool = [r for r in (pool_data.get("data") or [])
                if r.get("vectorID") and r.get("content")]
        if not pool:
            print(f"no enriched messages matched (date={date_expr}, "
                  f"min_len={min_len})", file=sys.stderr)
            return 1
        random.seed(seed)
        sample = random.sample(pool, min(sample_size, len(pool)))
        print(f"pool={len(pool)}  sample={len(sample)}  tool={tool}  "
              f"k={k}  date={date_expr}", file=sys.stderr)

        # 2. one search per held-out message; record the rank of the first hit
        rows: list[dict[str, Any]] = []
        for msg in sample:
            gt = {str(v) for v in msg["vectorID"]}      # ground-truth chunk ids
            content = msg["content"]
            args = _build_args(tool, content,
                               {"table": table, "index": index, "n": k}, None)
            t0 = time.perf_counter()
            try:
                r = await session.call_tool(tool, args)
                dt = (time.perf_counter() - t0) * 1000
                data = _extract_json(r)
                recs = data.get("records") if isinstance(data, dict) else None
                recs = recs or []
                rank = next((i + 1 for i, rec in enumerate(recs)
                             if str(rec.get("vectorID")) in gt), None)
                status = data.get("status") if isinstance(data, dict) else "?"
            except Exception as e:  # noqa: BLE001 — record, keep going
                dt = (time.perf_counter() - t0) * 1000
                rank, status = None, f"exc:{type(e).__name__}"
            rows.append({
                "recordID": msg.get("recordID"), "sourceID": msg.get("sourceID"),
                "gt_vectors": len(gt), "rank": rank if rank else "",
                "hit": bool(rank), "status": status,
                "latency_ms": round(dt, 1),
                "content": (content[:80] + "…") if len(content) > 80 else content,
            })
            mark = f"@{rank}" if rank else "MISS"
            print(f"  {mark:>5}  msg={msg.get('recordID')!s:<12} {dt:8.1f} ms")

    # 3. aggregate: recall@cutoff + MRR@k
    cutoffs = sorted({c for c in (1, 3, 5, k) if c <= k})
    n = len(rows)
    ranks = [r["rank"] for r in rows if r["rank"]]
    recall = {c: sum(1 for r in ranks if r <= c) / n for c in cutoffs}
    mrr = sum(1.0 / r for r in ranks) / n if n else 0.0
    lat = sorted(r["latency_ms"] for r in rows)

    def _pct(p: float) -> float:
        return lat[min(len(lat) - 1, int(round(p / 100 * (len(lat) - 1))))]

    out_path = out or str(Path(__file__).with_name(
        f"accuracy-{tool}-{datetime.now():%Y%m%d-%H%M%S}.csv"))
    with open(out_path, "w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=list(rows[0].keys()))
        w.writeheader()
        w.writerows(rows)

    rec_str = "  ".join(f"recall@{c}={recall[c]:.3f}" for c in cutoffs)
    print(f"\n{tool}  n={n}  hits={len(ranks)}")
    print(f"  {rec_str}   MRR@{k}={mrr:.3f}")
    print(f"  latency p50={_pct(50):.0f} p95={_pct(95):.0f} p99={_pct(99):.0f} ms")
    print(f"results -> {out_path}")
    return 0


async def cmd_chat(url: str, prompt: str, model: str, max_steps: int) -> int:
    try:
        from anthropic import Anthropic
    except ImportError:
        print("anthropic SDK not installed. Run: uv sync --extra llm-test",
              file=sys.stderr)
        return 2
    if not os.environ.get("ANTHROPIC_API_KEY"):
        print("ANTHROPIC_API_KEY not set", file=sys.stderr)
        return 2

    client = Anthropic()
    async with open_session(url) as session:
        tools = (await session.list_tools()).tools
        anthropic_tools = [
            {
                "name": t.name,
                "description": t.description or "",
                "input_schema": t.inputSchema,
            }
            for t in tools
        ]

        messages: list[dict[str, Any]] = [{"role": "user", "content": prompt}]
        for step in range(max_steps):
            resp = client.messages.create(
                model=model,
                max_tokens=2048,
                tools=anthropic_tools,
                messages=messages,
            )
            print(f"\n── step {step + 1} (stop_reason={resp.stop_reason}) ──")
            for block in resp.content:
                if block.type == "text":
                    print(block.text)
                elif block.type == "tool_use":
                    print(f"[tool_use] {block.name}({_fmt(block.input)})")

            messages.append({"role": "assistant", "content": resp.content})
            if resp.stop_reason != "tool_use":
                return 0

            tool_results = []
            for block in resp.content:
                if block.type != "tool_use":
                    continue
                result = await timeit(block.name, session.call_tool(block.name, block.input))
                tool_results.append({
                    "type": "tool_result",
                    "tool_use_id": block.id,
                    "content": _extract_text(result),
                    "is_error": result.isError,
                })
            messages.append({"role": "user", "content": tool_results})

        print(f"\n[hit max-steps={max_steps} without final answer]",
              file=sys.stderr)
        return 1


# ── argparse glue ────────────────────────────────────────────────────────

def main() -> None:
    ap = argparse.ArgumentParser(
        prog="mcp-test",
        description="Exercise the KDBX MCP server like an LLM client would.",
    )
    ap.add_argument("--url", default=DEFAULT_URL,
                    help=f"MCP endpoint URL (default: {DEFAULT_URL})")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("list", help="list tools, prompts, resources")

    p_call = sub.add_parser("call", help="invoke a single tool")
    p_call.add_argument("tool")
    p_call.add_argument("--args", default="{}",
                        help='JSON args, e.g. \'{"table":"energy"}\' (default: {})')

    p_suite = sub.add_parser("suite", help="run the canned scenarios")
    p_suite.add_argument("--filter", dest="pattern",
                         help="only run cases whose label contains this substring")

    p_qsuite = sub.add_parser("qsuite", help="run the shared NL query set (queries.json)")
    p_qsuite.add_argument("--file", dest="qfile", default=DEFAULT_QUERIES,
                          help=f"query set JSON (default: {DEFAULT_QUERIES})")
    p_qsuite.add_argument("--out", help="results CSV path (default: qsuite-results-<ts>.csv)")
    p_qsuite.add_argument("--tool", help="override the tool for every case "
                                         "(e.g. compare kdbx_search vs kdbx_hybrid_search)")
    p_qsuite.add_argument("--kind", choices=["structured", "unstructured"],
                          help="only run cases of this kind (default: all)")

    p_acc = sub.add_parser("accuracy",
                           help="held-out-message retrieval accuracy (recall@k + MRR)")
    p_acc.add_argument("--tool", default="kdbx_search",
                       choices=sorted(ACCURACY_TOOLS),
                       help="search tool to score (default: kdbx_search)")
    p_acc.add_argument("--table", default="vectors")
    p_acc.add_argument("--index", default="hnsw0")
    p_acc.add_argument("--k", type=int, default=10,
                       help="search depth; recall reported at {1,3,5,k}<=k (default: 10)")
    p_acc.add_argument("--sample-size", type=int, default=50,
                       help="held-out messages to score (default: 50)")
    p_acc.add_argument("--seed", type=int, default=13,
                       help="sample seed for reproducibility (default: 13)")
    p_acc.add_argument("--date", dest="date_expr", default="last date",
                       help="q date expr for the source partition (default: 'last date')")
    p_acc.add_argument("--min-len", type=int, default=40,
                       help="skip messages with content shorter than this (default: 40)")
    p_acc.add_argument("--out", help="results CSV path (default: accuracy-<tool>-<ts>.csv)")

    p_chat = sub.add_parser("chat", help="LLM-driven loop (needs ANTHROPIC_API_KEY)")
    p_chat.add_argument("prompt")
    p_chat.add_argument("--model", default="claude-sonnet-4-6")
    p_chat.add_argument("--max-steps", type=int, default=8)

    args = ap.parse_args()

    if args.cmd == "list":
        sys.exit(asyncio.run(cmd_list(args.url)))
    if args.cmd == "call":
        sys.exit(asyncio.run(cmd_call(args.url, args.tool, args.args)))
    if args.cmd == "suite":
        sys.exit(asyncio.run(cmd_suite(args.url, args.pattern)))
    if args.cmd == "qsuite":
        sys.exit(asyncio.run(cmd_qsuite(args.url, args.qfile, args.out, args.tool, args.kind)))
    if args.cmd == "accuracy":
        sys.exit(asyncio.run(cmd_accuracy(
            args.url, args.out, args.table, args.index, args.k,
            args.sample_size, args.seed, args.date_expr, args.min_len, args.tool)))
    if args.cmd == "chat":
        sys.exit(asyncio.run(cmd_chat(args.url, args.prompt, args.model, args.max_steps)))


if __name__ == "__main__":
    main()
