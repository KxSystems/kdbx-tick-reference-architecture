#!/usr/bin/env python3
"""Minimal MCP bridge: self-hosted NIM (OpenAI-compatible) <-> KDB-X MCP server.

Drives an agentic tool-calling loop — the NIM decides which MCP tools to call,
this script executes them against the MCP server and feeds results back until
the model produces a final answer.

Deps:  pip install openai mcp      (or: uv run --with openai --with mcp nim_bridge.py ...)

Usage:
    python nim_bridge.py "Show me the available database tables."
    python nim_bridge.py --stream "..."       # stream the answer to the console live
    python nim_bridge.py --interactive        # REPL — conversation history persists across turns
    python nim_bridge.py --selftest           # probe whether the NIM emits tool_calls
    python nim_bridge.py --list-tools         # list tools the MCP server exposes

Config via env (all optional; defaults target local reference services):
    NIM_URL    default http://localhost:8002/v1
    MCP_URL    default http://localhost:8000/mcp
    NIM_MODEL  default nvidia/nemotron-3-super-120b-a12b
    NIM_API_KEY default "unused"  (NIM ignores it unless started with an API key)
    NIM_MAX_TOKENS default 16384  (reasoning models think a lot before answering)
    NIM_MAX_MODEL_LEN default 131072  (the NIM's deployed input window, in tokens)
    NIM_MAX_TOOL_RESULT_CHARS default 40000  (cap per tool result to fit context)

Note: the MCP server already returns results in compact TOON (see
mcp_server.utils.toon), so this bridge does no encoding — it only budgets and
caps the (already-compact) text so it can't overflow the model's window.
"""
import argparse
import asyncio
import json
import os
import re
import sys

from openai import AsyncOpenAI, BadRequestError
from mcp import ClientSession
from mcp.client.streamable_http import streamablehttp_client  # NB: no underscores in the name

NIM_URL = os.environ.get("NIM_URL", "http://localhost:8002/v1")
MCP_URL = os.environ.get("MCP_URL", "http://localhost:8000/mcp")
MODEL = os.environ.get("NIM_MODEL", "nvidia/nemotron-3-super-120b-a12b")
API_KEY = os.environ.get("NIM_API_KEY", "unused")

# Sent as its OWN system message, not prepended to the tool-rules prompt below —
# nemotron only reliably honors "detailed thinking off" when it's the entire
# content of a system message. Padding it with other instructions on the same
# message let reasoning leak back into `content`, breaking tool-call parsing.
THINKING_DIRECTIVE = "detailed thinking off"

TOOL_RULES_FALLBACK = """\
You are a data assistant for the KDBX KDB-X platform. Answer questions by calling \
the MCP tools against a realtime (RDB) and historical (HDB) kdb+ database, then \
summarise the result for the user.

Tool-use rules — follow strictly; they keep queries fast and answers within context:
1. DATE FILTER: Discover date-partitioned tables and read placement via kdbx://schemas. Any kdbx_query with \
target="hdb" or "both" on a partitioned table MUST include a `date` predicate in `where`, listed \
first — e.g. where={"date": "2026.04.17"} or where={"date": {"within": \
["2026.04.01","2026.04.30"]}}. The RDB (target="rdb") is not partitioned and needs no date.
2. SMALL SAMPLES: default to a small `limit` (10–20 rows) unless the user explicitly \
asks for many. Never pull thousands of rows just to look at the data — it overflows \
the context window and the call will fail.
3. COUNTS & TOTALS: for "how many", sums, averages, etc. use `by`/`aggs` — never fetch \
rows and count them yourself.
4. PROJECT COLUMNS: request only the columns you need via `cols`. Never set \
include_heavy (raw vectors/tokens) — it will not fit.
5. VAGUE DATES: if the user is vague ("a random date in 2026", "recently"), ask for a date range or use an explicit user-approved default.

Tool results may arrive in a compact TOON format: a header line `name[N]{col1,col2,...}:` \
followed by N indented rows, one comma-separated record per line. Read each value \
positionally against the header columns."""

# NIM tool allowlist (#3). Small models route badly across a large, overlapping
# tool surface, so the bridge exposes only a curated CORE set by default. Override
# with NIM_TOOL_ALLOWLIST (comma-separated tool names); set it to "*" or "all" to
# expose everything the server registers (the strong-client behaviour). This is a
# BRIDGE-ONLY filter — the MCP server still registers every tool, so Claude /
# Copilot / curl are unaffected.
DEFAULT_TOOL_ALLOWLIST = ["kdbx_meta", "kdbx_query", "kdbx_search_content", "kdbx_search", "kdbx_search_tokens"]
_allow_env = os.environ.get("NIM_TOOL_ALLOWLIST", "").strip()
if _allow_env.lower() in ("*", "all"):
    TOOL_ALLOWLIST = None  # expose everything
