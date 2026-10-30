"""Health, readiness and Prometheus metrics for the MCP server.

Three HTTP routes, registered on FastMCP's own Starlette app so they share the
port the MCP transport already listens on (no sidecar, no second listener):

  /health   liveness  — 200 whenever the process is serving. Shallow ON PURPOSE:
                        a liveness probe that fails when a DEPENDENCY is down
                        restarts a healthy pod and cannot fix anything, so this
                        never touches kdb-x or the model.
  /ready    readiness — 200 only when the GW round-trip works AND the embedder
  /healthz              is resident. Both paths, same handler: `/healthz` is the
                        name CONTAINERIZATION.md §14.3 pins for AgentCore target
                        health, `/ready` is the k8s convention, and they want
                        identical semantics.
  /metrics  Prometheus text exposition.

Deliberately has NO prometheus_client dependency. The exposition format is a
few lines of string building, and this project's dependency resolution is
genuinely delicate — CPU-only torch wheels are published solely from
download.pytorch.org, which KDBX blocks, so uv.lock resolves the CUDA build and
any lockfile churn risks a 10GB image getting bigger or a resolver flip. Not
worth it for a text format.

Mirrors core/utils/metrics.q on the q side: same METRICS_PREFIX, same
gauge/counter shapes, same "a null/unknown sample is omitted rather than
reported as 0" rule.
"""

import logging
import os
import threading
import time
from typing import Dict, Iterable, List, Optional, Tuple

logger = logging.getLogger(__name__)

PREFIX = os.environ.get("METRICS_PREFIX", "kdbx_ai_") + "mcp_"

# How long a successful/failed kdb-x reachability result is trusted. The
# readiness probe runs every ~10s and each check opens a fresh q-IPC connection
# (get_kdb_connection is per-call, not a pooled handle), so without this the
# probe alone would open ~8600 connections a day against the GW.
_KDB_CHECK_TTL_SECONDS = float(os.environ.get("MCP_HEALTH_KDB_TTL", "15"))

_BUCKETS: Tuple[float, ...] = (0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0)

_lock = threading.Lock()
_start_time = time.time()

# tool -> outcome -> count
_tool_calls: Dict[str, Dict[str, int]] = {}
# tool -> (count, sum_seconds, [bucket counts])
_tool_latency: Dict[str, List] = {}

_kdb_check: Dict[str, float] = {}   # {"ts": epoch, "ok": 0.0/1.0}


# ── Recording ────────────────────────────────────────────────────────────────

def record_tool_call(tool: str, outcome: str, elapsed_seconds: float) -> None:
    """Count one tool invocation and file its latency. Never raises."""
    try:
        with _lock:
            _tool_calls.setdefault(tool, {}).setdefault(outcome, 0)
            _tool_calls[tool][outcome] += 1

            entry = _tool_latency.setdefault(tool, [0, 0.0, [0] * len(_BUCKETS)])
            entry[0] += 1
            entry[1] += elapsed_seconds
            # Store NON-cumulatively — one increment, in the first bucket the
            # observation fits — and let render_metrics do the running sum that
            # Prometheus's `le` semantics require. Incrementing every matching
            # bucket here would make the stored counts cumulative too, and the
            # render would then accumulate them a second time.
            for i, edge in enumerate(_BUCKETS):
                if elapsed_seconds <= edge:
                    entry[2][i] += 1
                    break
            # An observation past the last edge deliberately lands in no bucket:
            # it shows up only in the +Inf bucket and the count, which is exactly
            # how Prometheus represents an over-range sample.
    except Exception:  # pragma: no cover - instrumentation must never break a call
        logger.debug("record_tool_call failed", exc_info=True)


# ── Dependency checks ────────────────────────────────────────────────────────

def embedder_loaded() -> bool:
    """True when the shared dense model is already resident.

    Reads the lru_cache's occupancy rather than calling the getter, so a probe
    can never itself trigger a multi-GB model load — which would make the first
    readiness check both very slow and self-fulfilling.
    """
    try:
        from mcp_server.utils.embeddings import _kdbx_st_model
        return _kdbx_st_model.cache_info().currsize > 0
    except Exception:
        return False


