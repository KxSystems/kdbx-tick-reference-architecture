#!/usr/bin/env python3
"""Disposable end-to-end run of the core tick architecture through its own lifecycle scripts.

Creates a temporary data/log directory and an env file on free loopback ports, starts the
stack with core/scripts/startup.sh, runs the q suites (core/tests/e2e-test.q, which itself
runs api-test.q and rest-test.q) plus script- and configuration-level checks (fail-loud
catalog and schema errors, scoped shutdown), and shuts the stack down.

Usage: python3 core/tests/run_e2e.py [--keep] [-c components] [-m scale] [--suite path/e2e-test.q]
                                     [--env KEY=VAL ...] [--port VAR ...] [--port-range N]
       -c       attach components (comma list); --suite runs that q suite instead of the core one;
       --env    extra lines for the generated env file (FLUSH_INTV_MIN=1 ...)
       --port   allocate a free port for VAR (component ports); --port-range N allocates N
                contiguous free ports and exports PARALLEL_PORT_RANGE_START
Env:   E2E_OUT (directory for the run log and outputs; default core/tests/e2e-results)

Exit status is non-zero when any check fails. Requires q on PATH with kx.log, kx.printf and
kx.rest, plus curl.
"""
import os
import random
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / 'core'
KEEP = '--keep' in sys.argv
COMPONENTS = ''
if '-c' in sys.argv:
    COMPONENTS = sys.argv[sys.argv.index('-c') + 1]
SUITE = Path(sys.argv[sys.argv.index('--suite') + 1]).resolve() if '--suite' in sys.argv else CORE / 'tests/e2e-test.q'
SCALE = sys.argv[sys.argv.index('-m') + 1] if '-m' in sys.argv else ''
# Extra port variables a component needs (--port VAR) and a contiguous range (--port-range N ->
# PARALLEL_PORT_RANGE_START); all ports come from one pool so they never collide with each other.
EXTRA_PORTS = [sys.argv[i + 1] for i, a in enumerate(sys.argv) if a == '--port']
PORT_RANGE = int(sys.argv[sys.argv.index('--port-range') + 1]) if '--port-range' in sys.argv else 0
EXTRA_ENV = [sys.argv[i + 1] for i, a in enumerate(sys.argv) if a == '--env']
OUT = Path(os.environ.get('E2E_OUT', str(CORE / 'tests/e2e-results')))
RESULTS = []
T0 = time.time()


def log(msg):
    print(f'[{time.time()-T0:7.1f}s] {msg}', flush=True)


def check(name, ok, detail=''):
    ok = bool(ok)
    RESULTS.append((name, ok, str(detail)[:400]))
    print(('  PASS  ' if ok else '  FAIL  ') + name + ('' if ok or not detail else f'\n          -> {str(detail)[:400]}'), flush=True)
    return ok


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def can_bind(port):
    with socket.socket() as s:
        try:
            s.bind(('127.0.0.1', port))
            return True
        except OSError:
            return False


def allocate_ports(names, range_size):
    """Distinct free ports for every name, plus a contiguous free range that overlaps none of them."""
    taken = set()
    ports = {}
    for n in names:
        p = free_port()
        while p in taken:
            p = free_port()
        taken.add(p)
        ports[n] = p
    base = None
    if range_size:
        # The block lives BELOW the OS ephemeral range (49152+ on macOS and Linux): a block picked
        # with bind(0) sits inside it, where any process's outgoing connection can land on one of
        # our ports between this probe and the launch — observed as "Address already in use" on a
        # worker port when several stacks share a machine. Listeners below 49152 are stable.
        starts = list(range(20000, 40000 - range_size, range_size))
        random.shuffle(starts)
        for cand in starts[:400]:
            if all(can_bind(q) and q not in taken for q in range(cand, cand + range_size)):
                base = cand
                break
        if base is None:
            raise SystemExit('no free contiguous port range found')
    return ports, base


def port_open(port, timeout=0.2):
    try:
        with socket.create_connection(('127.0.0.1', port), timeout=timeout):
            return True
    except OSError:
        return False


def run(cmd, env, timeout=600, cwd=ROOT):
    return subprocess.run(list(map(str, cmd)), cwd=cwd, env=env, stdin=subprocess.DEVNULL, text=True,
                          errors='replace', capture_output=True, timeout=timeout)