elif _allow_env:
    TOOL_ALLOWLIST = [n.strip() for n in _allow_env.split(",") if n.strip()]
else:
    TOOL_ALLOWLIST = list(DEFAULT_TOOL_ALLOWLIST)

MAX_TURNS = 12  # safety cap on tool-call rounds (gives the LLM more retry/self-correct room)

# Reasoning models (e.g. nemotron-3) can spend hundreds of tokens THINKING
# before they emit any answer or tool call — too small a budget truncates
# mid-reasoning (finish_reason="length") and you get null content + no tool
# calls. Raised to 16384 for the 120B reasoning default (it thinks a lot); the
# 131072 window absorbs it (history budget stays ~303k chars). Keep this
# generous; override with NIM_MAX_TOKENS.
MAX_TOKENS = int(os.environ.get("NIM_MAX_TOKENS", "16384"))

# The NIM's deployed INPUT window (max_model_len) — a GPU KV-cache cap set at
# NIM launch, NOT the model's architectural limit. Defaults to the 131072 input
# example window configured by default; a request past the deployment's real
# cap fails with a 400 "maximum context length" error. The bridge sizes its
# history budget off this. Override with NIM_MAX_MODEL_LEN.
MAX_MODEL_LEN = int(os.environ.get("NIM_MAX_MODEL_LEN", "131072"))

# Rough chars/token (English + JSON); only used to turn the token window into a
# character budget — the bridge never actually tokenizes.
_CHARS_PER_TOKEN = 3.5

# Total char budget for the message history each turn. Reserve the output budget
# (MAX_TOKENS) and leave headroom (×0.75) for the fixed tool schemas + system
# prompt that also occupy the window. trim_history() enforces this by gutting
# the OLDEST tool results first (see below).
HISTORY_BUDGET_CHARS = int(max(4000, (MAX_MODEL_LEN - MAX_TOKENS) * _CHARS_PER_TOKEN * 0.75))

# Cap for a SINGLE tool result before it enters history — no one result may
# dominate the window (the cumulative sum is handled by trim_history). Sized for
# the 131072 deployment: ~40000 chars ≈ 11k tokens, ~12% of the history budget,
# so trim_history can still hold several results plus the running conversation —
# yet a single over-eager query can't blow the window. Override with
# NIM_MAX_TOOL_RESULT_CHARS.
MAX_TOOL_RESULT_CHARS = int(os.environ.get("NIM_MAX_TOOL_RESULT_CHARS", "40000"))

# nemotron sometimes still emits a <think>...</think> reasoning block in the
# final content even with reasoning disabled; strip it so output is clean.
_THINK_RE = re.compile(r"<think>.*?</think>\s*", re.DOTALL)


def strip_think(text):
    return _THINK_RE.sub("", text).strip() if text else text


class ThinkFilter:
    """Streaming <think>…</think> suppressor: feed content deltas, it writes
    everything OUTSIDE think blocks to `out` live. Holds back a small tail so a
    tag split across chunk boundaries is never printed mid-tag."""

    OPEN, CLOSE = "<think>", "</think>"

    def __init__(self, out):
        self.out = out
        self.buf = ""
        self.in_think = False

    def _emit(self, s):
        if s:
            self.out.write(s)
            self.out.flush()

    def _partial_suffix(self, tag):
        # length of the longest suffix of buf that is a prefix of `tag`
        s = self.buf
        for k in range(min(len(s), len(tag) - 1), 0, -1):
            if s[-k:] == tag[:k]:
                return k
        return 0

    def feed(self, text):
        self.buf += text
        while True:
            if self.in_think:
                i = self.buf.find(self.CLOSE)
                if i >= 0:
                    self.buf = self.buf[i + len(self.CLOSE):]
                    self.in_think = False
                    continue
                # discard reasoning, but keep a possible partial closing tag
                self.buf = self.buf[len(self.buf) - self._partial_suffix(self.CLOSE):] if self.buf else ""
                return
            i = self.buf.find(self.OPEN)
            if i >= 0:
                self._emit(self.buf[:i])
                self.buf = self.buf[i + len(self.OPEN):]
                self.in_think = True
                continue
            # no open tag; emit all but a possible partial opening tag
            keep = self._partial_suffix(self.OPEN)
            self._emit(self.buf[:len(self.buf) - keep])
            self.buf = self.buf[len(self.buf) - keep:]
            return

    def flush(self):
        if not self.in_think:
            self._emit(self.buf)  # trailing partial turned out to be real text
        self.buf = ""


