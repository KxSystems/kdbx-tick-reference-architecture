#!/usr/bin/env python3
"""Run one CI suite: the harness invocations of one component (or of the composition set, or the
oracle), one after another, and collect their results where the job's artifacts are taken from.

Usage: python3 tests/ci/run_suite.py <suite>        (from the repository root)
       python3 tests/ci/run_suite.py --list          the suites and what each runs

Every run is an existing harness wrapper, called exactly as a developer calls it (CONTRIBUTING.md,
"Testing"); this script adds no checks of its own. The runs of a suite are serial because two
harnesses on one host must not overlap, and a failed run does not stop the ones after it, so the
job reports everything it can.

Results, under $CI_RESULTS (default ci-results/):
    <suite>/<run>/          what the harness writes: summary.txt, e2e.out, startup.out, proclogs/
    <suite>/<run>.log       the harness's console output
    junit-<suite>.xml       one <testsuite> per run: a case per PASS/FAIL line of each summary.txt
                            plus a case for the run's exit status. Rewritten after every run, so
                            a job that is cut short still leaves the runs it finished.
Exit status: 0 when every run exited 0, 1 otherwise, 2 for an unknown suite.

Time: each run has a budget (1500 s unless the suite table says otherwise) and the suite as a
whole has one, $CI_SUITE_BUDGET seconds (default 2700), kept below the CI job's timeout. A run
gets the smaller of its own budget and what is left of the suite's; a run for which nothing is
left is not started and is reported as failed.

GPU, docker and the Linux-host drivers are deliberately absent: components/gpu needs kx.cuvs and
an NVIDIA GPU, components/deploy needs a docker daemon or a cluster, and tests/live observes a
real UTC midnight on a long-running stack. None of them fits a shared runner.
"""
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path
from xml.sax.saxutils import escape, quoteattr

ROOT = Path(__file__).resolve().parents[2]
OUT = Path(os.environ.get('CI_RESULTS', str(ROOT / 'ci-results')))
RUN_BUDGET = 1500                                             # seconds, one harness run
SUITE_BUDGET = int(os.environ.get('CI_SUITE_BUDGET') or 2700)   # seconds, all runs of a suite
NOT_RUN = 'not run'                                           # the status of a run that was never started

QS = 'components/query-scaling/tests'
# A run: (name, harness path, arguments, extras). Extras:
#   out      the environment variable through which the harness takes its results directory
#            (default E2E_OUT);
#   collect  directories the harness writes to regardless (copied into the run's directory);
#   timeout  seconds before the run is abandoned (default RUN_BUDGET).
SUITES = {
    'core': [
        ('core', 'core/tests/run_e2e.py', [], {}),
        ('subscriber', 'core/tests/run_sub_e2e.py', [], {'out': 'E2E_OUT_BASE'}),
    ],
    'intraday-writedown': [
        ('intraday-writedown', 'components/intraday-writedown/tests/run_e2e.py', [], {}),
    ],
    'query-scaling': [
        ('query-scaling', f'{QS}/run_e2e.py', [], {}),
        ('routing', f'{QS}/run_routing_e2e.py', [],
         {'collect': [f'{QS}/e2e-results/routing-core', f'{QS}/e2e-results/routing-scaled']}),
        ('lifecycle', f'{QS}/run_lifecycle_e2e.py', [], {}),
    ],
    'query-api': [
        ('query-api', 'components/query-api/tests/run_e2e.py', [], {}),
    ],
    'batch-ingest': [
        ('batch-ingest', 'components/batch-ingest/tests/run_e2e.py', [], {}),
    ],
    # Compositions of the components above: no kx.ai, no Python environment.
    'composition': [
        ('intraday-writedown+query-scaling', f'{QS}/run_composition_e2e.py', [], {}),
        ('query-api+query-scaling', 'components/query-api/tests/run_e2e.py', ['--scaled'], {}),
    ],
    # From here on: kx.ai and the Python environment that tests/ci/setup.sh prepares under CI_SETUP="python mcp".
    'dual-mode': [
        ('dual-mode', 'components/dual-mode/tests/run_e2e.py', [], {}),
        ('dual-mode-strict', 'components/dual-mode/tests/run_e2e.py', ['--strict'], {}),
    ],
    'doc-ingest': [
        ('doc-ingest', 'components/doc-ingest/tests/run_e2e.py', [], {}),
    ],
    'mcp': [
        ('mcp', 'components/mcp/tests/run_e2e.py', [], {}),
    ],
    'composition-ai': [
        ('dual-mode+query-scaling', 'components/dual-mode/tests/run_e2e.py', ['--scaled'], {}),
        ('doc-ingest+query-scaling', 'components/doc-ingest/tests/run_e2e.py', ['--scaled'], {}),
        ('mcp+dual-mode', 'components/mcp/tests/run_e2e.py', ['--with-dual-mode'], {}),
    ],
    # The fully composed stack against the dual-mode reference's recorded baselines.
    'oracle': [
        ('oracle', 'tests/oracle/run_oracle.py', ['--with-mcp'], {'out': 'ORACLE_OUT', 'timeout': 2400}),
    ],
}


def say(msg):
    print(f'ci: {msg}', flush=True)


