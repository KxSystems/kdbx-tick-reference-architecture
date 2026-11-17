"""Unit tests for the shared error handling of the tools (utils/errors.py) and for the tools'
use of it: the gateway's `error`msg dictionary is reported as status: error with a consistent
error_type whether it is RETURNED (every .api.* entry point, .kxgw.query) or SIGNALLED (an older
gateway); a target="all" result in which every tier failed is an error and one in which some
tiers failed is a partial success with per-tier errors; a table is a success. No q process and
no network: a fake connection answers the entry points with canned K objects and evaluates the
tools' q lambdas (ENCODE, _BUILD_PARAMS) locally with pykx, which needs a licence (the q-side
cases are skipped without one).

Run:  components/mcp/kdb-x-mcp-server/.venv/bin/python -m unittest discover \
          -s components/mcp/kdb-x-mcp-server/mcp-tests -p test_errors.py
(also run by components/mcp/tests/unit/errors-test.q through the unit runner when the venv exists)
"""
import asyncio
import logging
import os
import unittest
from contextlib import asynccontextmanager
from unittest import mock

os.environ.setdefault("PYKX_LICENSED", "true")
os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
# AppSettings parses the command line and reads ./.env at import — same dance as test_gating.py
import sys  # noqa: E402
from pathlib import Path  # noqa: E402
_argv, sys.argv = sys.argv, sys.argv[:1]
_cwd = os.getcwd()
os.chdir(Path(__file__).resolve().parents[1])
try:
    from mcp_server import server  # noqa: E402,F401
finally:
    os.chdir(_cwd)
    sys.argv = _argv

import pykx as kx  # noqa: E402

from mcp_server.utils import errors  # noqa: E402
from mcp_server.utils.errors import (  # noqa: E402
    ENCODE, RUNTIME, TIMEOUT, UNAVAILABLE, VALIDATION, classify, decode, error_response, reason,
    tiers_response,
)
from mcp_server.tools import kdbx_list_indexes, kdbx_meta, kdbx_query, kdbx_run_q_sql_query, kdbx_search  # noqa: E402

logging.getLogger("mcp_server").setLevel(logging.CRITICAL)

LICENSED = bool(getattr(kx, "licensed", False))


def run(coro):
    return asyncio.get_event_loop().run_until_complete(coro)


# ── fake gateway connection ──────────────────────────────────────────────

class FakeConn:
    """Answers an entry point (".api.query" ...) with a canned K object or raises the canned
    exception; evaluates a q lambda source (the tools' ENCODE / _BUILD_PARAMS) locally."""

    def __init__(self, responses):
        self.responses = responses
        self.calls = []

    async def __call__(self, code, *args):
        self.calls.append(code)
        if isinstance(code, str) and code.lstrip().startswith("{"):
            return kx.q(code, *args)
        v = self.responses[code]
        if isinstance(v, BaseException):
            raise v
        return v


def fake_connection(responses):
    @asynccontextmanager
    async def cm():
        yield FakeConn(responses)
    return cm


def q(src):
    return kx.q(src)


ERR_VALIDATION = '`error`msg!("Table is not available on requested target: content";"")'
ERR_UNAVAIL = '`error`msg!("No available HDB";"")'
ERR_RUNTIME = '`error`msg!("RDB query failed";"nosuchtable")'
TABLE = '([] time:3#.z.n; sym:`a`b`c; price:1 2 3f)'
PARTIAL = '`rdb`hdb!(' + TABLE + ';' + ERR_UNAVAIL + ')'
ALL_FAILED = '`rdb`hdb!(`error`msg!("No available RDB";"");' + ERR_UNAVAIL + ')'
ALL_FAILED_MIXED = '`rdb`hdb!(' + ERR_RUNTIME + ';' + ERR_UNAVAIL + ')'


# ── classification ───────────────────────────────────────────────────────