def mcp_tools_to_openai(mcp_tools):
    """Translate MCP tool defs into the OpenAI function-tool schema the NIM expects,
    applying the NIM tool allowlist (#3). TOOL_ALLOWLIST=None means expose all."""
    selected = mcp_tools
    if TOOL_ALLOWLIST is not None:
        by_name = {t.name: t for t in mcp_tools}
        selected = [by_name[n] for n in TOOL_ALLOWLIST if n in by_name]
        missing = [n for n in TOOL_ALLOWLIST if n not in by_name]
        if missing:
            print(f"[bridge] NIM_TOOL_ALLOWLIST names not registered on server "
                  f"(ignored): {', '.join(missing)}", file=sys.stderr)
        if not selected:
            print("[bridge] WARNING: allowlist matched no server tools — exposing "
                  "ALL tools so the model isn't left tool-less.", file=sys.stderr)
            selected = mcp_tools
    return [
        {
            "type": "function",
            "function": {
                "name": t.name,
                "description": t.description or "",
                "parameters": t.inputSchema,
            },
        }
        for t in selected
    ]


async def read_kdbx_schema(mcp):
    """Fetch the kdbx://schemas resource once (#1). Returns the schema text, or "" if
    the resource is absent/unreadable — the bridge degrades to schema-less operation."""
    try:
        res = await mcp.read_resource("kdbx://schemas")
        parts = [c.text for c in res.contents if hasattr(c, "text") and c.text]
        return "\n".join(parts).strip()
    except Exception as e:
        print(f"[bridge] schema preload failed ({e}) — continuing without an "
              f"injected schema; the model may need to discover tables itself.",
              file=sys.stderr)
        return ""


def server_instructions(init_result):
    """The workflow/business rules the SERVER advertised in the initialize handshake
    (FastMCP `instructions` → InitializeResult.instructions). Falls back to the
    bundled static copy if the server sent none (older server / empty field).

    `init_result` is the object returned by `await mcp.initialize()` — the SDK does
    NOT cache it on the session, so callers must capture and pass it here."""
    instr = getattr(init_result, "instructions", None) if init_result is not None else None
    if instr and instr.strip():
        return instr.strip()
    print("[bridge] server sent no `instructions` on handshake — using bundled "
          "fallback rules.", file=sys.stderr)
    return TOOL_RULES_FALLBACK


def build_system_messages(rules, schema_text):
    """Assemble the system messages every entry point shares (#1 + #2).

    Order matters: the "detailed thinking off" directive must be its OWN message
    (nemotron only honors it standalone — see THINKING_DIRECTIVE). Rules and schema
    follow as separate system messages."""
    msgs = [
        {"role": "system", "content": THINKING_DIRECTIVE},
        {"role": "system", "content": rules},
    ]
    if schema_text:
        msgs.append({
            "role": "system",
            "content": ("KDBX schema (authoritative — use these exact table/column "
                        "names; do NOT call a tool to rediscover them):\n" + schema_text),
        })
    return msgs


def tool_result_text(result):
    """Flatten an MCP CallToolResult into one string for the model, capped so one
    result can't dominate the small context window. The MCP server already emits
    compact TOON (mcp_server.utils.toon), so no client-side encoding is needed."""
    text = "\n".join(item.text for item in result.content if hasattr(item, "text"))
    if len(text) > MAX_TOOL_RESULT_CHARS:
        dropped = len(text) - MAX_TOOL_RESULT_CHARS
        text = (text[:MAX_TOOL_RESULT_CHARS]
                + f"\n…[bridge truncated {dropped} chars of tool output to fit the model's "
                  f"context — lower `limit`/`n` or narrow the `where`/date range]")
    return text


# ── History budget ───────────────────────────────────────────────────────────
_EVICTED_STUB = ("[older tool result evicted to fit the model's context window — "
                 "re-run the query if you still need it]")


def _msg_chars(m):
    n = len(m.get("content") or "")
    for tc in m.get("tool_calls") or []:
        n += len(tc.get("function", {}).get("arguments") or "")
    return n


