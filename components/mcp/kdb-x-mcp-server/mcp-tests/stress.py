"""stress.py — concurrent multi-client load test against the KDBX MCP server.

The existing MCP testers (test_client.py, curl-test.sh) are single-session and
sequential. This one opens N concurrent MCP sessions and hammers one tool to
produce the Phase-2 baseline: latency percentiles + throughput under load.

It targets the MCP server over the wire (streamable-http) — the REAL user path
(HTTP + query embedding + GW → QR → QP → HDB), unlike a q-IPC load test which
drives the q GW directly over IPC. Percentile / stall-robust-QPS methodology is
ported from benchmark/.../ailibs/bench.q (pctMs, rQps) and
benchmark/latency/search-latency.q.

Run from kdb-x-mcp-server/ (needs the `mcp` client dep, already in the venv):
    uv run python mcp-tests/stress.py -n 10 -i 20 -t kdbx_search -q "counterparty exposure"
    uv run python mcp-tests/stress.py -n 25 -i 40 -t kdbx_search_content --json baseline.json

  -n  concurrent clients (independent MCP sessions)
  -i  iterations per client        (total requests = n * i)
  -t  tool to call                 (default kdbx_search)
  -q  query text                   (default "counterparty exposure")
  --warmup   discard the first request per client from the stats (JIT/embedding cache)
  --json F   also write the summary + raw latencies to F
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import sys
import time
from datetime import datetime

from mcp import ClientSession
from mcp.client.streamable_http import streamablehttp_client

DEFAULT_URL = os.environ.get("MCP_TEST_URL", "http://127.0.0.1:8000/mcp")
DEFAULT_TABLE = os.environ.get("TABLE", "vectors")
DEFAULT_INDEX = os.environ.get("INDEX", "hnsw0")


def build_args(tool: str, query: str, n: int) -> dict:
    if tool == "kdbx_search_content":
        return {"search_table": DEFAULT_TABLE, "query": query, "index": DEFAULT_INDEX, "n": n}
    if tool == "kdbx_search_tokens":
        return {"table": DEFAULT_TABLE, "query": query, "n": n}
    if tool in ("kdbx_search", "kdbx_hybrid_search"):
        return {"table": DEFAULT_TABLE, "query": query, "index": DEFAULT_INDEX, "n": n}
    return {"query": query}


def pct(sorted_vals: list[float], p: float) -> float:
    """Nearest-rank percentile — same shape as bench.q pctMs. `sorted_vals` ascending."""
    if not sorted_vals:
        return float("nan")
    idx = min(len(sorted_vals) - 1, int(round(p / 100 * (len(sorted_vals) - 1))))
    return sorted_vals[idx]


def robust_qps(latencies_ms: list[float]) -> float:
    """Stall-robust QPS (bench.q rQps): drop the slowest 1% of per-request times
    so a handful of GC/timeout stalls don't dominate, then QPS = kept / sum(kept)."""
    if not latencies_ms:
        return float("nan")
    s = sorted(latencies_ms)
    keep = s[: max(1, int(len(s) * 0.99))]
    total_s = sum(keep) / 1000.0
    return len(keep) / total_s if total_s > 0 else float("nan")


async def client_worker(cid: int, url: str, tool: str, args: dict,
                        iters: int, warmup: bool, out: list) -> None:
    """One independent MCP session firing `iters` sequential calls; latencies and
    failures accumulate into the shared `out` list (one dict per request)."""
    try:
        async with streamablehttp_client(url) as (read, write, _):
            async with ClientSession(read, write) as session:
                await session.initialize()
                for j in range(iters):
                    t0 = time.perf_counter()
                    try:
                        result = await session.call_tool(tool, args)
                        dt = (time.perf_counter() - t0) * 1000
                        failed = bool(result.isError)
                    except Exception as e:  # noqa: BLE001
                        dt = (time.perf_counter() - t0) * 1000
                        failed = True
                        if j == 0:
                            print(f"  client[{cid}] error: {type(e).__name__}: {e}",
                                  file=sys.stderr)
                    if warmup and j == 0:
                        continue  # discard first per client
                    out.append({"client": cid, "iter": j, "ms": dt, "failed": failed})
    except Exception as e:  # noqa: BLE001 — session couldn't even be opened
        print(f"  client[{cid}] session failed: {type(e).__name__}: {e}", file=sys.stderr)
        out.append({"client": cid, "iter": -1, "ms": 0.0, "failed": True})