class Classify(unittest.TestCase):
    def test_validation_texts(self):
        for msg in ("Table is not available on requested target: content", "Missing required param: table",
                    "Unknown table: nosuch", "Invalid target: must be one of all, rdb, hdb",
                    "Unknown target: idb; expected one of all, rdb, hdb", "Unknown tier(s) in query dictionary: x",
                    "Unknown filter column(s) for energy: foo", "Unknown filter operator(s): like",
                    "Only select/exec queries allowed; got head: !", "Forbidden function in query: system",
                    "Parse error: (", "Invalid kdb+ literal 'x' for type 'd': type", "table must be a symbol",
                    "HDB queries on 'energy' must include a `date` filter to avoid scanning every partition",
                    "vector cannot be empty", "n must be >= 1", "No BM25 index for requested table",
                    "BAD_REQUEST: d must be a valid partition date (YYYY.MM.DD)"):
            with self.subTest(msg=msg):
                self.assertEqual(classify(msg), VALIDATION)

    def test_unavailable_texts(self):
        for msg in ("No available HDB", "No QP workers available", "QR not connected", "QR disconnected mid-query",
                    "Server busy, queue full", "gateway not connected", "[Errno 61] Connection refused"):
            with self.subTest(msg=msg):
                self.assertEqual(classify(msg), UNAVAILABLE)

    def test_timeout_texts(self):
        self.assertEqual(classify("Request timed out after 0D00:00:06"), TIMEOUT)

    def test_runtime_texts(self):
        for msg in ("RDB query failed: nosuchtable", "HDB query failed", "Query failed: length",
                    "Query execution failed: type", "type", ""):
            with self.subTest(msg=msg):
                self.assertEqual(classify(msg), RUNTIME)

    def test_validation_wins_over_a_runtime_looking_suffix(self):
        self.assertEqual(classify("Unknown table: x (query failed)"), VALIDATION)

    def test_a_non_string_is_classified_by_its_text(self):
        self.assertEqual(classify(RuntimeError("No available RDB")), UNAVAILABLE)


class ErrorResponse(unittest.TestCase):
    def test_shape_and_default_hint(self):
        r = error_response("Unknown table: x")
        self.assertEqual(r["status"], "error")
        self.assertEqual(r["error_type"], VALIDATION)
        self.assertEqual(r["message"], "Unknown table: x")
        self.assertIn("kdbx://schemas", r["hint"])

    def test_tool_hint_overrides_the_default(self):
        r = error_response("Unknown table: x", hints={VALIDATION: "mine"})
        self.assertEqual(r["hint"], "mine")

    def test_a_callable_hint_sees_the_message(self):
        r = error_response("Unknown table: x", hints={VALIDATION: lambda m: "saw " + m})
        self.assertEqual(r["hint"], "saw Unknown table: x")

    def test_a_hint_for_another_class_is_not_used(self):
        r = error_response("No available HDB", hints={VALIDATION: "mine"})
        self.assertEqual(r["error_type"], UNAVAILABLE)
        self.assertIn("retry", r["hint"])

    def test_explicit_type_and_extra_fields(self):
        r = error_response("x", error_type="config", hint="h", table="t")
        self.assertEqual((r["error_type"], r["hint"], r["table"]), ("config", "h", "t"))
        self.assertNotIn("hint", error_response("x", error_type="config"))   # no default for config

    def test_reason_joins_error_and_msg(self):
        self.assertEqual(reason({"error": "HDB query failed", "msg": "nosuchtable"}), "HDB query failed: nosuchtable")
        self.assertEqual(reason({"error": "No available HDB", "msg": ""}), "No available HDB")
        self.assertEqual(reason({"error": "boom"}), "boom")


# ── the q envelope ───────────────────────────────────────────────────────

