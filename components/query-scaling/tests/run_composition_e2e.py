#!/usr/bin/env python3
"""Disposable end-to-end run of core + intraday-writedown + query-scaling with one worker.

Thin wrapper over the core harness: attaches both components with -m 1 on free ports (room
for one more triplet: the suite runs scale.sh up 1), flushes every minute on a 1-second feed,
and runs composition-test.q — the WDB as the only saver beside the election (nobody is
elected), the replica shedding on the cuts, an end of day that reaches every HDB including one
added at runtime, the WDB down at an end of day, and a replica and a TP restart. About three
minutes.

Usage: python3 components/query-scaling/tests/run_composition_e2e.py [--keep]
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
env = dict(os.environ)
env.setdefault('E2E_OUT', str(HERE / 'e2e-results' / 'composition'))
cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', 'intraday-writedown,query-scaling', '-m', '1',
       '--suite', str(HERE / 'composition-test.q'),
       '--port', 'IDB_PORT', '--port', 'WDB_PORT', '--port', 'QR_PORT', '--port', 'REST_PORT', '--port-range', '6',
       '--env', 'FLUSH_INTV_MIN=1', '--env', 'FH_TIMER=1000',
       *[a for a in sys.argv[1:] if a == '--keep']]
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
