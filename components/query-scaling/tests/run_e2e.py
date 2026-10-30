#!/usr/bin/env python3
"""Disposable end-to-end run of core + query-scaling with two workers.

Thin wrapper over the core harness: attaches the component with -m 2 on free ports, a tight
queue (MAX_QUEUE_DEPTH=1), a short request timeout (REQ_TIMEOUT=6) and database timeout
(QUERY_TIMEOUT=4) so backpressure and timeout paths are exercised, and runs this component's
e2e-test.q (which also runs the core api-test.q and rest-test.q). About two minutes.

Usage: python3 components/query-scaling/tests/run_e2e.py [--keep]
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
env = dict(os.environ)
env.setdefault('E2E_OUT', str(HERE / 'e2e-results'))
cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', 'query-scaling', '-m', '2',
       '--suite', str(HERE / 'e2e-test.q'),
       '--port', 'QR_PORT', '--port', 'REST_PORT', '--port-range', '12',
       '--env', 'MAX_QUEUE_DEPTH=1', '--env', 'REQ_TIMEOUT=6', '--env', 'QUERY_TIMEOUT=4', '--env', 'FH_TIMER=1000',
       *[a for a in sys.argv[1:] if a == '--keep']]
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
