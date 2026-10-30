#!/usr/bin/env python3
"""Disposable end-to-end run of core + query-api.

Runs this component's e2e-test.q through the core harness. With --scaled it attaches
query-scaling as well (two workers) and runs the same suite, proving the API rides the
deferred-sync dispatch unchanged. The standalone q-SQL security suite is run first (no stack).

Usage: python3 components/query-api/tests/run_e2e.py [--keep] [--scaled]
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
env = dict(os.environ)
env.setdefault('E2E_OUT', str(HERE / 'e2e-results'))
env['RA_HOME'] = str(ROOT)

print('qsql-security-test.q (standalone)')
r = subprocess.run(['q', str(HERE / 'qsql-security-test.q'), '-q'], cwd=ROOT, env=env, stdin=subprocess.DEVNULL)
if r.returncode:
    sys.exit(r.returncode)

scaled = '--scaled' in sys.argv
comps = 'query-api,query-scaling' if scaled else 'query-api'
cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', comps, '--suite', str(HERE / 'e2e-test.q'),
       '--env', 'FH_TIMER=1000', *[a for a in sys.argv[1:] if a == '--keep']]
if scaled:
    cmd += ['-m', '2', '--port', 'QR_PORT', '--port', 'REST_PORT', '--port-range', '12']
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
