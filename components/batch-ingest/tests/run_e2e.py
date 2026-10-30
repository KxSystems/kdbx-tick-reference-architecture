#!/usr/bin/env python3
"""Disposable end-to-end run of core + batch-ingest.

Runs this component's e2e-test.q through the core harness: loads the sample energy CSV with
column mapping into old partitions, append/overwrite, rejections, --skip-reload plus
reload-hdb.sh, and an end of day with a batch partition present.

Usage: python3 components/batch-ingest/tests/run_e2e.py [--keep]
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
env = dict(os.environ)
env.setdefault('E2E_OUT', str(HERE / 'e2e-results'))
cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', 'batch-ingest', '--suite', str(HERE / 'e2e-test.q'),
       '--env', 'FH_TIMER=1000', *[a for a in sys.argv[1:] if a == '--keep']]
sys.exit(subprocess.call(cmd, cwd=ROOT, env=env))