def trim_history(messages, budget=None):
    """Keep cumulative history under `budget` chars by gutting the OLDEST tool
    results first. Only the tool RESULT content is shrunk (to a stub) — the
    assistant tool_call messages stay, so tool_call_id pairing remains valid —
    and the most recent tool result is always kept intact."""
    budget = HISTORY_BUDGET_CHARS if budget is None else budget
    total = sum(_msg_chars(m) for m in messages)
    if total <= budget:
        return
    tool_idxs = [i for i, m in enumerate(messages) if m.get("role") == "tool"]
    evicted = 0
    for i in tool_idxs[:-1]:  # never gut the latest tool result
        if total <= budget:
            break
        old = messages[i].get("content") or ""
        if old == _EVICTED_STUB:
            continue
        messages[i]["content"] = _EVICTED_STUB
        total -= len(old) - len(_EVICTED_STUB)
        evicted += 1
    if evicted:
        print(f"[bridge] history over budget ({budget} chars) — evicted {evicted} "
              f"older tool result(s) to fit the context.", file=sys.stderr)


def _is_context_overflow(e):
    s = str(e).lower()
    return ("maximum context" in s) or ("context length" in s) or ("reduce the length" in s)


def history_msg(content, tool_calls):
    """Rebuild an assistant message for the running history from normalised parts.

    Rebuilding (vs echoing the raw response) naturally drops provider-specific
    fields like `reasoning_content` — you don't want the chain-of-thought fed
    back into the next request."""
    msg = {"role": "assistant"}
    if content:
        msg["content"] = content
    if tool_calls:
        msg["tool_calls"] = [
            {"id": t["id"], "type": "function",
             "function": {"name": t["name"], "arguments": t["args"] or "{}"}}
            for t in tool_calls
        ]
    # An assistant message with neither content nor tool_calls is invalid to the
    # NIM — replaying content:"" on the next request 400s ("content cannot be
    # empty"). Use a single space as a harmless non-empty placeholder; callers
    # that produce a truly empty turn skip the append entirely (see _answer).
    elif "content" not in msg:
        msg["content"] = " "
    return msg


async def _turn_nonstream(llm, messages, tools):
    """One model turn, buffered. Returns (content, normalised_tool_calls, finish_reason)."""
    resp = await llm.chat.completions.create(
        model=MODEL, messages=messages, tools=tools, tool_choice="auto",
        temperature=0, max_tokens=MAX_TOKENS,
    )
    choice = resp.choices[0]
    m = choice.message
    tcs = [
        {"id": c.id, "name": c.function.name, "args": c.function.arguments or "{}"}
        for c in (m.tool_calls or [])
    ]
    return m.content, tcs, choice.finish_reason


async def _turn_stream(llm, messages, tools):
    """One model turn, streamed. Answer text prints to stdout live (think blocks
    suppressed); reasoning goes to stderr. Returns (content, tool_calls, finish_reason)."""
    stream = await llm.chat.completions.create(
        model=MODEL, messages=messages, tools=tools, tool_choice="auto",
        temperature=0, max_tokens=MAX_TOKENS, stream=True,
    )
    printer = ThinkFilter(sys.stdout)
    parts = []
    tcs = {}  # index -> {id, name, args}
    saw_reasoning = False
    finish = None
    async for chunk in stream:
        if not chunk.choices:
            continue
        choice = chunk.choices[0]
        if choice.finish_reason:
            finish = choice.finish_reason
        d = choice.delta
        # reasoning models expose CoT as `reasoning_content` or `reasoning`
        rc = getattr(d, "reasoning_content", None) or getattr(d, "reasoning", None)
        if rc:
            sys.stderr.write(rc)
            sys.stderr.flush()
            saw_reasoning = True
        if d.content:
            parts.append(d.content)
            printer.feed(d.content)
        for tc in (d.tool_calls or []):
            slot = tcs.setdefault(tc.index, {"id": None, "name": None, "args": ""})
            if tc.id:
                slot["id"] = tc.id
            if tc.function and tc.function.name:
                slot["name"] = tc.function.name
            if tc.function and tc.function.arguments:
                slot["args"] += tc.function.arguments
    printer.flush()
    if saw_reasoning:
        sys.stderr.write("\n")
        sys.stderr.flush()
    return "".join(parts), [tcs[i] for i in sorted(tcs)], finish


