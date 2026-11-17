"""Unit tests for the capability gating of the MCP tools (tools/__init__.py).

A tool module declares what the connected process must provide (REQUIRES_SEARCH, REQUIRES_SQL,
REQUIRES_AI_LIBS); register_tools registers it only when every declared capability is present,
so a client never sees a tool that cannot work on this gateway. No q process and no network:
the capability probes are injected, and a fake FastMCP records what was registered.

Run:  components/mcp/kdb-x-mcp-server/.venv/bin/python -m unittest discover \
          -s components/mcp/kdb-x-mcp-server/mcp-tests -p test_gating.py
(also run by components/mcp/tests/unit/gating-test.q through the unit runner when the venv exists)
"""
import importlib
import logging
import os
import types
import unittest

os.environ.setdefault("PYKX_LICENSED", "true")
os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
# AppSettings parses the command line at import (cli_parse_args=True); unittest's own
# arguments would be rejected as unknown server options, so hide them from it. It also reads a
# `.env` from the current directory (a stack env file at the repository root carries a
# lowercase LOG_LEVEL the server's Literal rejects), so import from the server directory, as
# mcp.sh runs it.
import sys  # noqa: E402
from pathlib import Path  # noqa: E402
_argv, sys.argv = sys.argv, sys.argv[:1]
_cwd = os.getcwd()
os.chdir(Path(__file__).resolve().parents[1])
try:
    from mcp_server import server  # noqa: E402
finally:
    os.chdir(_cwd)
    sys.argv = _argv
from mcp_server.tools import (  # noqa: E402
    _discover_tool_modules,
    missing_capabilities,
    register_tools,
    required_capabilities,
)

logging.getLogger("mcp_server").setLevel(logging.CRITICAL)

STRUCTURED = ["kdbx_meta", "kdbx_query", "kdbx_run_q_sql_query"]
SEARCH = ["kdbx_hybrid_search", "kdbx_list_indexes", "kdbx_search", "kdbx_search_content", "kdbx_search_tokens"]
SQL = ["kdbx_run_sql_query"]
AI_LIBS = ["kdbx_raw_hybrid_search", "kdbx_similarity_search"]   # the raw-table kdbx_sim_search module


class FakeMCP:
    """Records the tool names FastMCP would register."""

    def __init__(self):
        self.tools = []

    def tool(self, *args, **kwargs):
        def deco(fn):
            self.tools.append(fn.__name__)
            return fn
        return deco


def probes(search=False, sql=False, ai_libs=False):
    return {"SEARCH": lambda: search, "SQL": lambda: sql, "AI_LIBS": lambda: ai_libs}


def module(name):
    return importlib.import_module(f"mcp_server.tools.{name}")


class Declarations(unittest.TestCase):
    def test_every_declared_capability_is_one_the_server_probes(self):
        known = set(probes())
        for name in _discover_tool_modules():
            with self.subTest(module=name):
                self.assertTrue(set(required_capabilities(module(name))) <= known,
                                f"{name} declares {required_capabilities(module(name))}")

    def test_sql_tool_requires_sql_only(self):
        self.assertEqual(required_capabilities(module("kdbx_run_sql_query")), ["SQL"])

    def test_raw_table_similarity_requires_ai_libs_not_the_search_api(self):
        self.assertEqual(required_capabilities(module("kdbx_sim_search")), ["AI_LIBS"])

    def test_search_tools_require_the_search_api(self):
        for name in ("kdbx_search", "kdbx_search_tokens", "kdbx_hybrid_search", "kdbx_search_content", "kdbx_list_indexes"):
            with self.subTest(module=name):
                self.assertEqual(required_capabilities(module(name)), ["SEARCH"])

    def test_structured_tools_declare_nothing(self):
        for name in ("kdbx_query", "kdbx_meta", "kdbx_run_q_sql_query"):
            with self.subTest(module=name):
                self.assertEqual(required_capabilities(module(name)), [])

    def test_unknown_capability_is_reported_as_missing(self):
        fake = types.ModuleType("fake_tool")
        fake.REQUIRES_FOO = True
        fake.REQUIRES_SQL = True
        self.assertEqual(missing_capabilities(fake, probes(sql=True)), ["FOO (unknown capability)"])

    def test_a_false_flag_declares_nothing(self):
        fake = types.ModuleType("fake_tool")
        fake.REQUIRES_SQL = False
        self.assertEqual(required_capabilities(fake), [])
        self.assertEqual(missing_capabilities(fake, probes()), [])