async def run(url: str, tool: str, query: str, n_clients: int, iters: int,
              n_results: int, warmup: bool, json_path: str | None) -> int:
    args = build_args(tool, query, n_results)
    print(f">> stress {url}\n   tool={tool} clients={n_clients} iters/client={iters} "
          f"(total {n_clients * iters} requests) args={args}", file=sys.stderr)

    records: list[dict] = []
    wall0 = time.perf_counter()
    await asyncio.gather(*[
        client_worker(cid, url, tool, args, iters, warmup, records)
        for cid in range(n_clients)
    ])
    wall_s = time.perf_counter() - wall0

    ok = [r for r in records if not r["failed"]]
    failures = len(records) - len(ok)
    lats = sorted(r["ms"] for r in ok)

    summary = {
        "url": url, "tool": tool, "query": query,
        "clients": n_clients, "iters_per_client": iters,
        "requests": len(records), "ok": len(ok), "failures": failures,
        "wall_s": round(wall_s, 3),
        "throughput_qps": round(len(ok) / wall_s, 1) if wall_s > 0 else None,
        "robust_qps": round(robust_qps(lats), 1),
        "latency_ms": {
            "p50": round(pct(lats, 50), 1), "p95": round(pct(lats, 95), 1),
            "p99": round(pct(lats, 99), 1),
            "min": round(lats[0], 1) if lats else None,
            "max": round(lats[-1], 1) if lats else None,
            "mean": round(sum(lats) / len(lats), 1) if lats else None,
        },
        "timestamp": datetime.now().isoformat(timespec="seconds"),
    }

    lm = summary["latency_ms"]
    print("\n── baseline ──────────────────────────────────────")
    print(f"  requests   {summary['requests']}  (ok {summary['ok']}, failures {failures})")
    print(f"  wall       {wall_s:.2f} s")
    print(f"  throughput {summary['throughput_qps']} QPS (wall)   "
          f"{summary['robust_qps']} QPS (stall-robust)")
    print(f"  latency    p50={lm['p50']}  p95={lm['p95']}  p99={lm['p99']}  "
          f"(min {lm['min']} / mean {lm['mean']} / max {lm['max']}) ms")

    if json_path:
        with open(json_path, "w") as fh:
            json.dump({"summary": summary,
                       "raw_ms": [round(r["ms"], 2) for r in ok]}, fh, indent=2)
        print(f"  -> {json_path}")

    return 1 if failures else 0


def main() -> None:
    ap = argparse.ArgumentParser(description="Concurrent multi-client MCP load test.")
    ap.add_argument("--url", default=DEFAULT_URL, help=f"MCP endpoint (default: {DEFAULT_URL})")
    ap.add_argument("-n", "--clients", type=int, default=10, help="concurrent clients")
    ap.add_argument("-i", "--iters", type=int, default=20, help="iterations per client")
    ap.add_argument("-t", "--tool", default="kdbx_search", help="tool to call")
    ap.add_argument("-q", "--query", default="counterparty exposure", help="query text")
    ap.add_argument("--nresults", type=int, default=5, help="`n` results per search call")
    ap.add_argument("--warmup", action="store_true",
                    help="discard the first request per client from the stats")
    ap.add_argument("--json", dest="json_path", help="write summary + raw latencies to this file")
    a = ap.parse_args()
    sys.exit(asyncio.run(run(a.url, a.tool, a.query, a.clients, a.iters,
                             a.nresults, a.warmup, a.json_path)))


if __name__ == "__main__":
    main()
