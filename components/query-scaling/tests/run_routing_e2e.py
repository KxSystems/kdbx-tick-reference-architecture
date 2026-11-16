#!/usr/bin/env python3
"""Target routing through a live GW, with the core alone and with query-scaling attached.

The fixture GW extension core/tests/fixtures/gw-local-target.q registers GW-local and routed
targets; core/tests/fixtures/gw-local-target-test.q asserts how each is served. This wrapper
runs the core harness twice: core alone, then core + query-scaling with two workers — the
composition in which a GW-local target used to come back `error`msg!("Unknown target: ...")
(audit finding of 2026-11-04). About two minutes in all. Needs only the core.

Usage: python3 components/query-scaling/tests/run_routing_e2e.py [--keep] [--core-only | --scaled-only]
Results: components/query-scaling/tests/e2e-results/routing-core and .../routing-scaled
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
FIXTURE = 'core/tests/fixtures/gw-local-target.q'
SUITE = ROOT / 'core/tests/fixtures/gw-local-target-test.q'
keep = [a for a in sys.argv[1:] if a == '--keep']
base = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '--suite', str(SUITE),
        '--env', f'RA_EXT_GW={FIXTURE}', '--env', 'FH_TIMER=1000', *keep]
runs = []
if '--scaled-only' not in sys.argv:
    runs.append(('routing-core', base))
if '--core-only' not in sys.argv:
    runs.append(('routing-scaled', base + ['-c', 'query-scaling', '-m', '2',
                                           '--port', 'QR_PORT', '--port', 'REST_PORT', '--port-range', '12']))
rc = 0
for name, cmd in runs:
    env = dict(os.environ, E2E_OUT=str(HERE / 'e2e-results' / name))
    print(f'== {name}', flush=True)
    r = subprocess.call(cmd, cwd=ROOT, env=env)
    print(f'== {name}: exit {r}', flush=True)
    rc = rc or r
sys.exit(rc)
