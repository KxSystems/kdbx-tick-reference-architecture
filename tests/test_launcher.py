"""Launcher contract: core/scripts/lib/launch.sh and the lifecycle scripts, without starting q.

Covers the fixes of reports/2026-11-04-fix-launcher.md:
  * B5   a fresh start sizes itself from -m (or the default), never from the previous run's
         .topology; the record is read only by the scripts that act on a running stack
  * B7   -c deploy and -c _template (any _*) are refused with a clear message
  * B9   a `requires` cycle (a -> b -> a, or self) is reported with its path instead of hanging
  * B10  -m must be a positive integer; a bad -m is refused before anything starts
  * B11  a relative -e path is resolved against the caller's directory, in every script
  * B12  startup.sh refuses (exit 1, nothing launched) when the stack is already running or a
         stack port is held by another process
  * minor: options in any position (restart.sh -e E RDB, scale.sh -e E status), `-c all,<name>`,
         shutdown.sh never creates directories

Runs under /bin/bash (3.2 on macOS) when it exists, else bash. The library is exercised in a
throwaway RA_HOME tree (a symlink to the real core, copies of the sample env, throwaway
component manifests); processes are faked with pgrep/ps/q shims on PATH as tests/test_lifecycle.py
does, so no q is ever started and no real process is ever killed.
"""
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import textwrap
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
BASH = '/bin/bash' if Path('/bin/bash').exists() else 'bash'
LIB = ROOT / 'core/scripts/lib/launch.sh'
PORTS = {'TICK_PORT': 31110, 'RDB_PORT': 31111, 'HDB_PORT': 31112, 'GW_PORT': 31113, 'FH_PORT': 31114,
         'RTE_PORT': 31116, 'QR_PORT': 31118, 'REST_PORT': 31119, 'PARALLEL_PORT_RANGE_START': 31140}


def clean_env(**extra):
    env = dict(os.environ)
    for k in list(env):
        if k.startswith('RA_') or k in ('PROCESS_LOG_DIR', 'HDB_DIR', 'TPLOG_DIR', 'SCHEMA_DIR', 'CATALOG_FILE'):
            env.pop(k)
    env['RA_SKIP_MODULE_CHECK'] = '1'      # gpu declares kx.cuvs/kx.gpu; no module is needed to resolve names
    env.update(extra)
    return env


def sh(cmd, env=None, cwd=ROOT, timeout=120):
    return subprocess.run(cmd, cwd=str(cwd), env=env or clean_env(), stdin=subprocess.DEVNULL, text=True,
                          errors='replace', capture_output=True, timeout=timeout)


def write_env(folder, **overrides):
    """An env file on fixed test ports with every directory under `folder`."""
    lines = [f'export {k}={v}' for k, v in PORTS.items()]
    lines += [f'export PROCESS_LOG_DIR={folder}/proclogs', f'export TPLOG_DIR={folder}/tplogs',
              f'export HDB_DIR={folder}/hdb', f'export IDB_DIR={folder}/idb']
    lines += [f'export {k}={v}' for k, v in overrides.items()]
    f = Path(folder) / 'test.env'
    f.write_text('\n'.join(lines) + '\n')
    return f


def fake_bin(folder, procs):
    """pgrep/ps/q shims: `procs` is a list of (pid, command line) the launcher should 'see'."""
    b = Path(folder) / 'bin'
    b.mkdir(exist_ok=True)
    (b / 'pgrep').write_text('#!/bin/sh\n' + ''.join(f'echo {pid}\n' for pid, _ in procs) + 'exit 0\n')
    cases = ''.join(f'  {pid}) echo "{cmd}" ;;\n' for pid, cmd in procs)
    (b / 'ps').write_text(textwrap.dedent('''\
        #!/bin/sh
        # ps -o comm= -p PID  |  ps -o args= -p PID
        fmt=""; pid=""
        while [ $# -gt 0 ]; do
          case "$1" in -o) fmt=$2; shift 2 ;; -p) pid=$2; shift 2 ;; *) shift ;; esac
        done
        case "$fmt" in comm=) echo q; exit 0 ;; esac
        case "$pid" in
        ''') + cases + '  *) exit 1 ;;\nesac\n')
    (b / 'q').write_text('#!/bin/sh\necho "q $*" >> "${FAKE_Q_LOG:-/dev/null}"\nexit 0\n')
    for n in ('pgrep', 'ps', 'q'):
        (b / n).chmod(0o755)
    return b


def lib_call(ra_home, script, env=None):
    """Source the library in a throwaway RA_HOME and run `script` (bash) after ra_init."""
    e = clean_env(RA_HOME=str(ra_home), RA_CORE=str(Path(ra_home) / 'core'))
    e.update(env or {})
    return sh([BASH, '-c', f'. "$RA_CORE/scripts/lib/launch.sh"; ra_init; {script}'], env=e)


