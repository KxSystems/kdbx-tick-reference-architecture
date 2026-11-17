#!/usr/bin/env python3
"""The shared subscriber helper (core/utils/sub.q) against live stacks, both persistence modes.

Thin wrapper over the core harness: runs core/tests/fixtures/sub-fixture-test.q twice, once on
a logging tickerplant (replay from the TP log) and once with REALTIME_PERSIST=0 (no tplog:
the helper must report replay=skipped and stay live-only), each on a disposable stack with a
free SUB_PORT for the fixture subscriber. About three minutes in all.

Usage: python3 core/tests/run_sub_e2e.py [--keep] [--persist-only | --nopersist-only]
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
keep = [a for a in sys.argv[1:] if a == '--keep']
runs = []
if '--nopersist-only' not in sys.argv:
    runs.append(('sub', []))
if '--persist-only' not in sys.argv:
    runs.append(('sub-nopersist', ['--env', 'REALTIME_PERSIST=0']))
rc = 0
for name, extra in runs:
    env = dict(os.environ)
    env['E2E_OUT'] = os.environ.get('E2E_OUT_BASE', str(HERE / 'e2e-results')) + '/' + name
    print(f'=== {name} ===', flush=True)
    cmd = [sys.executable, str(HERE / 'run_e2e.py'), '--suite', str(HERE / 'fixtures/sub-fixture-test.q'),
           '--port', 'SUB_PORT', '--env', 'FH_TIMER=1000', *extra, *keep]
    rc |= subprocess.call(cmd, cwd=ROOT, env=env)
sys.exit(rc)