def run_one(suite, name, script, args, extra, budget):
    """Run one harness for at most `budget` seconds; returns (exit status, seconds, results directory)."""
    rdir = OUT / suite / name
    shutil.rmtree(rdir, ignore_errors=True)
    rdir.mkdir(parents=True)
    env = dict(os.environ)
    env[extra.get('out', 'E2E_OUT')] = str(rdir)
    cmd = [sys.executable, str(ROOT / script), *args]
    say(f'=== {suite} / {name}: python3 {script} {" ".join(args)}'.rstrip())
    t0 = time.time()
    logpath = OUT / suite / f'{name}.log'
    with open(logpath, 'w') as logf:
        # Its own session, so a run that outlives its budget is stopped as a group: the harness
        # and the children still attached to it, nothing else. A stack it leaves behind is
        # stopped by tests/ci/cleanup.sh through that stack's own env file.
        p = subprocess.Popen(cmd, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, errors='replace', start_new_session=True)
        deadline = t0 + budget
        timer = signal.signal(signal.SIGALRM, lambda *_: os.killpg(p.pid, signal.SIGKILL))
        signal.alarm(max(1, int(deadline - time.time())))
        try:
            for line in p.stdout:
                sys.stdout.write(line)
                sys.stdout.flush()
                logf.write(line)
            rc = p.wait()
        finally:
            signal.alarm(0)
            signal.signal(signal.SIGALRM, timer)
    secs = time.time() - t0
    if rc < 0:
        say(f'{name}: stopped after {secs:.0f} s (budget {budget:.0f} s)')
    for src in extra.get('collect', []):
        if (ROOT / src).is_dir():
            shutil.copytree(ROOT / src, rdir / Path(src).name, dirs_exist_ok=True)
    say(f'=== {suite} / {name}: exit {rc} in {secs:.0f} s')
    return rc, secs, rdir


def cases_of(rdir):
    """(name, ok, detail) for every PASS/FAIL line of every summary.txt under a results directory."""
    out = []
    for summary in sorted(rdir.rglob('summary.txt')):
        if 'proclogs' in summary.parts:
            continue
        prefix = '' if summary.parent == rdir else str(summary.parent.relative_to(rdir)) + ': '
        for line in summary.read_text(errors='replace').splitlines():
            if line.startswith(('PASS ', 'FAIL ')):
                name, _, detail = line[5:].partition('  -> ')
                out.append((prefix + name, line.startswith('PASS '), detail))
    return out


def clean(s):
    """Drop the characters XML 1.0 cannot carry (a process log line may hold any byte)."""
    return re.sub(r'[^\x09\x0a\x0d\x20-퟿-�]', '?', s)


def log_of(suite, name):
    """The console log of a run, relative to the directory the results directory is in when it can be."""
    path = OUT / suite / f'{name}.log'
    try:
        return path.relative_to(OUT.parent)
    except ValueError:
        return path


def write_junit(suite, runs):
    """runs: [(name, rc, secs, rdir)]"""
    body = []
    for name, rc, secs, rdir in runs:
        cases = cases_of(rdir)
        if rc == NOT_RUN:
            cases.append((f'{name} exits 0', False, f'not run: the suite budget of {SUITE_BUDGET} s was used up by the runs before it'))
        else:
            cases.append((f'{name} exits 0', rc == 0, f'exit status {rc}; see {log_of(suite, name)}'))
        fails = sum(1 for _, ok, _ in cases if not ok)
        body.append(f'  <testsuite name={quoteattr(suite + "/" + name)} tests="{len(cases)}" failures="{fails}" '
                    f'errors="0" time="{secs:.1f}">')
        for cname, ok, detail in cases:
            head = f'    <testcase classname={quoteattr(suite + "." + name)} name={quoteattr(clean(cname))}'
            if ok:
                body.append(head + '/>')
            else:
                body.append(head + f'><failure message={quoteattr(clean(detail[:200]))}>{escape(clean(detail))}</failure></testcase>')
        body.append('  </testsuite>')
    path = OUT / f'junit-{suite}.xml'
    part = path.with_suffix('.xml.part')              # replaced in one step: a kill never leaves half a report
    part.write_text('<?xml version="1.0" encoding="UTF-8"?>\n<testsuites>\n' + '\n'.join(body) + '\n</testsuites>\n')
    os.replace(part, path)
    return path


def main():
    if len(sys.argv) != 2 or sys.argv[1] in ('-h', '--help'):
        sys.exit(__doc__)
    if sys.argv[1] == '--list':
        for suite, runs in SUITES.items():
            print(suite)
            for name, script, args, _ in runs:
                print(f'    {name:<34} python3 {script} {" ".join(args)}'.rstrip())
        return
    suite = sys.argv[1]
    if suite not in SUITES:
        print(f'unknown suite {suite!r}; one of: {", ".join(SUITES)}', file=sys.stderr)
        sys.exit(2)
    OUT.mkdir(parents=True, exist_ok=True)
    runs = []
    end = time.time() + SUITE_BUDGET
    junit = write_junit(suite, runs)
    for name, script, args, extra in SUITES[suite]:
        left = end - time.time()
        if left < 1:
            say(f'=== {suite} / {name}: not run, the suite budget of {SUITE_BUDGET} s is used up')
            (OUT / suite / name).mkdir(parents=True, exist_ok=True)
            runs.append((name, NOT_RUN, 0.0, OUT / suite / name))
        else:
            rc, secs, rdir = run_one(suite, name, script, args, extra, min(extra.get('timeout', RUN_BUDGET), left))
            runs.append((name, rc, secs, rdir))
        junit = write_junit(suite, runs)
    say(f'--- {suite} ---')
    for name, rc, secs, rdir in runs:
        cases = cases_of(rdir)
        passed = sum(1 for _, ok, _ in cases if ok)
        say(f'{"ok  " if rc == 0 else "FAIL"} {name:<34} {passed}/{len(cases)} checks, exit {rc}, {secs:.0f} s')
    say(f'JUnit: {junit}')
    sys.exit(0 if all(rc == 0 for _, rc, _, _ in runs) else 1)


if __name__ == '__main__':
    main()