class LauncherLib(unittest.TestCase):
    """The library in a throwaway RA_HOME: resolution rules, validation, topology."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='launcher-lib-')).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / 'home'
        (self.home / 'components').mkdir(parents=True)
        (self.home / 'samples/env').mkdir(parents=True)
        (self.home / 'core').symlink_to(ROOT / 'core')
        shutil.copy(ROOT / 'samples/env/core.env', self.home / 'samples/env/core.env')
        for c in ('deploy', '_template', 'query-scaling'):
            (self.home / 'components' / c).symlink_to(ROOT / 'components' / c)

    def component(self, name, requires=()):
        d = self.home / 'components' / name
        d.mkdir()
        req = '`symbol$()' if not requires else ('enlist `' + requires[0] if len(requires) == 1 else '`' + '`'.join(requires))
        (d / 'component.q').write_text(f'.comp.name:`{name};\n.comp.requires:{req};\n.comp.processes:`symbol$();\n'
                                       '.comp.version:"0.1.0";\n.comp.core:"1.0.0";\n.comp.modules:`symbol$();\n')

    def test_requires_cycle_is_reported_with_its_path(self):          # B9
        self.component('a', ('b',))
        self.component('b', ('c',))
        self.component('c', ('a',))
        r = lib_call(self.home, 'ra_resolve_components a; echo "RESOLVED=$RA_COMPONENTS"')
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn('requires cycle: a -> b -> c -> a', r.stderr)
        self.assertNotIn('RESOLVED=', r.stdout)

    def test_self_requires_is_a_cycle(self):                             # B9
        self.component('selfy', ('selfy',))
        r = lib_call(self.home, 'ra_resolve_components selfy')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('requires cycle: selfy -> selfy', r.stderr)

    def test_diamond_dependencies_are_not_a_cycle(self):                 # B9 (no false positive)
        self.component('base')
        self.component('left', ('base',))
        self.component('right', ('base',))
        self.component('top', ('left', 'right'))
        r = lib_call(self.home, 'ra_resolve_components top; echo "RESOLVED=$RA_COMPONENTS"')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('RESOLVED=base left right top', r.stdout)

    def test_deploy_and_templates_are_not_attachable(self):              # B7
        r = lib_call(self.home, 'ra_resolve_components deploy')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('deploy is not attachable', r.stderr)
        self.assertIn('components/deploy/README.md', r.stderr)
        r = lib_call(self.home, 'ra_resolve_components _template')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('_template is not attachable', r.stderr)
        # also when pulled in through requires, and when _* is any other template name
        self.component('needs-deploy', ('deploy',))
        r = lib_call(self.home, 'ra_resolve_components needs-deploy')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('deploy is not attachable', r.stderr)
        (self.home / 'components/_mine').mkdir()
        shutil.copy(ROOT / 'components/_template/component.q', self.home / 'components/_mine/component.q')
        r = lib_call(self.home, 'ra_resolve_components _mine')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('_mine is not attachable', r.stderr)

    def test_all_skips_them_and_mixes_with_names(self):                  # minor: -c all,<name>
        self.component('extra')
        r = lib_call(self.home, 'ra_resolve_components all,extra; echo "RESOLVED=$RA_COMPONENTS"')
        self.assertEqual(r.returncode, 0, r.stderr)
        resolved = r.stdout.split('RESOLVED=')[1].split()
        self.assertEqual(sorted(resolved), ['extra', 'query-scaling'])
        self.assertEqual(len(resolved), len(set(resolved)), 'a name in both all and the list must appear once')
        r = lib_call(self.home, 'ra_resolve_components extra,all,query-scaling; echo "RESOLVED=$RA_COMPONENTS"')
        self.assertEqual(sorted(r.stdout.split('RESOLVED=')[1].split()), ['extra', 'query-scaling'])
        r = lib_call(self.home, 'ra_resolve_components all,nope')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('Unknown component: nope', r.stderr)

    def test_scale_validation(self):                                     # B10
        for bad in ('0', 'abc', '01', '-1', '2x', ''):
            with self.subTest(m=bad):
                r = lib_call(self.home, f'ra_validate_scale "{bad}" && echo ACCEPTED')
                self.assertNotEqual(r.returncode, 0)
                self.assertIn(f"Invalid -m '{bad}'", r.stderr)
                self.assertNotIn('ACCEPTED', r.stdout)
        for ok in ('1', '2', '10'):
            with self.subTest(m=ok):
                r = lib_call(self.home, f'ra_validate_scale "{ok}" && echo ACCEPTED')
                self.assertIn('ACCEPTED', r.stdout)

    def test_relative_env_path_is_resolved_against_the_callers_cwd(self):   # B11
        elsewhere = self.tmp / 'elsewhere'
        elsewhere.mkdir()
        (elsewhere / 'rel.env').write_text('export TICK_PORT=31999\n')
        e = clean_env(RA_HOME=str(self.home), RA_CORE=str(self.home / 'core'))
        r = sh([BASH, '-c', '. "$RA_CORE/scripts/lib/launch.sh"; ra_init; ra_env_compose rel.env; echo "TICK=$TICK_PORT ENV=$RA_ENV_FILE PWD=$PWD"'],
               env=e, cwd=elsewhere)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('TICK=31999', r.stdout)
        self.assertIn(f'ENV={elsewhere}/rel.env', r.stdout)
        self.assertIn(f'PWD={self.home}', r.stdout, 'ra_init still works from RA_HOME')
        r = sh([BASH, '-c', '. "$RA_CORE/scripts/lib/launch.sh"; ra_init; ra_env_compose missing.env'], env=e, cwd=elsewhere)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn(f'looked for {elsewhere}/missing.env', r.stderr)

    def test_topology_record_roundtrip(self):                            # B5 plumbing
        log = self.tmp / 'proclogs'
        log.mkdir()
        e = {'PROCESS_LOG_DIR': str(log)}
        # startup side: the record carries the component's own count line
        r = lib_call(self.home, 'RA_COMPONENTS="query-scaling"; RA_SCALE=3; REST_GW_COUNT=2; ra_source_hooks; ra_record_topology; cat "$(ra_topology_file)"', e)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('SCALE=3\n', r.stdout)
        self.assertIn('REST_GW_COUNT=2\n', r.stdout)
        # running-stack side: the record comes back as RA_SCALE and RA_TOPO_<KEY>
        (log / '.topology').write_text('COMPONENTS=query-scaling\nSCALE=4\nSECONDARIES=2\nENV_FILE=\nREST_GW_COUNT=3\nbad key=1\n')
        r = lib_call(self.home, 'ra_read_topology; ra_source_hooks; echo "S=$RA_SCALE F=$S_FLAG R=$RA_TOPO_REST_GW_COUNT W=$(comp_query_scaling_i_workers) A=$(comp_query_scaling_i_rest_count)"', e)
        self.assertIn('S=4 F=2 R=3 W=4 A=3', r.stdout)
        # a fresh start never reads it: the hooks follow RA_SCALE and the env only
        r = lib_call(self.home, 'RA_COMPONENTS="query-scaling"; RA_SCALE=1; REST_GW_COUNT=1; ra_source_hooks; echo "W=$(comp_query_scaling_i_workers) A=$(comp_query_scaling_i_rest_count)"', e)
        self.assertIn('W=1 A=1', r.stdout)


class StartupScript(unittest.TestCase):
    """startup.sh up to the point where it would launch: -n (dry run) or a refusal."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='launcher-startup-')).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.envfile = write_env(self.tmp)
        self.start = ROOT / 'core/scripts/startup.sh'

    def test_bad_scale_is_refused_before_anything_starts(self):          # B10
        for bad in ('0', 'abc', '01'):
            with self.subTest(m=bad):
                r = sh([self.start, '-e', self.envfile, '-c', 'query-scaling', '-m', bad])
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn(f"Invalid -m '{bad}'", r.stderr)
                self.assertNotIn('Starting', r.stdout)
                self.assertFalse((self.tmp / 'proclogs').exists(), 'nothing may be created')

    def test_explicit_scale_wins_over_the_previous_runs_record(self):    # B5
        log = self.tmp / 'proclogs'
        log.mkdir()
        (log / '.topology').write_text('COMPONENTS=query-scaling\nSCALE=2\nSECONDARIES=0\nENV_FILE=\nREST_GW_COUNT=2\n')
        r = sh([self.start, '-n', '-e', self.envfile, '-c', 'query-scaling', '-m', '3'])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('Scale (-m):       [3]', r.stdout)
        self.assertIn('[3 worker triplet(s), 1 REST adapter(s)', r.stdout)
        would = r.stdout.split('Would start:')[1].split(']')[0]
        self.assertIn('RDB_2', would)
        self.assertIn('REST_GW_0', would)
        self.assertNotIn('REST_GW_1', would)
        self.assertNotIn('RDB_3', would)

    def test_default_scale_ignores_the_previous_runs_record(self):       # B5 (after scale.sh up / rest-up)
        log = self.tmp / 'proclogs'
        log.mkdir()
        (log / '.topology').write_text('COMPONENTS=query-scaling\nSCALE=2\nSECONDARIES=0\nENV_FILE=\nREST_GW_COUNT=2\n')
        r = sh([self.start, '-n', '-e', self.envfile, '-c', 'query-scaling'])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('Scale (-m):       [1] (default', r.stdout)
        self.assertIn('[1 worker triplet(s), 1 REST adapter(s)', r.stdout)
        would = r.stdout.split('Would start:')[1].split(']')[0]
        self.assertNotIn('RDB_1', would)
        self.assertNotIn('REST_GW_1', would)
        # the env file is the source for the adapter count on a fresh start
        envfile = write_env(self.tmp, REST_GW_COUNT=2)
        r = sh([self.start, '-n', '-e', envfile, '-c', 'query-scaling', '-m', '2'])
        self.assertIn('[2 worker triplet(s), 2 REST adapter(s)', r.stdout)

    def test_scale_without_a_scaling_component_warns(self):              # B10 (decision: warn)
        r = sh([self.start, '-n', '-e', self.envfile, '-m', '2'])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('WARN: -m 2 has no effect', r.stderr)
        r = sh([self.start, '-n', '-e', self.envfile, '-c', 'query-scaling', '-m', '2'])
        self.assertNotIn('WARN: -m', r.stderr)

    def test_deploy_and_template_refused_by_the_script(self):            # B7
        for c in ('deploy', '_template', 'query-scaling,deploy'):
            with self.subTest(c=c):
                r = sh([self.start, '-n', '-e', self.envfile, '-c', c])
                self.assertEqual(r.returncode, 1)
                self.assertIn('not attachable', r.stderr)
                self.assertNotIn('Starting', r.stdout)

    def test_all_mixed_with_a_name(self):                                # minor
        r = sh([self.start, '-n', '-e', self.envfile, '-c', 'all,mcp'])
        self.assertEqual(r.returncode, 0, r.stderr)
        head = r.stdout.splitlines()[0]
        self.assertIn('mcp', head)
        self.assertIn('query-scaling', head)
        self.assertNotIn('deploy', head)
        self.assertNotIn('_template', head)
        self.assertEqual(head.count(' mcp'), 1)

    def test_relative_env_from_another_directory(self):                 # B11
        elsewhere = self.tmp / 'elsewhere'
        elsewhere.mkdir()
        shutil.copy(self.envfile, elsewhere / 'rel.env')
        r = sh([self.start, '-n', '-e', 'rel.env'], cwd=elsewhere)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f'Config:           [{elsewhere}/rel.env]', r.stdout)

    def test_unknown_or_extra_arguments_are_refused(self):
        r = sh([self.start, '-n', '-e', self.envfile, 'RDB'])
        self.assertEqual(r.returncode, 1)
        self.assertIn('Unexpected argument', r.stderr)

    def test_already_running_stack_is_refused(self):                    # B12
        bin_ = fake_bin(self.tmp, [(91001, f'q {ROOT}/core/src/tick.q -p {PORTS["TICK_PORT"]} -procName TP'),
                                   (91002, f'q {ROOT}/core/src/gw.q -p {PORTS["GW_PORT"]} -procName GW'),
                                   (91003, f'q {ROOT}/core/src/gw.q -p 39999 -procName GW')])     # another stack: other port
        qlog = self.tmp / 'q.log'
        env = clean_env(PATH=f'{bin_}:{os.environ["PATH"]}', FAKE_Q_LOG=str(qlog))
        r = sh([self.start, '-e', self.envfile, '-c', 'query-scaling', '-m', '2'], env=env)   # no -n: it must refuse by itself
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn('already running', r.stderr)
        self.assertRegex(r.stderr, r'\[UP\]\s+TP\s+port ' + str(PORTS['TICK_PORT']))
        self.assertRegex(r.stderr, r'\[UP\]\s+GW\s+port ' + str(PORTS['GW_PORT']))
        self.assertNotIn('39999', r.stderr, 'a process of another stack (other port) is not this stack')
        self.assertIn('shutdown.sh -e', r.stderr)
        self.assertIn('monitor.sh -e', r.stderr)
        self.assertFalse(qlog.exists(), 'nothing may be launched')
        self.assertFalse((self.tmp / 'proclogs').exists(), 'the record of the running stack must not be overwritten')

    def test_port_held_by_another_process_is_refused(self):              # B12 (foreign holder)
        s = socket.socket()
        s.bind(('127.0.0.1', PORTS['HDB_PORT']))
        s.listen(1)
        self.addCleanup(s.close)
        qlog = self.tmp / 'q.log'
        r = sh([self.start, '-e', self.envfile], env=clean_env(FAKE_Q_LOG=str(qlog)))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stderr, r'\[BUSY\]\s+HDB\s+port ' + str(PORTS['HDB_PORT']))
        self.assertIn('already in use', r.stderr)
        self.assertFalse(qlog.exists())


