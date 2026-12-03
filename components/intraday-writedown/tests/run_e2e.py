#!/usr/bin/env python3
"""Disposable end-to-end run of core + intraday-writedown.

Thin wrapper over the core harness: attaches the component (IDB and WDB on free ports), flushes
every minute on a 1-second feed, and runs this component's e2e-test.q (which also runs the core
api-test.q and rest-test.q): the WDB as the only saver, rdb + idb against the TP log through
several flushes, the WDB killed and restarted mid-day, a forced end of day, and the WDB down
across a forced end of day. Expect about three minutes.

Usage: python3 components/intraday-writedown/tests/run_e2e.py [--keep]
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
env = dict(os.environ)
env.setdefault('E2E_OUT', str(HERE / 'e2e-results'))
cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', 'intraday-writedown',
       '--suite', str(HERE / 'e2e-test.q'), '--env', 'FLUSH_INTV_MIN=1', '--env', 'FH_TIMER=1000',
       '--port', 'IDB_PORT', '--port', 'WDB_PORT',
       *[a for a in sys.argv[1:] if a == '--keep']]
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
