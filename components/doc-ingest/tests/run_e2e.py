#!/usr/bin/env python3
"""Disposable end-to-end run of core + query-api + batch-ingest + dual-mode + doc-ingest.

Runs this component's e2e-test.q through the core harness: the .rag.* contract against the
INGEST listener (one-hot vectors, so no embedding model is needed), the partitions it writes,
the incremental index refresh on the HDB, dense (and, tokenizer permitting, BM25) retrieval of
the ingested chunks through the gateway API, the PyKX wire-parity client, a restart, and with
--scaled the writer-first fan-out to query-scaling worker HDBs (two workers, VECTOR_HDB_COUNT=2).

Tokenize-on-write needs a Python with pykx + transformers (INGEST_PYTHON, default the dual-mode
venv); without one the listener runs dense-only and the BM25 checks are skipped.

Usage: python3 components/doc-ingest/tests/run_e2e.py [--keep] [--scaled]
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
env = dict(os.environ)
env.setdefault('E2E_OUT', str(HERE / 'e2e-results'))
py = env.get('INGEST_PYTHON') or env.get('DM_PYTHON') or str(ROOT / 'components/dual-mode/.venv/bin/python')
tok = Path(py).exists() and subprocess.run([py, '-c', 'import pykx, transformers'], capture_output=True).returncode == 0
print(f"tokenizer: {'pykx + transformers via ' + py if tok else 'unavailable (dense-only run; BM25 checks skipped)'}")
scaled = '--scaled' in sys.argv
env['DM_E2E_SCALED'] = '1' if scaled else '0'
env['DM_E2E_WORKERS'] = '2' if scaled else '0'
comps = 'doc-ingest' + (',query-scaling' if scaled else '')
cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', comps, '--suite', str(HERE / 'e2e-test.q'),
       '--port', 'INGEST_PORT',
       '--env', 'FH_TIMER=1000', '--env', 'HF_HUB_OFFLINE=1', '--env', 'TRANSFORMERS_OFFLINE=1',
       '--env', 'EMBED_MODEL=sentence-transformers/all-MiniLM-L6-v2', '--env', 'EMBED_DIMS=384', '--env', 'EMBED_METRIC=CS',
       '--env', f'INGEST_PYTHON={py}',
       *[a for a in sys.argv[1:] if a == '--keep']]
if scaled:
    cmd += ['-m', '2', '--port', 'QR_PORT', '--port', 'REST_PORT', '--port-range', '12', '--env', 'VECTOR_HDB_COUNT=2']
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
