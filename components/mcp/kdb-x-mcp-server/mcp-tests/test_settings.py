"""Unit tests for the settings sources (settings.py): the server reads its OWN `.env` and only
its own prefixed variables from it.

The defect: run from the repository root, `mcp-server` failed to import because pydantic-settings'
dotenv source copied the stack env file's unprefixed `LOG_LEVEL=debug` onto `ServerConfig.log_level`
(the `KDBX_MCP_` prefix notwithstanding) and the Literal rejected `debug`. No q process, no network.

Run:  components/mcp/kdb-x-mcp-server/.venv/bin/python -m unittest discover \
          -s components/mcp/kdb-x-mcp-server/mcp-tests -p test_settings.py
(also run by components/mcp/tests/unit/gating-test.q through the unit runner when the venv exists)
"""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

os.environ.setdefault("PYKX_LICENSED", "true")
os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
SERVER_DIR = Path(__file__).resolve().parents[1]
# The venv's editable install (.pth) points at the checkout the venv was built in. Run from a
# private copy that symlinks that venv, `import mcp_server` would load the CHECKOUT's source and
# test_env_file_is_the_servers_own would compare two different trees. Put THIS tree's src first
# (PYTHONPATH does the same for the server in scripts/mcp.sh); a no-op in the checkout itself.
sys.path.insert(0, str(SERVER_DIR / "src"))
# Importing mcp_server.settings runs mcp_server/__init__.py -> server.py, which builds AppSettings
# at import (cli_parse_args=True): hide unittest's own arguments from it. The import is made from
# a scratch directory holding exactly the hostile `.env` the defect needs, so this module is the
# repro as well as the test: the import itself used to fail there.
_argv, sys.argv = sys.argv, sys.argv[:1]
_cwd = os.getcwd()
_scratch = tempfile.mkdtemp(prefix="mcp-settings-")
(Path(_scratch) / ".env").write_text("export LOG_LEVEL=debug\nexport PORT=1\nexport HOST=nowhere\nexport TIMEOUT=99\n")
os.chdir(_scratch)
try:
    from mcp_server.settings import ENV_FILE, SERVER_DIR as SETTINGS_SERVER_DIR, KDBConfig, ServerConfig  # noqa: E402
finally:
    os.chdir(_cwd)
    sys.argv = _argv
    shutil.rmtree(_scratch, ignore_errors=True)   # the scratch dir served its purpose at import

# the unprefixed names a stack env file (samples/env/core.env, a user's .env) is known to carry
STACK_ENV = "export LOG_LEVEL=debug\nexport PORT=1\nexport HOST=nowhere\nexport TIMEOUT=99\nexport RETRY=7\nexport K=1\n"


class EnvFileLocation(unittest.TestCase):
    def test_env_file_is_the_servers_own(self):
        self.assertEqual(SETTINGS_SERVER_DIR, SERVER_DIR)
        self.assertEqual(ENV_FILE, SERVER_DIR / ".env")
        self.assertTrue((SERVER_DIR / "sample_env").exists(), "SERVER_DIR must be kdb-x-mcp-server/ (holds sample_env)")
        for cls in (ServerConfig, KDBConfig):
            self.assertEqual(Path(cls.model_config["env_file"]), ENV_FILE, cls.__name__)

    def test_cwd_env_file_is_not_read(self):
        """A `.env` in the working directory with the stack's unprefixed names changes nothing."""
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / ".env").write_text(STACK_ENV + "export KDBX_MCP_PORT=9999\n")
            cwd = os.getcwd()
            os.chdir(d)
            try:
                s, k = ServerConfig(), KDBConfig()
            finally:
                os.chdir(cwd)
        self.assertEqual(s.log_level, "INFO")
        self.assertEqual((s.port, s.host), (8000, "127.0.0.1"))
        self.assertEqual((k.port, k.host, k.timeout, k.retry, k.k), (5000, "127.0.0.1", 1, 2, 5))


class PrefixIsAuthoritative(unittest.TestCase):
    """Even the server's own `.env` may carry unprefixed names (a copied stack file): they are ignored."""

    def _with_env_file(self, text):
        with tempfile.NamedTemporaryFile("w", suffix=".env", delete=False) as f:
            f.write(text)
        try:
            return ServerConfig(_env_file=f.name), KDBConfig(_env_file=f.name)
        finally:
            os.unlink(f.name)

    def test_unprefixed_variables_do_not_reach_the_fields(self):
        s, k = self._with_env_file(STACK_ENV)
        self.assertEqual(s.log_level, "INFO")
        self.assertEqual((s.port, s.host), (8000, "127.0.0.1"))
        self.assertEqual((k.port, k.host, k.timeout, k.retry, k.k), (5000, "127.0.0.1", 1, 2, 5))

    def test_prefixed_variables_still_apply(self):
        s, k = self._with_env_file(STACK_ENV + "export KDBX_MCP_LOG_LEVEL=warning\nexport KDBX_MCP_PORT=8123\n"
                                   "export KDBX_DB_PORT=5013\nexport KDBX_DB_TIMEOUT=5\n")
        self.assertEqual(s.log_level, "WARNING")
        self.assertEqual(s.port, 8123)
        self.assertEqual((k.port, k.timeout), (5013, 5))

    def test_prefix_match_is_case_insensitive_like_the_env_source(self):
        s, _ = self._with_env_file("kdbx_mcp_log_level=error\n")
        self.assertEqual(s.log_level, "ERROR")


class LogLevelCase(unittest.TestCase):
    def test_lowercase_and_mixed_case_levels_are_accepted(self):
        for given, want in (("debug", "DEBUG"), ("Info", "INFO"), ("warning", "WARNING"), ("ERROR", "ERROR"), ("critical", "CRITICAL")):
            self.assertEqual(ServerConfig(log_level=given).log_level, want, given)

    def test_an_unknown_level_is_still_rejected(self):
        with self.assertRaises(Exception):
            ServerConfig(log_level="verbose")

    def test_process_environment_lowercase_level(self):
        old = os.environ.get("KDBX_MCP_LOG_LEVEL")
        os.environ["KDBX_MCP_LOG_LEVEL"] = "debug"
        try:
            self.assertEqual(ServerConfig().log_level, "DEBUG")
        finally:
            if old is None:
                del os.environ["KDBX_MCP_LOG_LEVEL"]
            else:
                os.environ["KDBX_MCP_LOG_LEVEL"] = old


class ImportFromAHostileDirectory(unittest.TestCase):
    def test_server_imports_from_a_directory_whose_env_has_lowercase_log_level(self):
        """The reported failure, end to end: a fresh interpreter imports the server package from a
        directory whose `.env` is a stack env file. It used to die with `literal_error ... 'debug'`."""
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / ".env").write_text(STACK_ENV)
            env = dict(os.environ, PYTHONPATH=str(SERVER_DIR / "src"), PYKX_LICENSED="true",
                       HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
            env.pop("KDBX_MCP_LOG_LEVEL", None)
            r = subprocess.run([sys.executable, "-c",
                                "from mcp_server.settings import ServerConfig; print(ServerConfig().log_level)"],
                               cwd=d, env=env, capture_output=True, text=True, timeout=300)
        self.assertEqual(r.returncode, 0, r.stderr[-2000:])
        self.assertEqual(r.stdout.strip().splitlines()[-1], "INFO")


if __name__ == "__main__":
    unittest.main()