def kdb_reachable(config=None, force: bool = False) -> bool:
    """Cheapest possible GW round-trip, TTL-cached. Never raises."""
    now = time.time()
    with _lock:
        if not force and _kdb_check and (now - _kdb_check.get("ts", 0.0)) < _KDB_CHECK_TTL_SECONDS:
            return bool(_kdb_check.get("ok", 0.0))

    ok = False
    try:
        from mcp_server.utils.kdbx import get_kdb_connection
        conn = get_kdb_connection(config)
        try:
            # `1+1` and not a table query: this must prove the handle answers,
            # not that any particular data is present. A readiness probe that
            # depends on loaded partitions goes red during every data reload.
            ok = conn("1+1").py() == 2
        finally:
            try:
                conn.close()
            except Exception:
                pass
    except Exception as exc:
        logger.debug("kdb reachability check failed: %s", exc)

    with _lock:
        _kdb_check["ts"] = now
        _kdb_check["ok"] = 1.0 if ok else 0.0
    return ok


# ── Exposition ───────────────────────────────────────────────────────────────

def _esc(v: str) -> str:
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def _labels(d: Optional[Dict[str, str]]) -> str:
    if not d:
        return ""
    return "{" + ",".join(f'{k}="{_esc(v)}"' for k, v in d.items()) + "}"


def _fmt(v: float) -> str:
    return str(int(v)) if float(v).is_integer() else repr(float(v))


def _block(name: str, mtype: str, help_text: str,
           samples: Iterable[Tuple[Optional[Dict[str, str]], float]]) -> List[str]:
    """HELP/TYPE once, then every sample of that name.

    Emitting a second TYPE line for the same metric invalidates the WHOLE
    scrape, not just that metric — hence grouping rather than per-sample output.
    """
    rows = list(samples)
    if not rows:
        return []
    full = PREFIX + name
    out = [f"# HELP {full} {help_text}", f"# TYPE {full} {mtype}"]
    out.extend(f"{full}{_labels(lbl)} {_fmt(val)}" for lbl, val in rows)
    return out


def render_metrics(config=None) -> str:
    lines: List[str] = []

    lines += _block("up", "gauge", "1 while the MCP server is serving.", [(None, 1)])
    lines += _block("uptime_seconds", "gauge", "Seconds since process start.",
                    [(None, time.time() - _start_time)])

    device = os.environ.get("EMBED_DEVICE", "cpu")
    model = os.environ.get("EMBED_MODEL", "")
    lines += _block("build_info", "gauge", "Always 1; carries embedding config labels.",
                    [({"embed_device": device, "embed_model": model}, 1)])

    # The two dependencies that decide readiness, exported separately so an
    # alert can say WHICH one is down instead of just "not ready".
    lines += _block("kdb_connected", "gauge",
                    "1 when a q-IPC round-trip to the gateway succeeds (TTL-cached).",
                    [(None, 1 if kdb_reachable(config) else 0)])
    lines += _block("embedder_loaded", "gauge",
                    "1 when the shared dense embedding model is resident in memory.",
                    [(None, 1 if embedder_loaded() else 0)])

    with _lock:
        calls = {t: dict(o) for t, o in _tool_calls.items()}
        latency = {t: [e[0], e[1], list(e[2])] for t, e in _tool_latency.items()}

    lines += _block(
        "tool_calls_total", "counter", "MCP tool invocations by tool and outcome.",
        [({"tool": tool, "outcome": outcome}, n)
         for tool, outcomes in sorted(calls.items())
         for outcome, n in sorted(outcomes.items())],
    )

    # A real histogram, so histogram_quantile() gives p50/p99 rather than only a
    # mean — CONTAINERIZATION.md §9 asks for percentiles, and an average hides
    # exactly the cold-model outliers that matter here.
    hist: List[Tuple[Optional[Dict[str, str]], float]] = []
    for tool, (count, total, buckets) in sorted(latency.items()):
        cumulative = 0
        for edge, n in zip(_BUCKETS, buckets):
            cumulative += n
            hist.append(({"tool": tool, "le": _fmt(edge)}, cumulative))
        hist.append(({"tool": tool, "le": "+Inf"}, count))
    if hist:
        full = PREFIX + "tool_duration_seconds"
        lines.append(f"# HELP {full} MCP tool round-trip duration in seconds.")
        lines.append(f"# TYPE {full} histogram")
        lines.extend(f"{full}_bucket{_labels(lbl)} {_fmt(v)}" for lbl, v in hist)
        for tool, (count, total, _b) in sorted(latency.items()):
            lines.append(f"{full}_sum{_labels({'tool': tool})} {_fmt(total)}")
            lines.append(f"{full}_count{_labels({'tool': tool})} {_fmt(count)}")

    return "\n".join(lines) + "\n"