@unittest.skipUnless(LICENSED, "pykx is not licensed: the q envelope cannot be evaluated locally")
class Envelope(unittest.TestCase):
    def enc(self, src, m=50):
        return decode(kx.q(ENCODE, q(src), m))

    def test_a_table(self):
        d = self.enc(TABLE, 2)
        self.assertEqual((d["shape"], d["total"], len(d["rows"])), ("table", 3, 2))
        self.assertEqual(d["rows"][0]["sym"], "a")

    def test_a_keyed_table_is_a_table_not_a_tier_dictionary(self):
        d = self.enc('([s:`a`b] v:1 2)')
        self.assertEqual((d["shape"], d["total"]), ("table", 2))

    def test_an_atom(self):
        d = self.enc("42")
        self.assertEqual((d["shape"], d["total"], d["rows"]), ("table", 1, 42))

    def test_an_error_dictionary_with_a_q_error(self):
        d = self.enc(ERR_RUNTIME)
        self.assertEqual(d, {"shape": "error", "error": "RDB query failed", "msg": "nosuchtable"})

    def test_an_error_dictionary_with_symbol_fields(self):
        d = self.enc('`error`msg!(`type;`x)')
        self.assertEqual(d, {"shape": "error", "error": "type", "msg": "x"})

    def test_an_error_dictionary_without_msg(self):
        d = self.enc('(enlist `error)!enlist "boom"')
        self.assertEqual(d, {"shape": "error", "error": "boom", "msg": ""})

    def test_a_partial_all_result(self):
        d = self.enc(PARTIAL, 2)
        self.assertEqual(d["shape"], "tiers")
        self.assertEqual(list(d["tiers"]), ["rdb", "hdb"])
        self.assertEqual(len(d["tiers"]["rdb"]), 2)
        self.assertEqual(d["counts"], {"rdb": 3, "hdb": 0})
        self.assertEqual(d["tiers"]["hdb"], {"error": "No available HDB", "msg": ""})

    def test_an_all_result_of_atoms(self):
        d = self.enc('`rdb`hdb!5 3')
        self.assertEqual(d["tiers"], {"rdb": 5, "hdb": 3})

    def test_reason_q_matches_the_python_reason(self):
        for src in (ERR_RUNTIME, ERR_UNAVAIL, '`error`msg!(`type;`x)'):
            with self.subTest(src=src):
                d = self.enc(src)
                self.assertEqual(kx.q(errors.REASON_Q, q(src)).py().decode(), reason(d))


class TiersResponse(unittest.TestCase):
    def test_every_tier_failed_is_an_error_with_the_common_class(self):
        r = tiers_response({"tiers": {"rdb": {"error": "No available RDB", "msg": ""},
                                      "hdb": {"error": "No available HDB", "msg": ""}}, "counts": {}}, 50)
        self.assertEqual((r["status"], r["error_type"]), ("error", UNAVAILABLE))
        self.assertIn("every tier failed: rdb: No available RDB; hdb: No available HDB", r["message"])
        self.assertEqual(r["errors"]["hdb"]["error_type"], UNAVAILABLE)
        self.assertNotIn("data", r)

    def test_mixed_classes_are_runtime(self):
        r = tiers_response({"tiers": {"rdb": {"error": "RDB query failed", "msg": "nosuchtable"},
                                      "hdb": {"error": "No available HDB", "msg": ""}}, "counts": {}}, 50)
        self.assertEqual((r["status"], r["error_type"]), ("error", RUNTIME))
        self.assertEqual(r["errors"]["rdb"]["error_type"], RUNTIME)
        self.assertEqual(r["errors"]["hdb"]["error_type"], UNAVAILABLE)

    def test_some_tiers_failed_is_a_partial_success(self):
        r = tiers_response({"tiers": {"rdb": [{"a": 1}], "hdb": {"error": "No available HDB", "msg": ""}},
                            "counts": {"rdb": 1, "hdb": 0}}, 50)
        self.assertEqual(r["status"], "success")
        self.assertTrue(r["partial"])
        self.assertEqual(r["data"], {"rdb": [{"a": 1}]})
        self.assertEqual(r["errors"], {"hdb": {"error": "No available HDB", "msg": "", "error_type": UNAVAILABLE}})
        self.assertIn("1 of 2 tiers failed (hdb)", r["message"])

    def test_no_failure_is_a_plain_success(self):
        r = tiers_response({"tiers": {"rdb": [{"a": 1}], "hdb": []}, "counts": {"rdb": 1, "hdb": 0}}, 50)
        self.assertEqual(r, {"status": "success", "data": {"rdb": [{"a": 1}], "hdb": []}})

    def test_truncation_is_reported_per_tier(self):
        r = tiers_response({"tiers": {"rdb": [{"a": 1}, {"a": 2}], "hdb": []}, "counts": {"rdb": 1000, "hdb": 0}}, 2)
        self.assertIn("rdb has 1000", r["message"])

    def test_the_data_key_is_the_tools(self):
        r = tiers_response({"tiers": {"rdb": [], "hdb": []}, "counts": {}}, 50, data_key="records", table="t")
        self.assertEqual(r, {"status": "success", "table": "t", "records": {"rdb": [], "hdb": []}})


