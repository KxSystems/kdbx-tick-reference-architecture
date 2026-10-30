#!/usr/bin/env python3
"""Oracle check (IMPLEMENTATION.md verification plan, item 4): run the dual-mode reference's own
test suites — copied into tests/oracle/ with path/port/config edits only (see README.md) — against
the fully composed Tick-X stack, and compare with the recorded baselines:

    api-test.q              72/72           (gateway API suite)
    ingest-test.q           19/19           (.rag.* document ingest suite)
    qsql-security-test.q    ALL PASS        (standalone, no stack)
    tests/run_e2e.py        140/147         (extended e2e; 7 recorded failures = defects D1-D7)

Drives core/tests/run_e2e.py with
    -c dual-mode,query-scaling,intraday-writedown,query-api,batch-ingest,doc-ingest -m 2
(doc-ingest is needed by ingest-test.q; --with-mcp adds the mcp component for the reference's
MCP phase; --no-intraday drops intraday-writedown, the one component the reference never had)
and --suite tests/oracle/oracle-suite.q, which runs tests/oracle/e2e_oracle.py. Ports are
allocated by the core harness; one stack at a time; a startup port race is retried once.

Usage: python3 tests/oracle/run_oracle.py [--with-mcp] [--no-intraday] [--keep] [-c comps]
Env:   ORACLE_OUT (results dir; default tests/oracle/results), DM_PYTHON/ORACLE_PY (python with
       sentence-transformers + pypdf; default components/dual-mode/.venv/bin/python)
Exit:  non-zero when any oracle check fails or a baseline is not met.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
ARGS = sys.argv[1:]
WITH_MCP = '--with-mcp' in ARGS
KEEP = '--keep' in ARGS
COMPS = ARGS[ARGS.index('-c') + 1] if '-c' in ARGS else 'dual-mode,query-scaling,intraday-writedown,query-api,batch-ingest,doc-ingest'
if '--no-intraday' in ARGS:
    COMPS = ','.join(c for c in COMPS.split(',') if c != 'intraday-writedown')
if WITH_MCP and 'mcp' not in COMPS.split(','):
    COMPS += ',mcp'
OUT = Path(os.environ.get('ORACLE_OUT', str(HERE / 'e2e-results')))
PY = os.environ.get('ORACLE_PY') or os.environ.get('DM_PYTHON') or str(ROOT / 'components/dual-mode/.venv/bin/python')

BASELINES = {
    'api-test.q': ('72/72', 72, 72),
    'ingest-test.q': ('19/19', 19, 19),
    'qsql-security-test.q': ('ALL PASS', None, None),
    'e2e (tests/run_e2e.py)': ('140/147', 140, 147),
}
# The seven recorded baseline failures (reference app/e2e-results-2026-10-12/REPORT.md §5)
BASELINE_FAILS = {
    'batch-load.sh argument validation reaches the env-file check on this OS (grep -P is Linux-only)': 'D6 Linux-only grep -P',
    'compareWindows two-window comparison': 'D3 api-cmp.q never loaded',
    'REST malformed date parameter is not a 200': 'D7 lenient REST date parsing',
    'retained rest-test.q passes against the sample analytics': 'D4 stale rest-test.q',
    'relaunched worker starts with inflight=0 (no phantom in-flight inherited via handle reuse)': 'D1 QR phantom inflight',
    'backpressure still completes dispatched and queued requests (>=4 ok)': 'D1 consequence',
    'MCP canned suite passes (33 cases, 0 failures)': 'D2 qsql rejects single-column exec',
}


def other_harnesses():
    """Other core-harness runs on this host (same user). Their shutdown.sh kills every q process of this
    checkout whose -procName is not in THEIR topology (core/scripts/shutdown.sh skips the port check when
    ra_port_of fails), so the oracle must not overlap with them."""
    out = subprocess.run(['ps', '-eo', 'pid=,args='], capture_output=True, text=True).stdout
    me = os.getpid()
    return [l.strip()[:120] for l in out.splitlines()
            if 'core/tests/run_e2e.py' in l and 'tests/oracle' not in l and int(l.split()[0]) != me]


def main():
    env = dict(os.environ)
    OUT.mkdir(parents=True, exist_ok=True)
    waited = 0
    while other_harnesses() and waited < 1800:
        if waited == 0:
            print('another core harness is running on this host; waiting for it to finish (its shutdown.sh would kill this stack):',
                  *other_harnesses(), sep='\n  ', flush=True)
        time.sleep(15)
        waited += 15
    if other_harnesses():
        print('WARNING: proceeding with another harness still running; mid-run process losses are then environmental', flush=True)
    real = Path(PY).exists() and subprocess.run([PY, '-c', 'import sentence_transformers, pypdf, transformers'], capture_output=True).returncode == 0
    if not real:
        sys.exit(f'the oracle needs a Python with sentence-transformers + pypdf (set ORACLE_PY); {PY} does not qualify')
    print(f'components: {COMPS}\nembedding python: {PY}\nresults: {OUT}', flush=True)

    # 1. standalone q-SQL security suite (no stack)
    r = run(['q', HERE / 'qsql-security-test.q', '-q'], dict(env, RA_HOME=str(ROOT)), timeout=120)
    (OUT / 'qsql-security-test.out').write_text(r.stdout + r.stderr)
    sec_ok = r.returncode == 0 and 'ALL PASS' in r.stdout
    sec_fail = len([l for l in r.stdout.splitlines() if l.startswith(' FAIL')])
    print(f'qsql-security-test.q: {"ALL PASS" if sec_ok else str(sec_fail) + " FAILURE(S)"}', flush=True)

    # 2. the composed stack through the core harness, oracle-suite.q as the suite
    cmd = [sys.executable, str(ROOT / 'core/tests/run_e2e.py'), '-c', COMPS, '-m', '2', '--suite', str(HERE / 'oracle-suite.q'),
           '--port', 'QR_PORT', '--port', 'REST_PORT', '--port', 'INGEST_PORT', '--port-range', '12',
           '--env', 'FH_TIMER=1000', '--env', 'FLUSH_INTV_MIN=1',
           '--env', 'QUERY_TIMEOUT=3', '--env', 'REQ_TIMEOUT=6', '--env', 'MAX_QUEUE_DEPTH=2',   # the reference e2e stack's settings
           '--env', 'VECTOR_HDB_COUNT=2',                                                        # writer HDB_0 + reader HDB_1
           '--env', 'EMBED_MODEL=sentence-transformers/all-MiniLM-L6-v2', '--env', 'EMBED_DIMS=384', '--env', 'EMBED_METRIC=CS',
           '--env', 'EMBED_PASSAGE_PREFIX=', '--env', 'EMBED_QUERY_PREFIX=',
           '--env', 'HF_HUB_OFFLINE=1', '--env', 'TRANSFORMERS_OFFLINE=1', '--env', 'INGEST_TOKENIZE=1',
           '--env', f'INGEST_PYTHON={PY}', '--env', f'DM_PYTHON={PY}']
    if 'intraday-writedown' in COMPS.split(','):
        cmd += ['--port', 'IDB_PORT', '--port', 'CHAINED_RDB_PORT']
    if WITH_MCP:
        cmd += ['--port', 'MCP_PORT', '--env', 'MCP_TOON_OUTPUT=0', '--env', 'EMBED_DEVICE=cpu']
    if KEEP:
        cmd.append('--keep')
    henv = dict(env, E2E_OUT=str(OUT), ORACLE_OUT=str(OUT), ORACLE_PY=PY, ORACLE_MCP='1' if WITH_MCP else '0', ORACLE_KEEP='1' if KEEP else '0')
    for attempt in (1, 2):
        print(f'\n=== core harness, attempt {attempt}: {" ".join(cmd[1:8])} ... ===', flush=True)
        rc = subprocess.call(cmd, cwd=ROOT, env=henv)
        startup = (OUT / 'startup.out').read_text(errors='replace') if (OUT / 'startup.out').exists() else ''
        if 'Address already in use' in startup and attempt == 1:
            print('startup hit a port collision with another stack on this host; retrying on fresh ports', flush=True)
            continue
        break

    # 3. comparison table
    results = json.loads((OUT / 'results.json').read_text()) if (OUT / 'results.json').exists() else []
    e2e_pass = sum(1 for x in results if x['ok'] is True)
    e2e_fail = [x for x in results if x['ok'] is False]
    e2e_skip = [x for x in results if x['ok'] is None]
    api = parse_q_suite(OUT / 'api-test.out', r'Pass:\s+(\d+)', r'Fail:\s+(\d+)', r'Skip:\s+(\d+)')
    ing = parse_q_suite(OUT / 'ingest-test.out', r'Passed:\s+(\d+)', r'Failed:\s+(\d+)', None)
    rest = parse_q_suite(OUT / 'rest-test.out', r'Pass:\s+(\d+)', r'Fail:\s+(\d+)', r'Skip:\s+(\d+)')

    lines = ['', '=== ORACLE COMPARISON (reference suites vs the composed Tick-X stack) ===', '',
             f'{"suite":<26} {"baseline":<10} {"actual":<22} {"delta":<28} skips']
    lines.append(row('api-test.q', '72/72', api, 72, 72))
    lines.append(row('ingest-test.q', '19/19', ing, 19, 19))
    lines.append(f'{"qsql-security-test.q":<26} {"ALL PASS":<10} {("ALL PASS" if sec_ok else str(sec_fail) + " FAIL"):<22} {("same" if sec_ok else "REGRESSION"):<28} -')
    ran = e2e_pass + len(e2e_fail)
    delta = f'{e2e_pass - 140:+d} passed; {len(e2e_fail)} fail vs 7'
    lines.append(f'{"e2e (tests/run_e2e.py)":<26} {"140/147":<10} {f"{e2e_pass}/{ran}":<22} {delta:<28} {len(e2e_skip)}')
    lines.append(row('  rest-test.q (inside e2e)', '9/13', rest, 9, 13))
    lines += ['', 'Baseline failures (D1-D7) on Tick-X:']
    byname = {x['name']: x for x in results}
    for name, tag in BASELINE_FAILS.items():
        x = byname.get(name) or next((v for k, v in byname.items() if k.startswith(name.split(' (')[0])), None)
        state = 'not run' if x is None else ('PASS' if x['ok'] is True else 'FAIL' if x['ok'] is False else f'SKIP [{x["skip"]}]')
        lines.append(f'  {state:<22} {tag:<40} {name[:70]}')
    if e2e_fail:
        lines += ['', 'e2e FAILURES on Tick-X:']
        lines += [f'  FAIL  {x["name"]}: {x["detail"][:220]}' for x in e2e_fail]
    lines += ['', f'e2e SKIPS ({len(e2e_skip)}), with classification:']
    lines += [f'  [{x["skip"]:<11}] {x["name"]}: {x["detail"]}' for x in e2e_skip]
    for label, path in (('api-test.q', OUT / 'api-test.out'), ('rest-test.q', OUT / 'rest-test.out')):
        sk = [l.strip() for l in path.read_text(errors='replace').splitlines() if '[SKIP]' in l] if path.exists() else []
        if sk:
            lines += ['', f'{label} SKIPS ({len(sk)}):'] + [f'  {s[7:]}' for s in sk]
    fails_api = [l.strip() for l in (OUT / 'api-test.out').read_text(errors='replace').splitlines() if '[FAIL]' in l] if (OUT / 'api-test.out').exists() else []
    fails_ing = [l.strip() for l in (OUT / 'ingest-test.out').read_text(errors='replace').splitlines() if '[FAIL]' in l] if (OUT / 'ingest-test.out').exists() else []
    if fails_api or fails_ing:
        lines += ['', 'retained-suite FAILURES:'] + [f'  {s}' for s in fails_api + fails_ing]
    text = '\n'.join(lines) + '\n'
    print(text, flush=True)
    (OUT / 'comparison.txt').write_text(text)
    ok = sec_ok and not e2e_fail and api[1] == 0 and ing[1] == 0 and api[0] is not None and ing[0] is not None
    sys.exit(0 if ok and rc == 0 else 1)


def run(cmd, env, timeout):
    return subprocess.run(list(map(str, cmd)), cwd=ROOT, env=env, stdin=subprocess.DEVNULL, text=True, errors='replace',
                          capture_output=True, timeout=timeout)


def parse_q_suite(path, pass_re, fail_re, skip_re):
    if not path.exists():
        return (None, None, 0)
    text = path.read_text(errors='replace')
    p = re.search(pass_re, text)
    f = re.search(fail_re, text)
    s = re.search(skip_re, text) if skip_re else None
    return (int(p.group(1)) if p else None, int(f.group(1)) if f else None, int(s.group(1)) if s else 0)


def row(name, baseline, res, bpass, btotal):
    p, f, s = res
    if p is None:
        return f'{name:<26} {baseline:<10} {"not run":<22} {"-":<28} -'
    actual = f'{p}/{p + f}' + (f' (+{s} skipped)' if s else '')
    delta = ('same' if (p, f) == (bpass, btotal - bpass) else f'{p - bpass:+d} passed, {f} fail') + ('' if not s else f', {s} not applicable')
    return f'{name:<26} {baseline:<10} {actual:<22} {delta:<28} {s}'


if __name__ == '__main__':
    main()