# ── Wiring ───────────────────────────────────────────────────────────────────

def install_tool_metrics(mcp) -> bool:
    """Count and time every tool call by wrapping the CallToolRequest handler.

    Same hook point as round_trip.py's timer, and safe to have both: each wraps
    whatever handler it finds, so they compose. Unlike that timer this is always
    on — it is a counter, not a debug log.
    """
    try:
        from mcp import types

        server = mcp._mcp_server
        inner = server.request_handlers.get(types.CallToolRequest)
        if inner is None:
            logger.warning("Tool metrics not installed: no CallToolRequest handler registered")
            return False

        async def metered_handler(req: types.CallToolRequest):
            start = time.perf_counter()
            try:
                result = await inner(req)
            except Exception:
                record_tool_call(req.params.name, "exception", time.perf_counter() - start)
                raise
            outcome = "error" if getattr(result.root, "isError", False) else "ok"
            record_tool_call(req.params.name, outcome, time.perf_counter() - start)
            return result

        server.request_handlers[types.CallToolRequest] = metered_handler
        return True
    except Exception as exc:
        logger.warning(f"Failed to install tool metrics: {exc}")
        return False


def register_health_routes(mcp, config=None) -> bool:
    """Add /health, /ready, /healthz and /metrics to the FastMCP app.

    Only meaningful for the HTTP transports — with stdio there is no server to
    attach routes to, and FastMCP.custom_route on a stdio run is simply never
    reached.
    """
    try:
        from starlette.requests import Request
        from starlette.responses import JSONResponse, PlainTextResponse

        @mcp.custom_route("/health", methods=["GET"], include_in_schema=False)
        async def health(_request: Request):
            return PlainTextResponse("ok\n")

        async def _readiness(_request: Request):
            kdb = kdb_reachable(config)
            model = embedder_loaded()
            # The embedder is only part of readiness when the search tools exist (the gateway
            # has .api.searchVec); a structured-only deployment never loads a model.
            from mcp_server.server import is_search_available
            ready = kdb and (model or not is_search_available())
            # Report both flags either way: "not ready" alone sends an operator
            # to the wrong place half the time.
            return JSONResponse(
                {"ready": ready, "kdb_connected": kdb, "embedder_loaded": model},
                status_code=200 if ready else 503,
            )

        mcp.custom_route("/ready", methods=["GET"], include_in_schema=False)(_readiness)
        # AgentCore's configured target-health path (CONTAINERIZATION.md §14.3).
        mcp.custom_route("/healthz", methods=["GET"], include_in_schema=False)(_readiness)

        @mcp.custom_route("/metrics", methods=["GET"], include_in_schema=False)
        async def metrics(_request: Request):
            return PlainTextResponse(
                render_metrics(config),
                media_type="text/plain; version=0.0.4; charset=utf-8",
            )

        return True
    except Exception as exc:
        logger.warning(f"Failed to register health/metrics routes: {exc}")
        return False