class OtherScripts(unittest.TestCase):
    """restart.sh, shutdown.sh, monitor.sh and scale.sh: option order, -e resolution, no side effects."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='launcher-scripts-')).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.envfile = write_env(self.tmp)
        self.scripts = ROOT / 'core/scripts'
        self.scale = ROOT / 'components/query-scaling/scripts/scale.sh'

    def restart_env(self):
        shutil.rmtree(self.tmp / 'proclogs', ignore_errors=True)
        (self.tmp / 'proclogs').mkdir()
        for f in ('killed', 'q.log'):
            (self.tmp / f).unlink(missing_ok=True)
        bin_ = fake_bin(self.tmp, [(91001, f'q {ROOT}/core/src/rdb.q -p {PORTS["RDB_PORT"]} -procName RDB'),
                                   (91002, f'q {ROOT}/core/src/rdb.q -p 39999 -procName RDB')])
        killlog = self.tmp / 'killed'
        bashenv = self.tmp / 'bashenv'
        bashenv.write_text('kill() { printf "%s\\n" "$*" >> "$KILL_LOG"; }\n')
        qlog = self.tmp / 'q.log'
        return killlog, qlog, clean_env(PATH=f'{bin_}:{os.environ["PATH"]}', BASH_ENV=str(bashenv),
                                        KILL_LOG=str(killlog), FAKE_Q_LOG=str(qlog))

    def test_restart_accepts_options_in_any_position(self):             # minor: restart.sh -e E RDB
        for argv in (['-e', str(self.envfile), 'RDB'], ['RDB', '-e', str(self.envfile)], ['-s', '0', 'RDB', '-e', str(self.envfile)]):
            with self.subTest(argv=argv):
                killlog, qlog, env = self.restart_env()
                r = sh([BASH, str(self.scripts / 'restart.sh'), *argv], env=env)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn('Restarting [RDB]', r.stdout)
                self.assertNotIn('Unknown procName', r.stderr)
                self.assertEqual(killlog.read_text().splitlines(), ['-9 91001'], 'only this stack\'s RDB')
                for _ in range(50):              # the launch is backgrounded: give the shim a moment
                    if qlog.exists():
                        break
                    time.sleep(0.1)
                self.assertIn('-procName RDB', qlog.read_text())
        r = sh([BASH, str(self.scripts / 'restart.sh'), '-e', str(self.envfile)])
        self.assertEqual(r.returncode, 1)
        self.assertIn('Usage', r.stderr)
        r = sh([BASH, str(self.scripts / 'restart.sh'), 'RDB', 'HDB', '-e', str(self.envfile)])
        self.assertEqual(r.returncode, 1)
        self.assertIn('Only one process name', r.stderr)

    def test_scripts_reached_through_a_symlinked_checkout_find_their_processes(self):
        """macOS /tmp -> /private/tmp: processes show the resolved path, so RA_HOME must be physical."""
        link = self.tmp / 'link-to-checkout'
        link.symlink_to(ROOT)
        for name, argv in (('restart.sh', ['RDB']), ('shutdown.sh', [])):
            with self.subTest(script=name):
                killlog, qlog, env = self.restart_env()
                r = sh([BASH, str(link / 'core/scripts' / name), *argv, '-e', str(self.envfile)], env=env, cwd=link)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                killed = killlog.read_text().split() if killlog.exists() else []
                self.assertIn('91001', killed, 'the process whose command line shows the physical path must be found')
                self.assertNotIn('91002', killed if name == 'restart.sh' else [], 'other port: another stack')
        r = lib_call(link, 'echo "HOME=$RA_HOME CORE=$RA_CORE"', env={'RA_HOME': str(link), 'RA_CORE': str(link / 'core')})
        self.assertIn(f'HOME={ROOT} CORE={ROOT}/core', r.stdout, r.stderr)

    def test_relative_env_in_every_script(self):                         # B11
        elsewhere = self.tmp / 'elsewhere'
        elsewhere.mkdir()
        shutil.copy(self.envfile, elsewhere / 'rel.env')
        r = sh([self.scripts / 'shutdown.sh', '-e', 'rel.env'], cwd=elsewhere)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn('Config file not found', r.stderr)
        self.assertIn('(none running)', r.stdout)
        r = sh([self.scripts / 'monitor.sh', 'status', '-e', 'rel.env'], cwd=elsewhere)
        self.assertNotIn('Config file not found', r.stderr)
        self.assertIn('No topology record', r.stderr)
        r = sh([self.scripts / 'restart.sh', 'RDB', '-e', 'rel.env'], cwd=elsewhere)
        self.assertNotIn('Config file not found', r.stderr)
        r = sh([self.scale, 'status', '-e', 'rel.env'], cwd=elsewhere)
        self.assertNotIn('Config file not found', r.stderr)
        self.assertIn('No topology record', r.stderr)

    def test_shutdown_never_creates_directories(self):                  # minor
        r = sh([self.scripts / 'shutdown.sh', '-e', self.envfile])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse((self.tmp / 'proclogs').exists())
        self.assertNotIn('Watchdog paused', r.stdout)
        app = ROOT / 'app/proclogs'
        if not app.exists():
            r = sh([self.scripts / 'shutdown.sh'])
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertFalse(app.exists(), 'shutdown.sh with no -e must not create app/proclogs in the checkout')
        # with the directory present the pause flag is still written
        (self.tmp / 'proclogs').mkdir()
        r = sh([self.scripts / 'shutdown.sh', '-e', self.envfile])
        self.assertIn('Watchdog paused', r.stdout)
        self.assertTrue((self.tmp / 'proclogs/.monitor-paused').exists())

    def test_scale_accepts_options_in_any_position(self):               # minor
        (self.tmp / 'proclogs').mkdir()
        (self.tmp / 'proclogs/.topology').write_text(f'COMPONENTS=query-scaling\nSCALE=2\nSECONDARIES=0\nENV_FILE={self.envfile}\nREST_GW_COUNT=1\n')
        bin_ = fake_bin(self.tmp, [])          # nothing running
        env = clean_env(PATH=f'{bin_}:{os.environ["PATH"]}')
        for argv in (['status', '-e', str(self.envfile)], ['-e', str(self.envfile), 'status']):
            with self.subTest(argv=argv):
                r = sh([BASH, str(self.scale), *argv], env=env)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn('Worker triplets: 0', r.stdout)
        r = sh([BASH, str(self.scale), '-e', str(self.envfile)], env=env)
        self.assertEqual(r.returncode, 1)
        r = sh([BASH, str(self.scale), 'up', '2', '3', '-e', str(self.envfile)], env=env)
        self.assertEqual(r.returncode, 1)
        self.assertIn('Unexpected argument', r.stderr)

    def test_monitor_follows_the_record_of_the_running_stack(self):     # B5 consumers agree
        (self.tmp / 'proclogs').mkdir()
        (self.tmp / 'proclogs/.topology').write_text(f'COMPONENTS=query-scaling\nSCALE=3\nSECONDARIES=0\nENV_FILE={self.envfile}\nREST_GW_COUNT=2\n')
        bin_ = fake_bin(self.tmp, [])
        r = sh([BASH, str(self.scripts / 'monitor.sh'), 'status', '-e', str(self.envfile)], env=clean_env(PATH=f'{bin_}:{os.environ["PATH"]}'))
        self.assertEqual(r.returncode, 1)
        dead = [ln.split()[-1] for ln in r.stdout.splitlines() if '[DEAD]' in ln]
        self.assertEqual(dead, 'TP RDB HDB FH RTE GW QR RDB_0 HDB_0 QP_0 RDB_1 HDB_1 QP_1 RDB_2 HDB_2 QP_2 REST_GW_0 REST_GW_1'.split())


    def test_mcp_sh_requires_an_action(self):
        """mcp.sh with no action, or an unknown one, prints the usage and exits 1: it never defaults to
        start (nothing is launched, no log dir or pid file is created)."""
        mcp = ROOT / 'components/mcp/scripts/mcp.sh'
        logs = self.tmp / 'mcp-proclogs'
        for args in ([], ['bogus'], ['-e', str(self.envfile)], ['starts', '-e', str(self.envfile)]):
            with self.subTest(args=args):
                r = sh([BASH, str(mcp)] + args, env=clean_env(PROCESS_LOG_DIR=str(logs)))
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn('Usage:', r.stderr)
                self.assertIn('{start|stop|restart|status}', r.stderr)
                self.assertNotIn('Started MCP', r.stdout + r.stderr)
                self.assertFalse(logs.exists(), 'a refused action must not create the log dir')


class WritedownProcessSet(unittest.TestCase):
    """Core 1.5: intraday-writedown brings the IDB and the standalone saver (WDB); the chained RDB is gone."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='launcher-wdb-')).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.envfile = write_env(self.tmp, IDB_PORT=31115, WDB_PORT=31117)
        self.scripts = ROOT / 'core/scripts'

    def would_start(self, components, *extra):
        r = sh([self.scripts / 'startup.sh', '-n', '-e', self.envfile, '-c', components, *extra])
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r.stdout.split('Would start:')[1].split('[')[1].split(']')[0].split()

    def test_the_component_processes_are_idb_and_wdb(self):
        self.assertEqual(self.would_start('intraday-writedown'), 'TP RDB HDB FH RTE GW IDB WDB'.split())

    def test_no_chained_rdb_with_query_scaling_either(self):
        names = self.would_start('intraday-writedown,query-scaling', '-m', '2')
        self.assertIn('IDB', names)
        self.assertIn('WDB', names)
        self.assertIn('RDB_1', names)
        self.assertNotIn('CHAINED_RDB', names)

    def test_monitor_expects_idb_and_wdb(self):
        (self.tmp / 'proclogs').mkdir()
        (self.tmp / 'proclogs/.topology').write_text(f'COMPONENTS=intraday-writedown\nSCALE=1\nSECONDARIES=0\nENV_FILE={self.envfile}\n')
        bin_ = fake_bin(self.tmp, [])
        r = sh([BASH, str(self.scripts / 'monitor.sh'), 'status', '-e', str(self.envfile)], env=clean_env(PATH=f'{bin_}:{os.environ["PATH"]}'))
        dead = [ln.split()[-1] for ln in r.stdout.splitlines() if '[DEAD]' in ln]
        self.assertEqual(dead, 'TP RDB HDB FH RTE GW IDB WDB'.split())

    def test_no_file_this_batch_owns_names_the_chained_rdb(self):
        for rel in ('core/src/rdb.q', 'core/src/u.q', 'core/utils/main.q', 'core/utils/part.q', 'core/scripts/lib/launch.sh',
                    'core/scripts/rotate-logs.sh', 'samples/env/core.env', 'components/intraday-writedown/src/tp-ext.q',
                    'components/intraday-writedown/src/rdb-query.q', 'components/query-scaling/src/tp-ext.q'):
            with self.subTest(file=rel):
                self.assertNotIn('CHAINED_RDB', (ROOT / rel).read_text())
        self.assertFalse((ROOT / 'components/intraday-writedown/src/rdb-chained.q').exists())


