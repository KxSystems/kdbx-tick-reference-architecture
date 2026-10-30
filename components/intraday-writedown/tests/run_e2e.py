#!/usr/bin/env python3
"""Disposable end-to-end run of core + intraday-writedown.

Thin wrapper over the core harness: attaches the component, flushes every minute on a
1-second feed so the IDB tier is genuinely exercised, and runs this component's e2e-test.q
(which also runs the core api-test.q and rest-test.q). Expect two to three minutes, most of
it waiting for flushes.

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
       '--port', 'IDB_PORT', '--port', 'CHAINED_RDB_PORT',
       *[a for a in sys.argv[1:] if a == '--keep']]
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
