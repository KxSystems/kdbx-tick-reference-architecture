#!/usr/bin/env python3
"""Lifecycle e2e for the launcher's scale rule and double-start guard (B5, B12 of
reports/2026-11-04-fix-launcher.md), with real stacks of core + query-scaling on free ports.

Three starts on the SAME directories (so the previous run's .topology is always there):
  A  startup -m 2      header says 2 workers, 2 triplets run, the leader RDB's -hdbPort list is
                       base + HDB_0 + HDB_1; a second startup on the live stack is refused (exit 1,
                       nothing launched, every process still up); scale.sh up 1 -> monitor.sh
                       status follows the record (RDB_2 expected); shutdown
  B  startup -m 3      header says 3, RDB_2/HDB_2/QP_2 run, the leader's list has 4 entries
                       including HDB_2's port (the end-of-day reload reaches it); scale.sh
                       rest-up 1 -> record says REST_GW_COUNT=2; shutdown
  C  startup (no -m)   header says 1 worker and 1 REST adapter and exactly those run: the record
                       left by scale.sh (SCALE=3, REST_GW_COUNT=2) is NOT inherited; the
                       leader's list is base + HDB_0; shutdown

Usage: python3 components/query-scaling/tests/run_lifecycle_e2e.py [--keep]
Results: components/query-scaling/tests/e2e-results/lifecycle/summary.txt
About a minute. Needs q on PATH (kx.log, kx.printf, kx.rest) and the core only.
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

ROOT = Path(__file__).resolve().parents[3]
CORE = ROOT / 'core'
SCALE = ROOT / 'components/query-scaling/scripts/scale.sh'
KEEP = '--keep' in sys.argv
OUT = Path(os.environ.get('E2E_OUT', str(Path(__file__).resolve().parent / 'e2e-results/lifecycle')))
RESULTS = []
T0 = time.time()
WORKERS_MAX = 4          # three triplets plus one scale.sh up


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
    """As core/tests/run_e2e.py: distinct free ports plus a contiguous block below the ephemeral range."""
    taken, ports = set(), {}
    for n in names:
        p = free_port()
        while p in taken:
            p = free_port()
        taken.add(p)
        ports[n] = p
    starts = list(range(20000, 40000 - range_size, range_size))
    random.shuffle(starts)
    for cand in starts[:400]:
        if all(can_bind(q) and q not in taken for q in range(cand, cand + range_size)):
            return ports, cand
    raise SystemExit('no free contiguous port range found')


def port_open(port, timeout=0.2):
    try:
        with socket.create_connection(('127.0.0.1', port), timeout=timeout):
            return True
    except OSError:
        return False


def run(cmd, env, timeout=300, cwd=ROOT, stdin=None):
    return subprocess.run(list(map(str, cmd)), cwd=cwd, env=env, input=stdin, stdin=None if stdin is not None else subprocess.DEVNULL,
                          text=True, errors='replace', capture_output=True, timeout=timeout)


def q_eval(env, port, expr):
    """Evaluate one expression on a live process; its .Q.s1 form, or '' when unreachable."""
    r = run(['q', '-q'], env, timeout=30, stdin=f'h:@[hopen;`::{port};0Ni]; -1 $[null h;"UNREACHABLE";.Q.s1 h "{expr}"]; exit 0\n')
    return r.stdout.strip().splitlines()[-1] if r.stdout.strip() else ''


def ok_lines(out):
    return [ln.split()[-1] for ln in out.splitlines() if '[OK]' in ln]


def main():
    work = Path(tempfile.mkdtemp(prefix='qs-lifecycle-')).resolve()
    log(f'work dir {work}')
    names = ('TICK_PORT', 'RDB_PORT', 'HDB_PORT', 'GW_PORT', 'FH_PORT', 'RTE_PORT', 'QR_PORT', 'REST_PORT')
    ports, base = allocate_ports(names, 3 * WORKERS_MAX)
    hdb_port = lambda i: base + 3 * i + 1
    envfile = work / 'env'
    lines = [f'export {k}={v}' for k, v in ports.items()] + [f'export PARALLEL_PORT_RANGE_START={base}']
    lines += [f'export TPLOG_DIR={work}/tplogs', f'export HDB_DIR={work}/hdb', f'export PROCESS_LOG_DIR={work}/proclogs',
              'export FH_TIMER=1000', 'export LOG_LEVEL=info']
    envfile.write_text('\n'.join(lines) + '\n')
    env = dict(os.environ)
    for k in ('RA_HOME', 'RA_CORE', 'RA_SCALE', 'SCHEMA_DIR', 'CATALOG_FILE', 'PROCESS_LOG_DIR', 'HDB_DIR', 'TPLOG_DIR', 'RTE_ENRICH_FILE'):
        env.pop(k, None)
    topo = work / 'proclogs/.topology'
    startup = [CORE / 'scripts/startup.sh', '-e', envfile, '-c', 'query-scaling']
    shutdown = [CORE / 'scripts/shutdown.sh', '-e', envfile]
    started = False
    outputs = []

    def leader_list():
        s = q_eval(env, ports['RDB_PORT'], 'CLI_ARGS[`hdbPort]')
        return [int(x) for x in re.findall(r'\d+', s)] if s and 'UNREACHABLE' not in s else []

    def stop(label):
        nonlocal started
        r = run(shutdown, env)
        outputs.append((f'shutdown-{label}', r))
        started = False
        time.sleep(1)
        check(f'{label}: shutdown.sh exits 0 and frees every port', r.returncode == 0 and not any(port_open(p) for p in ports.values())
              and not any(port_open(base + i) for i in range(3 * WORKERS_MAX)), r.stdout[-300:] + r.stderr[-300:])

    try:
        # ── A: -m 2 ──────────────────────────────────────────────────────────
        log('A: startup -m 2')
        r = run(startup + ['-m', '2'], env)
        outputs.append(('startup-A', r))
        started = True
        check('A: startup -m 2 exits 0', r.returncode == 0, r.stdout[-600:] + r.stderr[-400:])
        check('A: header reports 2 worker triplets and 1 REST adapter', '[2 worker triplet(s), 1 REST adapter(s)' in r.stdout and 'Scale (-m):       [2]' in r.stdout, r.stdout[:600])
        up = ok_lines(r.stdout)
        check('A: exactly RDB_0..RDB_1 verified [OK]', 'RDB_1' in up and 'RDB_2' not in up and 'REST_GW_0' in up and 'REST_GW_1' not in up, ' '.join(up))
        check('A: 2 workers registered with the QR', 'ready.' in r.stdout and 'Waiting for 2 worker(s)' in r.stdout, r.stdout[-300:])
        ll = leader_list()
        check('A: leader RDB -hdbPort list = base + HDB_0 + HDB_1', ll == [ports['HDB_PORT'], hdb_port(0), hdb_port(1)], ll)
        check('A: topology recorded SCALE=2 REST_GW_COUNT=1', topo.exists() and 'SCALE=2\n' in topo.read_text() and 'REST_GW_COUNT=1\n' in topo.read_text(), topo.read_text() if topo.exists() else 'missing')

        # ── B12: a second startup on the live stack ──────────────────────────
        log('B12: startup again on the live stack')
        before = topo.read_text()
        gw_pid = q_eval(env, ports['GW_PORT'], '.z.i')
        r = run(startup + ['-m', '2'], env)
        outputs.append(('startup-dup', r))
        check('B12: second startup is refused (exit 1)', r.returncode == 1, f'exit={r.returncode} ' + r.stdout[-300:] + r.stderr[-300:])
        check('B12: it names the running processes and the way out', 'already running' in r.stderr and '[UP]' in r.stderr and 'GW' in r.stderr
              and 'shutdown.sh -e' in r.stderr and 'Nothing was started' in r.stderr, r.stderr[-600:])
        check('B12: nothing was launched (no Started lines, record untouched)', 'Started' not in r.stdout and topo.read_text() == before, r.stdout[-300:])
        r2 = run([CORE / 'scripts/monitor.sh', 'status', '-e', envfile], env)
        check('B12: stack intact: monitor.sh status all [OK]', r2.returncode == 0 and '[DEAD]' not in r2.stdout and len(ok_lines(r2.stdout)) == 14, r2.stdout[-400:])
        check('B12: the original GW is the one still serving', q_eval(env, ports['GW_PORT'], '.z.i') == gw_pid and gw_pid not in ('', 'UNREACHABLE'), gw_pid)
        r3 = run(['bash', '-c', f'grep -c "Address already in use" "{work}/proclogs/startup.log" || true'], env)
        check('B12: no duplicate died with "Address already in use"', r3.stdout.strip() in ('0', ''), r3.stdout)

        # ── consumers agree on the running stack's record ─────────────────────
        log('A: scale.sh up 1, then monitor.sh status')
        r = run([SCALE, 'up', '1', '-e', envfile], env)
        outputs.append(('scale-up', r))
        check('A: scale.sh up 1 -> 3 workers', r.returncode == 0 and 'Scaling workers 2 -> 3' in r.stdout, r.stdout[-300:] + r.stderr[-200:])
        time.sleep(3)
        check('A: record now SCALE=3', 'SCALE=3\n' in topo.read_text(), topo.read_text())
        r = run([CORE / 'scripts/monitor.sh', 'status', '-e', envfile], env)
        check('A: monitor.sh status expects and sees RDB_2/HDB_2/QP_2', r.returncode == 0 and all(n in ok_lines(r.stdout) for n in ('RDB_2', 'HDB_2', 'QP_2')), r.stdout[-400:])
        r = run([SCALE, '-e', envfile, 'status'], env)
        check('A: scale.sh -e E status (option first) shows 3 workers', r.returncode == 0 and 'Worker triplets: 3' in r.stdout, r.stdout[-300:] + r.stderr[-200:])
        ll = leader_list()
        check('A: leader list widened to 4 by scale.sh', ll == [ports['HDB_PORT'], hdb_port(0), hdb_port(1), hdb_port(2)], ll)
        stop('A')

        # ── B: -m 3 after a -m 2 run (record says SCALE=3 from scale.sh, REST 1) ──
        log('B: startup -m 3')
        r = run(startup + ['-m', '3'], env)
        outputs.append(('startup-B', r))
        started = True
        check('B: startup -m 3 exits 0', r.returncode == 0, r.stdout[-600:] + r.stderr[-400:])
        check('B: header reports 3 worker triplets', '[3 worker triplet(s), 1 REST adapter(s)' in r.stdout and 'Scale (-m):       [3]' in r.stdout, r.stdout[:600])
        up = ok_lines(r.stdout)
        check('B: RDB_2/HDB_2/QP_2 verified [OK], no RDB_3', all(n in up for n in ('RDB_2', 'HDB_2', 'QP_2')) and 'RDB_3' not in up, ' '.join(up))
        check('B: 3 workers registered with the QR', 'Waiting for 3 worker(s)' in r.stdout and 'ready.' in r.stdout, r.stdout[-300:])
        ll = leader_list()
        check('B: leader RDB -hdbPort list has 4 entries including HDB_2 (EOD reload reaches it)', ll == [ports['HDB_PORT'], hdb_port(0), hdb_port(1), hdb_port(2)], ll)
        r = run([SCALE, 'rest-up', '1', '-e', envfile], env)
        outputs.append(('scale-rest-up', r))
        check('B: scale.sh rest-up 1', r.returncode == 0 and 'Scaling REST adapters 1 -> 2' in r.stdout, r.stdout[-300:] + r.stderr[-200:])
        time.sleep(2)
        check('B: record now SCALE=3 REST_GW_COUNT=2', 'SCALE=3\n' in topo.read_text() and 'REST_GW_COUNT=2\n' in topo.read_text(), topo.read_text())
        r = run([CORE / 'scripts/monitor.sh', 'status', '-e', envfile], env)
        check('B: monitor.sh status expects and sees REST_GW_1', r.returncode == 0 and 'REST_GW_1' in ok_lines(r.stdout), r.stdout[-400:])
        stop('B')

        # ── C: default start: the record (SCALE=3, REST_GW_COUNT=2) is not inherited ──
        log('C: startup with no -m')
        r = run(startup, env)
        outputs.append(('startup-C', r))
        started = True
        check('C: default startup exits 0', r.returncode == 0, r.stdout[-600:] + r.stderr[-400:])
        check('C: header reports 1 worker triplet and 1 REST adapter (default, not the record)', '[1 worker triplet(s), 1 REST adapter(s)' in r.stdout and '(default' in r.stdout, r.stdout[:600])
        up = ok_lines(r.stdout)
        check('C: exactly one triplet and one adapter verified', 'RDB_0' in up and 'RDB_1' not in up and 'REST_GW_0' in up and 'REST_GW_1' not in up and len(up) == 11, ' '.join(up))
        check('C: 1 worker registered with the QR', 'Waiting for 1 worker(s)' in r.stdout and 'ready.' in r.stdout, r.stdout[-300:])
        ll = leader_list()
        check('C: leader RDB -hdbPort list = base + HDB_0 (no phantom HDBs)', ll == [ports['HDB_PORT'], hdb_port(0)], ll)
        check('C: record rewritten SCALE=1 REST_GW_COUNT=1', 'SCALE=1\n' in topo.read_text() and 'REST_GW_COUNT=1\n' in topo.read_text(), topo.read_text())
        r = run([CORE / 'scripts/monitor.sh', 'status', '-e', envfile], env)
        check('C: monitor.sh status agrees (11 processes, none dead)', r.returncode == 0 and len(ok_lines(r.stdout)) == 11 and '[DEAD]' not in r.stdout, r.stdout[-400:])
        stop('C')
    finally:
        if started:
            run(shutdown, env)
        OUT.mkdir(parents=True, exist_ok=True)
        failed = [n for n, ok, _ in RESULTS if not ok]
        summary = [f'query-scaling lifecycle e2e: {len(RESULTS) - len(failed)}/{len(RESULTS)} passed', '']
        summary += [('PASS ' if ok else 'FAIL ') + n + (f'  -> {d}' if d and not ok else '') for n, ok, d in RESULTS]
        (OUT / 'summary.txt').write_text('\n'.join(summary) + '\n')
        (OUT / 'outputs.txt').write_text('\n'.join(f'===== {label} (exit {r.returncode})\n{r.stdout}\n--- stderr\n{r.stderr}' for label, r in outputs))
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