def main():
    work = Path(tempfile.mkdtemp(prefix='core-e2e-'))
    log(f'work dir {work}')
    core_names = ('TICK_PORT', 'RDB_PORT', 'HDB_PORT', 'GW_PORT', 'FH_PORT', 'RTE_PORT')
    allports, base = allocate_ports(list(core_names) + EXTRA_PORTS, PORT_RANGE)
    ports = {k: allports[k] for k in core_names}
    envfile = work / 'env'
    lines = [f'export {k}={v}' for k, v in allports.items()]
    if base is not None:
        lines.append(f'export PARALLEL_PORT_RANGE_START={base}')
    lines += [f'export TPLOG_DIR={work}/tplogs', f'export HDB_DIR={work}/hdb', f'export IDB_DIR={work}/idb',
              f'export PROCESS_LOG_DIR={work}/proclogs', 'export FH_TIMER=1000', 'export LOG_LEVEL=info']
    lines += [f'export {kv}' for kv in EXTRA_ENV]
    envfile.write_text('\n'.join(lines) + '\n')
    envvars = dict(ln.split('=', 1) for ln in (x[len('export '):] for x in lines))
    env = dict(os.environ)
    for k in ('RA_HOME', 'RA_CORE', 'SCHEMA_DIR', 'CATALOG_FILE', 'PROCESS_LOG_DIR', 'HDB_DIR', 'TPLOG_DIR', 'RTE_ENRICH_FILE'):
        env.pop(k, None)
    cargs = (['-c', COMPONENTS] if COMPONENTS else []) + (['-m', SCALE] if SCALE else [])
    started = False
    try:
        # ── Configuration-level negative checks (no stack needed) ──────────────
        log('Phase 0: fail-loud configuration')
        neg = work / 'neg-hdb'          # an empty HDB dir: `\l` would load any .q file placed here
        neg.mkdir()
        files = work / 'neg-files'      # catalogs and probes live apart from the HDB dir
        files.mkdir()
        base = dict(env, RA_HOME=str(ROOT), LOG_FILE='0', PROCESS_LOG_DIR=str(files))
        r = run(['q', 'core/src/hdb.q', '-hdbDir', neg, '-schemaDir', ROOT / 'samples/schemas', '-procName', 'NEG'],
                dict(base, CATALOG_FILE='/nonexistent/catalog.q'), timeout=60)
        check('missing catalog is fatal', r.returncode != 0 and 'Deployment catalog not found' in r.stdout + r.stderr, (r.stdout + r.stderr)[-300:])
        r = run(['q', 'core/src/hdb.q', '-hdbDir', neg, '-schemaDir', '/nonexistent', '-procName', 'NEG'], base, timeout=60)
        check('missing schema directory is fatal', r.returncode != 0 and 'directory not found' in r.stdout + r.stderr, (r.stdout + r.stderr)[-300:])
        bad = files / 'cat.q'
        bad.write_text('.catalog.placement:(!) . flip ((`energy;`rdb`hdb);(`weather;`rdb`hdb));\n'
                       '.catalog.partitioned:`energy`weather; .catalog.streaming:`energy`weather;\n')
        r = run(['q', 'core/src/hdb.q', '-hdbDir', neg, '-schemaDir', ROOT / 'samples/schemas', '-procName', 'NEG'],
                dict(base, CATALOG_FILE=str(bad)), timeout=60)
        check('catalog missing a schema table is fatal', r.returncode != 0 and 'missing from the catalog' in r.stdout + r.stderr, (r.stdout + r.stderr)[-300:])
        bad.write_text('.catalog.placement:(!) . flip ((`energyRaw;`symbol$());(`energy;`rdb`idb);(`weather;`rdb`hdb);(`weatherHeatIndex;`rdb`hdb));\n'
                       '.catalog.partitioned:`energy`weather`weatherHeatIndex; .catalog.streaming:`energy`weather`weatherHeatIndex;\n')
        r = run(['q', 'core/src/hdb.q', '-hdbDir', neg, '-schemaDir', ROOT / 'samples/schemas', '-procName', 'NEG'],
                dict(base, CATALOG_FILE=str(bad)), timeout=60)
        check('catalog with an unregistered tier is fatal', r.returncode != 0 and 'unknown tier' in r.stdout + r.stderr, (r.stdout + r.stderr)[-300:])
        r = run(['q', 'core/src/hdb.q', '-hdbDir', neg, '-schemaDir', ROOT / 'samples/schemas', '-ext', 'components/nope/x.q', '-procName', 'NEG'], base, timeout=60)
        check('missing extension file is fatal', r.returncode != 0 and 'Extension file not found' in r.stdout + r.stderr, (r.stdout + r.stderr)[-300:])
        r = run(['q', 'core/utils/catalog-gen.q', '-schemaDir', ROOT / 'samples/schemas'], base, timeout=60)
        gen = files / 'gen.q'
        gen.write_text(r.stdout)
        check('catalog-gen.q emits a catalog', r.returncode == 0 and '.catalog.placement' in r.stdout, r.stderr[-300:])
        # validate the generated catalog by loading it in a short-lived process
        probe = files / 'probe.q'
        probe.write_text('exit 0;\n')
        r = run(['q', 'core/src/hdb.q', '-hdbDir', neg, '-schemaDir', ROOT / 'samples/schemas', '-ext', probe, '-procName', 'NEG'],
                dict(base, CATALOG_FILE=str(gen)), timeout=60)
        check('generated catalog validates', r.returncode == 0 and 'Deployment catalog valid' in r.stdout + r.stderr, (r.stdout + r.stderr)[-300:])

        # ── Start the stack through the lifecycle scripts ─────────────────────
        log('Phase 1: startup.sh')
        r = run([CORE / 'scripts/startup.sh', '-e', envfile, *cargs], env, timeout=180)
        started = True
        (work / 'startup.out').write_text(f'exit={r.returncode}\n' + r.stdout + r.stderr)
        check('startup.sh exits 0', r.returncode == 0, r.stdout[-800:] + r.stderr[-400:])
        check('startup.sh verified every process', r.stdout.count('[OK]') >= 6 and '[DEAD]' not in r.stdout + r.stderr, r.stdout[-600:])
        for k, p in ports.items():
            check(f'{k} {p} is listening', port_open(p))
        topo = (work / 'proclogs/.topology').read_text() if (work / 'proclogs/.topology').exists() else ''
        check('topology recorded', 'COMPONENTS=' in topo and f'ENV_FILE={Path(envfile).resolve()}' in topo, topo)

        # ── q suites ──────────────────────────────────────────────────────────
        log(f'Phase 2: {SUITE.relative_to(ROOT) if SUITE.is_relative_to(ROOT) else SUITE}')
        e2e_env = dict(env, **envvars)
        r = run(['q', SUITE, '-gwPort', ports['GW_PORT'], '-tpPort', ports['TICK_PORT'], '-fhPort', ports['FH_PORT'],
                 '-rtePort', ports['RTE_PORT'], '-procName', 'e2e', '-envFile', envfile], e2e_env, timeout=1200)
        (work / 'e2e.out').write_text(r.stdout + r.stderr)
        for line in (r.stdout + '\n' + r.stderr).splitlines():
            if line.startswith('PASS '):
                check(line[5:], True)
            elif line.startswith('FAIL '):
                check(line[5:], False)
        m = re.search(r'RESULT pass=(\d+) fail=(\d+)', r.stdout)
        check(f'{SUITE.name} completed', bool(m) and r.returncode == 0, r.stdout[-600:] + r.stderr[-400:])

        # ── Script-level checks ───────────────────────────────────────────────
        log('Phase 3: lifecycle scoping and shutdown')
        decoy_port = free_port()
        decoy = subprocess.Popen(['q', '-p', str(decoy_port), '-procName', 'TP'], cwd=work, env=env, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(1)
        r = run([CORE / 'scripts/shutdown.sh', '-e', envfile], env, timeout=60)
        started = False
        check('shutdown.sh exits 0', r.returncode == 0, r.stdout[-400:] + r.stderr[-400:])
        time.sleep(1)
        check('shutdown.sh stopped every stack port', not any(port_open(p) for p in ports.values()))
        check('shutdown.sh left an unrelated q process named TP alone', decoy.poll() is None)
        decoy.kill()
        decoy.wait()
        check('shutdown.sh left the watchdog pause flag', (work / 'proclogs/.monitor-paused').exists())
        r = run([CORE / 'scripts/monitor.sh', '-e', envfile], env, timeout=60)
        check('monitor.sh honours the pause flag after shutdown', r.returncode == 0 and 'paused' in r.stdout, r.stdout[-300:])
        r = run([CORE / 'scripts/monitor.sh', 'status', '-e', envfile], env, timeout=60)
        check('monitor.sh status reports the stopped stack as down', r.returncode != 0 and r.stdout.count('[DEAD]') >= 6, r.stdout[-300:])
    finally:
        if started:
            run([CORE / 'scripts/shutdown.sh', '-e', envfile], env, timeout=60)
        OUT.mkdir(parents=True, exist_ok=True)
        failed = [n for n, ok, _ in RESULTS if not ok]
        summary = [f'core e2e: {len(RESULTS) - len(failed)}/{len(RESULTS)} passed', '']
        summary += [('PASS ' if ok else 'FAIL ') + n + (f'  -> {d}' if d and not ok else '') for n, ok, d in RESULTS]
        (OUT / 'summary.txt').write_text('\n'.join(summary) + '\n')
        for f in ('e2e.out', 'startup.out'):
            if (work / f).exists():
                shutil.copy(work / f, OUT / f)
        if (work / 'proclogs').exists():
            shutil.copytree(work / 'proclogs', OUT / 'proclogs', dirs_exist_ok=True)
        log(f'{len(RESULTS) - len(failed)}/{len(RESULTS)} checks passed; results in {OUT}')
        if not KEEP:
            shutil.rmtree(work, ignore_errors=True)
        else:
            log(f'kept {work}')
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