class WritedownStartOrderWithoutALog(unittest.TestCase):
    """REALTIME_PERSIST=0: there is no TP log to replay, so the WDB must be registered before any
    publisher starts. Live finding (2026-12-02): the feed handler was launched before the WDB, its
    first two messages were never staged and a day with no outage closed complete=0 reason=gap."""

    HOOKS = ROOT / 'components/intraday-writedown/scripts/hooks.sh'

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='launcher-wdb-order-')).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        (self.tmp / 'idb').mkdir()

    def hooks(self, script, **env):
        """Source the component's hooks with launch_q replaced by a recorder and run `script`."""
        pre = textwrap.dedent(f'''
            RA_HOME="{ROOT}"; IDB_DIR="{self.tmp}/idb"; PROCESS_LOG_DIR="{self.tmp}"; QUERY_TIMEOUT=30
            TICK_PORT=1; IDB_PORT=2; WDB_PORT=3; HDB_PORT=4; HDB_DIR=h; TPLOG_DIR=t; SCHEMA_DIR=s; FLUSH_INTV_MIN=1; PERSIST_FLAG=""
            ra_ensure_dirs() {{ :; }}
            # the recorder: a "WDB" that writes the saver fence after SAVER_AFTER seconds (never when unset)
            launch_q() {{
              echo "LAUNCH $1 $*"
              if [ "$1" = WDB ]; then
                sh -c 'if [ -n "$1" ]; then sleep "$1"; echo "pid=$$" > "$2/.saver"; fi; sleep "${{3:-5}}"' sh "${{SAVER_AFTER:-}}" "$IDB_DIR" "${{WDB_LIVES:-5}}" >/dev/null 2>&1 &
              fi
            }}
            . "{self.HOOKS}"
            ''')
        return sh([BASH, '-c', pre + script], env=clean_env(**env))

    def test_startup_runs_post_tp_between_the_tp_and_every_other_core_process(self):
        lines = [ln.strip() for ln in (ROOT / 'core/scripts/startup.sh').read_text().splitlines()]
        tp, hook, rdb, fh = (lines.index(x) for x in ('core_launch TP', 'for c in $RA_COMPONENTS; do ra_call "$c" post_tp; done',
                                                       'core_launch RDB', 'core_launch FH'))
        self.assertTrue(tp < hook < rdb < fh, (tp, hook, rdb, fh))

    def test_without_a_log_the_wdb_starts_at_post_tp_and_the_launcher_waits_for_its_registration(self):
        t0 = time.time()
        r = self.hooks('comp_intraday_writedown_post_tp; echo "rc=$?"; comp_intraday_writedown_start; echo DONE',
                       REALTIME_PERSIST='0', SAVER_AFTER='0.6')
        took = time.time() - t0
        out = r.stdout.splitlines()
        self.assertEqual([ln.split()[1] for ln in out if ln.startswith('LAUNCH')], ['WDB'], r.stdout + r.stderr)   # once, not again at start
        self.assertIn('rc=0', out)
        self.assertIn('WDB registered as the saver before the feed starts', r.stdout)
        self.assertLess(out.index('  Started WDB          [3]'), out.index('rc=0'))
        self.assertGreaterEqual(took, 0.6, 'the hook must not return before the saver fence carries the WDB pid')

    def test_a_stale_saver_file_of_another_pid_is_not_taken_for_the_registration(self):
        (self.tmp / 'idb/.saver').write_text('epoch=3\npid=1\n')
        r = self.hooks('comp_intraday_writedown_post_tp; echo "rc=$?"', REALTIME_PERSIST='0', WDB_START_WAIT_S='1')
        self.assertIn('rc=1', r.stdout)
        self.assertIn('did not register within 1s', r.stderr)

    def test_a_wdb_that_dies_before_registering_does_not_hold_the_start_up(self):
        t0 = time.time()
        r = self.hooks('comp_intraday_writedown_post_tp; echo "rc=$?"', REALTIME_PERSIST='0', WDB_LIVES='0.2', WDB_START_WAIT_S='20')
        self.assertIn('rc=1', r.stdout)
        self.assertIn('the WDB exited before it registered', r.stderr)
        self.assertLess(time.time() - t0, 10)

    def test_with_a_log_the_order_is_unchanged(self):
        for env in ({}, {'REALTIME_PERSIST': '1'}):
            with self.subTest(env=env):
                r = self.hooks('comp_intraday_writedown_post_tp; echo "after post_tp"; comp_intraday_writedown_start; echo DONE', **env)
                out = r.stdout.splitlines()
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertLess(out.index('after post_tp'), [i for i, ln in enumerate(out) if ln.startswith('LAUNCH WDB')][0])
                self.assertNotIn('registered as the saver', r.stdout)

    def test_the_idb_is_given_the_tickerplant_port(self):
        r = self.hooks('comp_intraday_writedown_start_one IDB')
        self.assertIn('-tpPort 1', [ln for ln in r.stdout.splitlines() if ln.startswith('LAUNCH IDB')][0])