# ── the tools ────────────────────────────────────────────────────────────

@unittest.skipUnless(LICENSED, "pykx is not licensed: the tools' q lambdas cannot be evaluated locally")
class KdbxQuery(unittest.TestCase):
    def call(self, result, target="rdb", table="energy", partitioned=("energy",)):
        # the client-side date rule applies to hdb/all on a partitioned table; the `all cases
        # here are about the gateway's reply shape, so they run against a non-partitioned table
        responses = {".api.partitionedTables": kx.SymbolVector(list(partitioned)), ".api.query": result}
        with mock.patch.object(kdbx_query, "async_kdbx_connection", fake_connection(responses)):
            return run(kdbx_query.kdbx_query_impl(table, target))

    def test_a_table_is_a_success(self):
        r = self.call(q(TABLE))
        self.assertEqual(r["status"], "success")
        self.assertEqual(len(r["data"]), 3)

    def test_a_returned_validation_error_is_an_error_not_a_success_with_the_dict_as_data(self):
        r = self.call(q(ERR_VALIDATION))
        self.assertEqual((r["status"], r["error_type"]), ("error", VALIDATION))
        self.assertEqual(r["message"], "Table is not available on requested target: content")
        self.assertIn("target", r["hint"])
        self.assertNotIn("data", r)

    def test_a_signalled_validation_error_old_gateway_is_classified_the_same(self):
        r = self.call(kx.QError("Table is not available on requested target: content"))
        self.assertEqual((r["status"], r["error_type"]), ("error", VALIDATION))
        self.assertEqual(r["message"], "Table is not available on requested target: content")

    def test_returned_and_signalled_messages_agree(self):
        a = self.call(q('`error`msg!("Unknown table: nosuch";"")'), table="nosuch")
        b = self.call(kx.QError("Unknown table: nosuch"), table="nosuch")
        self.assertEqual((a["error_type"], a["message"], a["hint"]), (b["error_type"], b["message"], b["hint"]))

    def test_a_tier_runtime_error_is_runtime_with_the_q_error(self):
        r = self.call(q(ERR_RUNTIME))
        self.assertEqual((r["status"], r["error_type"], r["message"]), ("error", RUNTIME, "RDB query failed: nosuchtable"))

    def test_a_tier_with_no_connection_is_unavailable(self):
        r = self.call(q(ERR_UNAVAIL), target="hdb", partitioned=())
        self.assertEqual((r["status"], r["error_type"]), ("error", UNAVAILABLE))

    def test_all_with_every_tier_failed_is_an_error(self):
        r = self.call(q(ALL_FAILED), target="all", partitioned=())
        self.assertEqual((r["status"], r["error_type"]), ("error", UNAVAILABLE))
        self.assertEqual(sorted(r["errors"]), ["hdb", "rdb"])

    def test_all_with_mixed_failures_is_a_runtime_error(self):
        r = self.call(q(ALL_FAILED_MIXED), target="all", partitioned=())
        self.assertEqual((r["status"], r["error_type"]), ("error", RUNTIME))

    def test_all_with_some_tiers_failed_is_a_partial_success(self):
        r = self.call(q(PARTIAL), target="all", partitioned=())
        self.assertEqual(r["status"], "success")
        self.assertTrue(r["partial"])
        self.assertEqual(len(r["data"]["rdb"]), 3)
        self.assertEqual(r["errors"]["hdb"]["error_type"], UNAVAILABLE)
        self.assertNotIn("hdb", r["data"])

    def test_all_with_every_tier_answering_is_a_success_keyed_by_tier(self):
        r = self.call(q('`rdb`hdb!(' + TABLE + ';' + TABLE + ')'), target="all", partitioned=())
        self.assertEqual(r, {"status": "success", "data": {"rdb": mock.ANY, "hdb": mock.ANY}})

    def test_the_client_side_date_rule_is_validation(self):
        r = self.call(q(TABLE), target="hdb")
        self.assertEqual((r["status"], r["error_type"]), ("error", VALIDATION))
        self.assertIn("date", r["message"])

    def test_a_connection_failure_is_unavailable(self):
        r = self.call(ConnectionRefusedError("[Errno 61] Connection refused"))
        self.assertEqual((r["status"], r["error_type"]), ("error", UNAVAILABLE))

    def test_the_dispatch_is_still_the_direct_entry_point_call(self):
        responses = {".api.partitionedTables": kx.SymbolVector([]), ".api.query": q(TABLE)}
        cm = fake_connection(responses)
        seen = []
        import contextlib

        @contextlib.asynccontextmanager
        async def spy():
            async with cm() as c:
                yield c
                seen.extend(c.calls)
        with mock.patch.object(kdbx_query, "async_kdbx_connection", spy):
            run(kdbx_query.kdbx_query_impl("energy", "rdb"))
        self.assertIn(".api.query", seen)
        self.assertEqual(seen[-1], ENCODE)


