#!/usr/bin/env python3
"""Disposable end-to-end run of core + query-api + batch-ingest + dual-mode.

Chunks the DUKES PDF, loads it as content, embeds it (a real sentence-transformers model when a
Python with the component's requirements is available: DM_PYTHON, else
components/dual-mode/.venv/bin/python; otherwise --fake vectors with the semantic checks
skipped), loads the vectors, and exercises dense/BM25 search, the API rules and an incremental
second date. --scaled attaches query-scaling with two workers and VECTOR_HDB_COUNT=2 so the
reader HDB must load the writer's shared index before search is routed to it. --strict runs the
stack with SEARCH_PARAM_MODE=strict, and the suite then asserts that a search naming no table or
index is rejected instead of defaulted.

Usage: python3 components/dual-mode/tests/run_e2e.py [--keep] [--scaled] [--strict]
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
env = dict(os.environ)
env.setdefault('E2E_OUT', str(HERE / 'e2e-results'))
py = env.get('DM_PYTHON') or str(HERE.parent / '.venv/bin/python')
real = Path(py).exists() and subprocess.run([py, '-c', 'import sentence_transformers, pypdf'], capture_output=True).returncode == 0
env['DM_E2E_PY'] = py if real else ''
print(f"embedding: {'real model via ' + py if real else 'fake vectors (no Python with sentence-transformers + pypdf found)'}")
scaled = '--scaled' in sys.argv
env['DM_E2E_SCALED'] = '1' if scaled else '0'
strict = '--strict' in sys.argv
comps = 'dual-mode' + (',query-scaling' if scaled else '')
print(f"search param mode: {'strict' if strict else 'permissive (default)'}")
cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', comps, '--suite', str(HERE / 'e2e-test.q'),
       '--env', 'FH_TIMER=1000', '--env', 'HF_HUB_OFFLINE=1', '--env', 'TRANSFORMERS_OFFLINE=1',
       '--env', 'EMBED_MODEL=sentence-transformers/all-MiniLM-L6-v2', '--env', 'EMBED_DIMS=384', '--env', 'EMBED_METRIC=CS',
       *[a for a in sys.argv[1:] if a == '--keep']]
if strict:
    cmd += ['--env', 'SEARCH_PARAM_MODE=strict']
if scaled:
    cmd += ['-m', '2', '--port', 'QR_PORT', '--port', 'REST_PORT', '--port-range', '12', '--env', 'VECTOR_HDB_COUNT=2']
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