class Registration(unittest.TestCase):
    def register(self, **caps):
        mcp = FakeMCP()
        registered = register_tools(mcp, probes=probes(**caps))
        self.assertEqual(sorted(mcp.tools), sorted(registered), "the module lists must match what FastMCP saw")
        return sorted(registered)

    def test_gateway_without_search_sql_or_ai_registers_the_structured_tools_only(self):
        self.assertEqual(self.register(), STRUCTURED)

    def test_search_api_adds_the_search_tools_and_nothing_else(self):
        self.assertEqual(self.register(search=True), sorted(STRUCTURED + SEARCH))

    def test_sql_interface_adds_kdbx_run_sql_query(self):
        self.assertEqual(self.register(sql=True), sorted(STRUCTURED + SQL))

    def test_ai_libs_add_the_raw_table_similarity_tools(self):
        self.assertEqual(self.register(ai_libs=True), sorted(STRUCTURED + AI_LIBS))

    def test_everything_present_registers_everything(self):
        self.assertEqual(self.register(search=True, sql=True, ai_libs=True),
                         sorted(STRUCTURED + SEARCH + SQL + AI_LIBS))

    def test_every_registered_tool_name_is_unique_across_modules(self):
        names = self.register(search=True, sql=True, ai_libs=True)
        self.assertEqual(len(names), len(set(names)), f"duplicate tool names: {names}")
        mcp = FakeMCP()
        register_tools(mcp, probes=probes(search=True, sql=True, ai_libs=True))
        self.assertEqual(len(mcp.tools), len(set(mcp.tools)), "two modules define a tool function with the same name")

    def test_a_tool_is_never_registered_when_its_capability_is_absent(self):
        for name in SQL + ["kdbx_similarity_search"] + SEARCH:
            self.assertNotIn(name, self.register())


class DefaultProbes(unittest.TestCase):
    """Without injected probes the gate follows the flags server._check_kdb_connection sets."""

    def setUp(self):
        self._saved = (server.is_search_available(), server.is_sql_available(), server.is_ai_libs_available())

    def tearDown(self):
        server.set_search_available(self._saved[0])
        server.set_sql_available(self._saved[1])
        server.set_ai_libs_available(self._saved[2])

    def test_sql_flag_gates_the_sql_tool(self):
        server.set_sql_available(False)
        self.assertEqual(missing_capabilities(module("kdbx_run_sql_query")), ["SQL"])
        server.set_sql_available(True)
        self.assertEqual(missing_capabilities(module("kdbx_run_sql_query")), [])

    def test_search_flag_gates_the_search_tools(self):
        server.set_search_available(False)
        self.assertEqual(missing_capabilities(module("kdbx_search")), ["SEARCH"])
        server.set_search_available(True)
        self.assertEqual(missing_capabilities(module("kdbx_search")), [])

    def test_ai_libs_flag_gates_the_raw_table_search(self):
        server.set_ai_libs_available(False)
        self.assertEqual(missing_capabilities(module("kdbx_sim_search")), ["AI_LIBS"])
        server.set_ai_libs_available(True)
        self.assertEqual(missing_capabilities(module("kdbx_sim_search")), [])


class Dispatch(unittest.TestCase):
    """kdbx_query / kdbx_search dispatch as a DIRECT call of the entry point (query-scaling
    defers only direct calls of .kxgw.entryPoints; a wrapper lambda would block the GW)."""

    def test_kdbx_query_dispatches_the_entry_point_directly(self):
        self.assertEqual(module("kdbx_query")._DISPATCH, ".api.query")
        self.assertNotIn("-8!", module("kdbx_query")._BUILD_PARAMS)

    def test_kdbx_search_dispatches_the_entry_point_directly(self):
        self.assertEqual(module("kdbx_search")._DISPATCH, ".api.searchVec")
        self.assertNotIn("-8!", module("kdbx_search")._BUILD_PARAMS)


if __name__ == "__main__":
    unittest.main()