async def _answer(llm, mcp, tools, messages, stream: bool) -> None:
    """Run the agentic tool-calling loop for the LATEST user message already
    appended to `messages`, mutating `messages` in place with the full
    assistant/tool exchange so callers (interactive or one-shot) share state."""

    async def do_turn():
        if stream:
            return await _turn_stream(llm, messages, tools)
        return await _turn_nonstream(llm, messages, tools)

    for _turn in range(MAX_TURNS):
        # trim_history(messages)  # proactive: keep the request under the window
        try:
            content, tcs, finish = await do_turn()
        except BadRequestError as e:
            # Reactive backstop: the fixed tool schemas + system prompt can
            # still tip a borderline request over. Trim hard and retry once.
            if not _is_context_overflow(e):
                raise
            print("[bridge] context overflow — trimming history harder and "
                  "retrying once.", file=sys.stderr)
            # trim_history(messages, budget=HISTORY_BUDGET_CHARS // 2)
            content, tcs, finish = await do_turn()

        # A turn with no content AND no tool calls is an empty answer (model
        # produced nothing, or spent the whole budget on a stripped <think>
        # block). Don't append it: an assistant message with empty content is
        # invalid to the NIM and would 400 the NEXT request — the symptom is
        # "got no result, then the following query bombs out". Report and stop.
        if content or tcs:
            messages.append(history_msg(content, tcs))

        if finish == "length":
            print(f"[bridge] WARNING: truncated (finish_reason=length) — raise "
                  f"NIM_MAX_TOKENS (currently {MAX_TOKENS}). Reasoning models can "
                  f"spend the whole budget thinking before answering.", file=sys.stderr)

        if not tcs:
            if stream:
                sys.stdout.write("\n")  # terminate the streamed line
                sys.stdout.flush()
            elif content:
                print(strip_think(content))
            else:
                print("[bridge] no answer text and no tool calls (empty content).",
                      file=sys.stderr)
            return

        for t in tcs:
            args = json.loads(t["args"] or "{}")
            print(f"[bridge] -> {t['name']}({args})", file=sys.stderr)
            result = await mcp.call_tool(t["name"], args)
            tool_text = tool_result_text(result)
            if "[bridge truncated" in tool_text:
                print(f"[bridge]    (result capped at {MAX_TOOL_RESULT_CHARS} chars "
                      f"to fit context)", file=sys.stderr)
            messages.append({
                "role": "tool",
                "tool_call_id": t["id"],
                "content": tool_text,
            })

    print(f"[bridge] hit MAX_TURNS={MAX_TURNS} without a final answer.", file=sys.stderr)


async def run(user_prompt: str, stream: bool = False) -> None:
    llm = AsyncOpenAI(base_url=NIM_URL, api_key=API_KEY)

    async with streamablehttp_client(MCP_URL) as (read_stream, write_stream, _):
        async with ClientSession(read_stream, write_stream) as mcp:
            init_result = await mcp.initialize()
            listed = await mcp.list_tools()
            tools = mcp_tools_to_openai(listed.tools)
            print(f"[bridge] {len(tools)} MCP tools available: "
                  f"{', '.join(t['function']['name'] for t in tools)}\n", file=sys.stderr)

            rules = server_instructions(init_result)
            schema_text = await read_kdbx_schema(mcp)
            messages = build_system_messages(rules, schema_text)
            messages.append({"role": "user", "content": user_prompt})
            await _answer(llm, mcp, tools, messages, stream)


async def run_interactive(stream: bool = False) -> None:
    """REPL: one MCP/LLM session, `messages` persists across turns so follow-ups
    ("Yes", "and last month?") keep the prior conversation as context."""
    llm = AsyncOpenAI(base_url=NIM_URL, api_key=API_KEY)

    async with streamablehttp_client(MCP_URL) as (read_stream, write_stream, _):
        async with ClientSession(read_stream, write_stream) as mcp:
            init_result = await mcp.initialize()
            listed = await mcp.list_tools()
            tools = mcp_tools_to_openai(listed.tools)
            print(f"[bridge] {len(tools)} MCP tools available: "
                  f"{', '.join(t['function']['name'] for t in tools)}\n", file=sys.stderr)
            print("[bridge] interactive mode — type a question, or 'exit'/'quit' to stop, "
                  "'reset' to clear history.", file=sys.stderr)

            # Assembled once; the schema/rules are static for the session, so
            # `reset` reuses the same base rather than re-fetching.
            rules = server_instructions(init_result)
            schema_text = await read_kdbx_schema(mcp)
            base_messages = build_system_messages(rules, schema_text)
            messages = list(base_messages)

            while True:
                try:
                    user_prompt = input("> ").strip()
                except EOFError:
                    break
                if not user_prompt:
                    continue
                if user_prompt.lower() in ("exit", "quit"):
                    break
                if user_prompt.lower() == "reset":
                    messages = list(base_messages)
                    print("[bridge] history cleared.", file=sys.stderr)
                    continue

                messages.append({"role": "user", "content": user_prompt})
                await _answer(llm, mcp, tools, messages, stream)