@unittest.skipUnless(LICENSED, "pykx is not licensed")
class KdbxRunQSqlQuery(unittest.TestCase):
    def call(self, result, query="select from energy", target="rdb"):
        with mock.patch.object(kdbx_run_q_sql_query, "async_kdbx_connection", fake_connection({".api.qsql": result})):
            return run(kdbx_run_q_sql_query.run_q_sql_query_impl(query, target))

    def test_a_table_is_a_success(self):
        self.assertEqual(self.call(q(TABLE))["status"], "success")

    def test_a_returned_rejection_is_a_validation_error(self):
        r = self.call(q('`error`msg!("Only select/exec queries allowed; got head: !";"")'), "select from energy")
        self.assertEqual((r["status"], r["error_type"]), ("error", VALIDATION))
        self.assertIn("read-only", r["hint"])

    def test_a_signalled_rejection_old_gateway_matches(self):
        a = self.call(q('`error`msg!("Forbidden function in query: system";"")'))
        b = self.call(kx.QError("Forbidden function in query: system"))
        self.assertEqual((a["status"], a["error_type"], a["message"]), (b["status"], b["error_type"], b["message"]))

    def test_a_tier_failure_is_runtime(self):
        r = self.call(q(ERR_RUNTIME))
        self.assertEqual((r["error_type"], r["message"]), (RUNTIME, "RDB query failed: nosuchtable"))

    def test_no_tier_is_unavailable(self):
        self.assertEqual(self.call(q(ERR_UNAVAIL), target="hdb")["error_type"], UNAVAILABLE)

    def test_client_side_checks_carry_the_class(self):
        self.assertEqual(self.call(None, query="update x:1 from energy")["error_type"], VALIDATION)
        self.assertEqual(self.call(None, target="all")["error_type"], VALIDATION)
        self.assertEqual(self.call(None, query="  ")["error_type"], VALIDATION)


@unittest.skipUnless(LICENSED, "pykx is not licensed")
class KdbxMeta(unittest.TestCase):
    def call(self, result, table=None):
        with mock.patch.object(kdbx_meta, "async_kdbx_connection", fake_connection({".api.meta": result})):
            return run(kdbx_meta.kdbx_meta_impl(table))

    def test_a_returned_unknown_table_is_a_validation_error_with_the_meta_hint(self):
        r = self.call(q('`error`msg!("Unknown table: nosuch";"")'), "nosuch")
        self.assertEqual((r["status"], r["error_type"]), ("error", VALIDATION))
        self.assertEqual(r["message"], "Unknown table: nosuch")
        self.assertIn("kdbx_meta()", r["hint"])

    def test_a_signalled_unknown_table_matches(self):
        r = self.call(kx.QError("Unknown table: nosuch"), "nosuch")
        self.assertEqual((r["status"], r["error_type"], r["message"]), ("error", VALIDATION, "Unknown table: nosuch"))

    def test_no_hdb_is_unavailable(self):
        self.assertEqual(self.call(q(ERR_UNAVAIL), "energy")["error_type"], UNAVAILABLE)

    def test_the_tables_list_is_a_success(self):
        r = self.call(q('([] table:`energy`weather)'))
        self.assertEqual(r, {"status": "success", "tables": ["energy", "weather"]})