class RotateLogsClosureGuard(unittest.TestCase):
    """rotate-logs.sh: once the HDB carries closure records ($HDB_DIR/closed$/<date>), a tplog older than
    the cutoff is deleted only when its day's record says complete=1; --force restores deletion by
    date alone; an HDB without the closed$ directory behaves as before."""

    OLD = ('2020.01.01', '2020.01.02', '2020.01.03', '2020.01.04')

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='launcher-rotate-')).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.envfile = write_env(self.tmp)
        for d in ('tplogs', 'hdb', 'proclogs'):
            (self.tmp / d).mkdir()
        self.today = time.strftime('%Y.%m.%d')
        for d in self.OLD + (self.today,):
            (self.tmp / 'tplogs' / f'tpLog{d}').write_bytes(b'x')
        (self.tmp / 'tplogs' / 'tpLog2020.01.01.bak').write_bytes(b'x')      # not a tplog name: never touched
        (self.tmp / 'tplogs' / 'other2020.01.01').write_bytes(b'x')          # another prefix: never touched

    def records(self):
        c = self.tmp / 'hdb' / 'closed$'
        c.mkdir()
        (c / '2020.01.01').write_text('date=2020.01.01\ncomplete=1\nreason=\nby=wdb\n')
        (c / '2020.01.02').write_text('date=2020.01.02\ncomplete=0\nreason=missing-log\nby=wdb\n')
        # 2020.01.03: no record at all (a day nobody closed)
        (c / '2020.01.04').write_text('date=2020.01.04\ncomplete=0\nreason=was complete=1 before the repair\n')
        (c / '.migrated').write_text('at=now\n')

    def run_rotate(self, *extra):
        return sh([BASH, str(ROOT / 'core/scripts/rotate-logs.sh'), '-e', str(self.envfile), *extra])

    def left(self):
        return sorted(p.name for p in (self.tmp / 'tplogs').iterdir())

    KEPT_ALWAYS = ['other2020.01.01', 'tpLog2020.01.01.bak']

    def test_without_the_closed_directory_the_date_alone_decides(self):
        r = self.run_rotate()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('Deleted 4 tplog file(s)', r.stdout)
        self.assertNotIn('WARN', r.stderr)
        self.assertEqual(self.left(), sorted(self.KEPT_ALWAYS + [f'tpLog{self.today}']))

    def test_with_records_only_a_complete_day_loses_its_log(self):
        self.records()
        r = self.run_rotate()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('Deleted 1 tplog file(s)', r.stdout)
        self.assertEqual(self.left(), sorted(self.KEPT_ALWAYS + [f'tpLog{d}' for d in ('2020.01.02', '2020.01.03', '2020.01.04', self.today)]))
        # the kept logs are listed with a warning: a partial day, a day never closed, and a record
        # whose text merely contains "complete=1" (the line must BE complete=1)
        self.assertIn('WARN: kept 3 tplog file(s)', r.stderr)
        self.assertIn('2020.01.02 2020.01.03 2020.01.04', r.stderr)
        self.assertIn('--force', r.stderr)

    def test_force_deletes_by_date_alone(self):
        self.records()
        r = self.run_rotate('--force')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('Deleted 4 tplog file(s)', r.stdout)
        self.assertNotIn('WARN', r.stderr)
        self.assertEqual(self.left(), sorted(self.KEPT_ALWAYS + [f'tpLog{self.today}']))

    def test_a_longer_keep_window_deletes_nothing_and_warns_about_nothing(self):
        self.records()
        r = self.run_rotate('--tp-keep-days', '3650')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('Deleted 0 tplog file(s)', r.stdout)
        self.assertNotIn('WARN', r.stderr)

    def test_help_documents_force_and_the_guard(self):
        r = self.run_rotate('--help')
        self.assertIn('--force', r.stdout)
        self.assertIn('complete=1', r.stdout)


class ScriptSyntax(unittest.TestCase):
    def test_every_lifecycle_script_parses_under_bash(self):
        scripts = sorted((ROOT / 'core/scripts').glob('*.sh')) + [LIB] + sorted((ROOT / 'components').glob('*/scripts/*.sh'))
        for s in scripts:
            with self.subTest(script=str(s.relative_to(ROOT))):
                subprocess.run([BASH, '-n', str(s)], check=True)


if __name__ == '__main__':
    unittest.main(verbosity=2)
