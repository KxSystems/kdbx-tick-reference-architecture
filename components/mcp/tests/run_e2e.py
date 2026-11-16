#!/usr/bin/env python3
"""Disposable end-to-end run of core + query-api + mcp.

Starts the stack with the mcp component (the hooks start the Python MCP server and wait for its
/health), then runs this component's e2e-test.q through the core harness: tool registration
seen by a real MCP client, the canned client suite against the sample schema, the live
kdbx://schemas resource, and a restart through mcp.sh. Without dual-mode the search tools must be
absent (graceful degradation); with --with-dual-mode they must be present, the DUKES corpus is
embedded with the real model (DM_PYTHON or components/dual-mode/.venv) and the search tools are
exercised end to end.

The server's own venv is created on first start (uv sync in components/mcp/kdb-x-mcp-server,
gitignored; downloads torch + sentence-transformers). Needs uv and curl.

Usage: python3 components/mcp/tests/run_e2e.py [--keep] [--with-dual-mode]
"""
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
env = dict(os.environ)
env.setdefault('E2E_OUT', str(HERE / 'e2e-results'))
if not shutil.which(env.get('MCP_UV', 'uv')):
    sys.exit('uv is required to run the MCP server (set MCP_UV to its path)')
dual = '--with-dual-mode' in sys.argv
py = env.get('DM_PYTHON') or str(ROOT / 'components/dual-mode/.venv/bin/python')
real = Path(py).exists() and subprocess.run([py, '-c', 'import sentence_transformers, pypdf'], capture_output=True).returncode == 0
env['DM_E2E_PY'] = py if real else ''
env['DM_E2E_DUAL'] = '1' if dual else '0'
if dual:
    print(f"corpus embedding: {'real model via ' + py if real else 'no Python with sentence-transformers + pypdf (corpus phase skipped)'}")
comps = 'mcp' + (',dual-mode' if dual else '')
# MCP_PORT_B: a second free port for the two-stacks-from-one-checkout phase (B4 scoping)
cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', comps, '--suite', str(HERE / 'e2e-test.q'),
       '--port', 'MCP_PORT', '--port', 'MCP_PORT_B',
       '--env', 'FH_TIMER=1000', '--env', 'HF_HUB_OFFLINE=1', '--env', 'TRANSFORMERS_OFFLINE=1',
       '--env', 'EMBED_MODEL=sentence-transformers/all-MiniLM-L6-v2', '--env', 'EMBED_DIMS=384', '--env', 'EMBED_METRIC=CS',
       '--env', 'EMBED_DEVICE=cpu',
       *[a for a in sys.argv[1:] if a == '--keep']]
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
