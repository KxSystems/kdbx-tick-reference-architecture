#!/usr/bin/env python3
"""Disposable end-to-end run of core + intraday-writedown + query-scaling with one worker.

Thin wrapper over the core harness: attaches both components with -m 1 on free ports, flushes
every minute on a 1-second feed, and runs composition-test.q — who saves a day in every order
of failure and return of the writedown RDB, the chained RDB and the replica (the priority
election and the fenced end of day). Five to six minutes, most of it waiting for flushes.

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
       '--port', 'IDB_PORT', '--port', 'CHAINED_RDB_PORT', '--port', 'QR_PORT', '--port', 'REST_PORT', '--port-range', '6',
       '--env', 'FLUSH_INTV_MIN=1', '--env', 'FH_TIMER=1000',
       *[a for a in sys.argv[1:] if a == '--keep']]
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