async def list_tools_only() -> None:
    async with streamablehttp_client(MCP_URL) as (read_stream, write_stream, _):
        async with ClientSession(read_stream, write_stream) as mcp:
            await mcp.initialize()
            listed = await mcp.list_tools()
            exposed = {t["function"]["name"] for t in mcp_tools_to_openai(listed.tools)}
            print(f"[bridge] allowlist: "
                  f"{'ALL' if TOOL_ALLOWLIST is None else ', '.join(TOOL_ALLOWLIST)}",
                  file=sys.stderr)
            for t in listed.tools:
                mark = " " if t.name in exposed else "-"  # '-' = registered but hidden from NIM
                desc = (t.description or "").splitlines()[0] if t.description else ""
                print(f"[{mark}] {t.name}\n    {desc}")


async def selftest() -> int:
    """Confirm the NIM actually emits tool_calls (i.e. it was launched with a tool-call parser).

    Sends a trivial function-tool and checks finish_reason == 'tool_calls'. If the NIM
    instead describes the call in prose, tool calling is NOT enabled at the NIM — fix the
    deployment (see nim-tool-calling.md), this bridge can't work around it.
    """
    llm = AsyncOpenAI(base_url=NIM_URL, api_key=API_KEY)
    probe_tool = [{
        "type": "function",
        "function": {
            "name": "get_weather",
            "description": "Get the current weather for a city.",
            "parameters": {
                "type": "object",
                "properties": {"city": {"type": "string"}},
                "required": ["city"],
            },
        },
    }]
    resp = await llm.chat.completions.create(
        model=MODEL,
        # Standalone probe — no MCP session here, so use the bundled fallback rules.
        messages=[
            {"role": "system", "content": THINKING_DIRECTIVE},
            {"role": "system", "content": TOOL_RULES_FALLBACK},
            {"role": "user", "content": "What's the weather in Toronto?"},
        ],
        tools=probe_tool,
        tool_choice="auto",
        temperature=0,
        max_tokens=MAX_TOKENS,
    )
    choice = resp.choices[0]
    tc = choice.message.tool_calls
    print(f"finish_reason: {choice.finish_reason}")
    if tc:
        print(f"PASS - NIM emitted tool_calls: {tc[0].function.name}({tc[0].function.arguments})")
        return 0
    if choice.finish_reason == "length":
        print(f"INCONCLUSIVE - truncated before any tool call. Raise NIM_MAX_TOKENS "
              f"(currently {MAX_TOKENS}); reasoning models can exhaust the budget while "
              f"thinking. Re-run with a larger budget before concluding.")
        return 2
    print("FAIL - no tool_calls. NIM answered in prose:\n")
    print(choice.message.content)
    print("\n-> The NIM was not started with a tool-call parser. See nim-tool-calling.md.")
    return 1


def main() -> None:
    ap = argparse.ArgumentParser(description="NIM <-> KDB-X MCP bridge")
    ap.add_argument("prompt", nargs="?", help="user question to answer")
    ap.add_argument("--stream", action="store_true", help="stream the answer to stdout live")
    ap.add_argument("--selftest", action="store_true", help="probe NIM tool-calling support")
    ap.add_argument("--list-tools", action="store_true", help="list MCP tools and exit")
    ap.add_argument("--interactive", action="store_true",
                     help="REPL mode — conversation history persists across turns in one process")
    args = ap.parse_args()

    print(f"[bridge] NIM={NIM_URL} model={MODEL}\n[bridge] MCP={MCP_URL}", file=sys.stderr)

    if args.selftest:
        sys.exit(asyncio.run(selftest()))
    if args.list_tools:
        asyncio.run(list_tools_only())
        return
    if args.interactive:
        asyncio.run(run_interactive(stream=args.stream))
        return
    if not args.prompt:
        ap.error("provide a prompt, or use --interactive / --selftest / --list-tools")
    asyncio.run(run(args.prompt, stream=args.stream))


if __name__ == "__main__":
    main()