@unittest.skipUnless(LICENSED, "pykx is not licensed")
class KdbxListIndexes(unittest.TestCase):
    def call(self, result):
        with mock.patch.object(kdbx_list_indexes, "async_kdbx_connection", fake_connection({".api.listIndexes": result})):
            return run(kdbx_list_indexes.kdbx_list_indexes_impl())

    def test_a_returned_error_is_classified(self):
        r = self.call(q(ERR_UNAVAIL))
        self.assertEqual((r["status"], r["error_type"], r["message"]), ("error", UNAVAILABLE, "No available HDB"))

    def test_a_signalled_error_is_classified(self):
        self.assertEqual(self.call(kx.QError("QR not connected"))["error_type"], UNAVAILABLE)

    def test_a_table_is_a_success(self):
        r = self.call(q('([] index:`hnsw0`bm25; table:`vectors`vectors)'))
        self.assertEqual((r["status"], r["count"]), ("success", 2))


@unittest.skipUnless(LICENSED, "pykx is not licensed")
class KdbxSearch(unittest.TestCase):
    def call(self, result):
        async def embed(_text):
            return [0.1, 0.2]
        responses = {".api.searchVec": result}
        with mock.patch.object(kdbx_search, "async_kdbx_connection", fake_connection(responses)), \
                mock.patch.object(kdbx_search, "kdbx_embed_query", embed):
            return run(kdbx_search.kdbx_search_impl("vectors", "q", "hnsw0"))

    def test_a_returned_gateway_error_dictionary_is_classified(self):
        r = self.call(q('`error`msg!("Missing required param: index";"")'))
        self.assertEqual((r["status"], r["error_type"], r["message"]), ("error", VALIDATION, "Missing required param: index"))
        self.assertIn("index names", r["hint"])
        self.assertEqual(r["table"], "vectors")

    def test_an_aiu_envelope_failure_is_classified(self):
        r = self.call(q('`success`result`error!(0b; (); "index not found: hnsw9")'))
        self.assertEqual((r["status"], r["error_type"]), ("error", VALIDATION))

    def test_a_signalled_error_old_gateway_matches(self):
        r = self.call(kx.QError("Missing required param: index"))
        self.assertEqual((r["status"], r["error_type"], r["message"]), ("error", VALIDATION, "Missing required param: index"))

    def test_no_worker_is_unavailable(self):
        self.assertEqual(self.call(q('`error`msg!("No QP workers available";"")'))["error_type"], UNAVAILABLE)

    def test_a_result_envelope_is_a_success(self):
        r = self.call(q('`success`result`error!(1b; ([] vectorID:`a`b; date:2#.z.d; distance:0.1 0.2); "")'))
        self.assertEqual((r["status"], r["recordsCount"]), ("success", 2))


class EveryToolUsesTheHelper(unittest.TestCase):
    """No gateway-facing tool module keeps a hand-rolled error dictionary."""

    def test_modules_import_the_helper(self):
        here = Path(__file__).resolve().parents[1] / "src/mcp_server/tools"
        for name in ("kdbx_query", "kdbx_run_q_sql_query", "kdbx_meta", "kdbx_list_indexes", "kdbx_search",
                     "kdbx_search_tokens", "kdbx_hybrid_search", "kdbx_search_content", "kdbx_run_sql_query"):
            src = (here / f"{name}.py").read_text()
            with self.subTest(module=name):
                self.assertIn("mcp_server.utils.errors", src)
                self.assertNotIn('"status":"error","message"', src.replace(" ", ""),
                                 "a bare status/message error dictionary bypasses the classification")


if __name__ == "__main__":
    unittest.main()
