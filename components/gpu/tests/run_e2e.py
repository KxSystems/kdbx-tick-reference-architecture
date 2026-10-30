#!/usr/bin/env python3
"""Disposable end-to-end run of core + query-api + batch-ingest + dual-mode + gpu.

Runs this component's e2e-test.q through the core harness: the enable-gate logic, the gateway
routing and searchParams validation, the HDB designation (-cuvsServe 1 on the core HDB, or on
worker HDB_0 with --scaled), a corpus of fake vectors loaded through the dual-mode pipeline, and
then either the CAGRA build/load/search path (on a host with kx.cuvs, libcuvs and a GPU) or, where
kx.cuvs is absent, the clean degradation (envelope errors, hnsw0 unaffected) with the GPU checks
SKIPPED. The kx.gpu benchmarks run with the GPU when the module loads and CPU-only otherwise.

Usage: python3 components/gpu/tests/run_e2e.py [--keep] [--scaled]
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
env = dict(os.environ)
env.setdefault('E2E_OUT', str(HERE / 'e2e-results'))
py = env.get('DM_PYTHON') or str(ROOT / 'components/dual-mode/.venv/bin/python')
if not (Path(py).exists() and subprocess.run([py, '-c', 'import pypdf'], capture_output=True).returncode == 0):
    py = 'python3'
env['DM_E2E_PY'] = py
scaled = '--scaled' in sys.argv
env['DM_E2E_SCALED'] = '1' if scaled else '0'
comps = 'gpu' + (',query-scaling' if scaled else '')
cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', comps, '--suite', str(HERE / 'e2e-test.q'),
       '--env', 'FH_TIMER=1000', '--env', 'HF_HUB_OFFLINE=1', '--env', 'TRANSFORMERS_OFFLINE=1',
       '--env', 'EMBED_MODEL=sentence-transformers/all-MiniLM-L6-v2', '--env', 'EMBED_DIMS=384', '--env', 'EMBED_METRIC=CS',
       '--env', 'CUVS_ENABLE=1', '--env', 'CUVS_INDEX_NAME=cagra0',
       *[a for a in sys.argv[1:] if a == '--keep']]
if scaled:
    cmd += ['-m', '2', '--port', 'QR_PORT', '--port', 'REST_PORT', '--port-range', '12',
            '--env', 'VECTOR_HDB_COUNT=2', '--env', 'CUVS_HDB_COUNT=1']
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
