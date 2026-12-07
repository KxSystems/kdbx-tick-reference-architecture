"""The HDB sym file: core/scripts/lib/launch.sh ra_ensure_sym, called by ra_ensure_dirs.

q creates a missing <HDB_DIR>/sym through a temp name every process shares (`sym$`, then a
rename), so concurrent first writers of a fresh HDB can wipe each other's symbols. The launcher
therefore creates the file before any process starts, in every launch path (startup.sh, the
loader scripts, run-proc.sh per container, ensure-sym.sh for commands that start q directly).
The step runs once per process and per container, so this file checks that it is:

  * correct     the file is the 8-byte empty symbol list ff 01 0b 00 00 00 00 00, never zero bytes
  * idempotent  an existing non-empty sym is never replaced, rewritten or touched
  * repairing   a zero-byte sym in an HDB without data is replaced; beside data it is refused
  * race-safe   any number of concurrent callers leave one valid file, and bytes a writer appends
                the moment the file appears are never lost to a later caller
  * portable    it passes under `set -euo pipefail` (run-proc.sh) and leaves nothing behind

No q is needed for these (the q-level proof with real concurrent writers is
tests/unit/sym-init-test.q; `QRace` below repeats it at a larger size when q is on PATH and
SYM_INIT_SOAK=1). The recipe and why it is needed are described at ra_ensure_sym in
core/scripts/lib/launch.sh.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
BASH = '/bin/bash' if Path('/bin/bash').exists() else 'bash'
LIB = ROOT / 'core/scripts/lib/launch.sh'
ENSURE = ROOT / 'components/deploy/docker/entrypoints/ensure-sym.sh'
ENTRYPOINTS = ROOT / 'components/deploy/docker/entrypoints'
HEADER = bytes([0xff, 0x01, 0x0b, 0, 0, 0, 0, 0])
# header + the symbols `a`b: what the file looks like after a writer has enumerated against it
WRITTEN = bytes([0xff, 0x01, 0x0b, 0, 2, 0, 0, 0]) + b'a\x00b\x00'


def run(script, env=None, timeout=120):
    e = dict(os.environ)
    e.update(env or {})
    return subprocess.run([BASH, '-c', script], env=e, stdin=subprocess.DEVNULL, text=True, errors='replace',
                          capture_output=True, timeout=timeout)


def ensure(folder, prelude=''):
    """Source the library and run ra_ensure_sym on `folder` (optionally under shell options)."""
    return run(f'{prelude}. "{LIB}"; ra_ensure_sym "{folder}"')


def uutils_like_mkdir(folder):
    """A directory holding a `mkdir` that behaves as uutils coreutils 0.10 does: exit 0 when
    mkdir(2) fails with EEXIST and the path is a directory (GNU and BSD mkdir fail). Put first on
    PATH it shows whether anything still takes a lock with mkdir."""
    d = Path(folder) / 'uutils-bin'
    d.mkdir(exist_ok=True)
    real = shutil.which('mkdir')
    f = d / 'mkdir'
    f.write_text(f'#!/bin/sh\n"{real}" "$@" 2>/dev/null && exit 0\nfor a; do last=$a; done\n[ -d "$last" ]\n')
    f.chmod(0o755)
    return d


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='ra-sym-')).resolve()
        self.addCleanup(shutil.rmtree, str(self.tmp), ignore_errors=True)
        self.hdb = self.tmp / 'hdb'
        self.hdb.mkdir()
        self.sym = self.hdb / 'sym'

    def entries(self):
        return sorted(p.name for p in self.hdb.iterdir())


class Create(Base):
    def test_fresh_directory_gets_the_empty_symbol_list(self):
        r = ensure(self.hdb)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stderr, '')
        self.assertEqual(self.sym.read_bytes(), HEADER)
        self.assertEqual(self.entries(), ['sym'], 'no temp file or lock may be left behind')
        self.assertEqual(self.sym.stat().st_nlink, 1, 'the temp link must be removed')

    def test_ra_ensure_dirs_creates_the_directories_and_the_sym_file(self):
        env = {'PROCESS_LOG_DIR': str(self.tmp / 'logs'), 'TPLOG_DIR': str(self.tmp / 'tplogs'),
               'HDB_DIR': str(self.tmp / 'newhdb')}
        r = run(f'. "{LIB}"; ra_ensure_dirs "{self.tmp}/idb"', env=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        for d in ('logs', 'tplogs', 'newhdb', 'idb'):
            self.assertTrue((self.tmp / d).is_dir(), d)
        self.assertEqual((self.tmp / 'newhdb/sym').read_bytes(), HEADER)
        # only the HDB gets a sym file: the IDB staging directory and the others do not
        for d in ('logs', 'tplogs', 'idb'):
            self.assertEqual(list((self.tmp / d).iterdir()), [], d)

    def test_trailing_slash_on_the_directory(self):
        r = ensure(f'{self.hdb}/')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.sym.read_bytes(), HEADER)

    def test_missing_or_empty_directory_argument_is_a_no_op(self):
        for arg in ('', str(self.tmp / 'absent')):
            r = ensure(arg)
            self.assertEqual((r.returncode, r.stderr), (0, ''), arg)
        self.assertFalse((self.tmp / 'absent').exists())

    def test_passes_under_set_euo_pipefail_in_every_path(self):
        """run-proc.sh runs it under `set -euo pipefail`: no path may trip errexit or nounset."""
        strict = 'set -euo pipefail; unset HOSTNAME; '
        r = ensure(self.hdb, strict + '')
        self.assertEqual(r.returncode, 0, r.stderr)                      # create
        r = ensure(self.hdb, strict)
        self.assertEqual(r.returncode, 0, r.stderr)                      # already there
        self.sym.write_bytes(b'')
        r = ensure(self.hdb, strict)
        self.assertEqual(r.returncode, 0, r.stderr)                      # repair
        self.assertEqual(self.sym.read_bytes(), HEADER)
        self.assertEqual(self.entries(), ['sym'])

    def test_missing_sym_beside_data_is_created_with_a_warning(self):
        (self.hdb / '2026.01.02' / 'trade').mkdir(parents=True)
        r = ensure(self.hdb)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.sym.read_bytes(), HEADER)
        self.assertIn('holds data but has no sym file', r.stderr)

    def test_hidden_and_dollar_directories_are_not_data(self):
        """<hdb>/.stub (stub builds) and names ending in $ are not partitions."""
        (self.hdb / '.stub').mkdir()
        (self.hdb / 'x.lock$').mkdir()
        self.sym.write_bytes(b'')
        r = ensure(self.hdb)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.sym.read_bytes(), HEADER)

    @unittest.skipIf(os.geteuid() == 0, 'root ignores directory permissions')
    def test_read_only_directory_is_left_alone_quietly(self):
        self.hdb.chmod(0o555)
        self.addCleanup(self.hdb.chmod, 0o755)
        r = ensure(self.hdb)
        self.assertEqual((r.returncode, r.stderr), (0, ''))
        self.assertFalse(self.sym.exists())

    def test_sym_that_is_not_a_regular_file_is_reported_not_replaced(self):
        self.sym.mkdir()
        r = ensure(self.hdb)
        self.assertEqual(r.returncode, 0)
        self.assertIn('not a regular file', r.stderr)
        self.assertTrue(self.sym.is_dir())
        self.assertEqual(list(self.sym.iterdir()), [], 'nothing may be linked into a directory named sym')
        self.assertEqual(self.entries(), ['sym'])

    def test_temp_name_collision_is_survived(self):
        """The temp file is opened O_EXCL: a leftover of the same name is neither reused nor removed."""
        # Seeding RANDOM makes bash repeat its sequence, so the name planted here is the first one
        # ra_ensure_sym tries (same shell, same pid); it must move on to another name.
        r = run(f'. "{LIB}"; RANDOM=1; n="{self.hdb}/sym.init.${{HOSTNAME:-host}}.$$.$RANDOM\\$"; '
                f'printf stale > "$n"; RANDOM=1; ra_ensure_sym "{self.hdb}"; cat "$n"')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, 'stale', 'another process\'s temp file must be left as found')
        self.assertEqual(self.sym.read_bytes(), HEADER)


class Existing(Base):
    def test_existing_non_empty_sym_is_never_touched(self):
        for content in (WRITTEN, HEADER, b'x', b'not a q file at all\n'):
            with self.subTest(content=content):
                self.sym.write_bytes(content)
                os.utime(self.sym, (1_000_000_000, 1_000_000_000))
                before = self.sym.stat()
                for _ in range(3):
                    r = ensure(self.hdb)
                    self.assertEqual((r.returncode, r.stderr), (0, ''))
                after = self.sym.stat()
                self.assertEqual(self.sym.read_bytes(), content)
                self.assertEqual((after.st_ino, after.st_mtime_ns, after.st_size, after.st_nlink, after.st_mode),
                                 (before.st_ino, before.st_mtime_ns, before.st_size, before.st_nlink, before.st_mode))
                self.assertEqual(self.entries(), ['sym'])

    def test_existing_sym_beside_data_is_never_touched(self):
        (self.hdb / '2026.01.02' / 'trade').mkdir(parents=True)
        self.sym.write_bytes(WRITTEN)
        ino = self.sym.stat().st_ino
        r = ensure(self.hdb)
        self.assertEqual((r.returncode, r.stderr), (0, ''))
        self.assertEqual((self.sym.read_bytes(), self.sym.stat().st_ino), (WRITTEN, ino))

    def test_symlinked_sym_is_followed_not_replaced(self):
        real = self.tmp / 'real-sym'
        real.write_bytes(WRITTEN)
        self.sym.symlink_to(real)
        r = ensure(self.hdb)
        self.assertEqual((r.returncode, r.stderr), (0, ''))
        self.assertTrue(self.sym.is_symlink())
        self.assertEqual(real.read_bytes(), WRITTEN)


class ZeroByte(Base):
    def test_zero_byte_sym_in_an_hdb_without_data_is_repaired(self):
        self.sym.write_bytes(b'')
        r = ensure(self.hdb)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.sym.read_bytes(), HEADER)
        self.assertIn('was empty (zero bytes)', r.stderr)
        self.assertEqual(self.entries(), ['sym'])
        # and the repaired file is then left alone
        ino = self.sym.stat().st_ino
        r = ensure(self.hdb)
        self.assertEqual((r.returncode, r.stderr, self.sym.stat().st_ino), (0, '', ino))

    def test_zero_byte_sym_beside_data_is_refused_and_left_as_found(self):
        """An empty sym would decode the symbol columns already on disk to the wrong symbols."""
        for part in ('2026.01.02', '7', 'ingestState'):
            with self.subTest(part=part):
                d = self.hdb / part
                d.mkdir()
                self.sym.write_bytes(b'')
                r = ensure(self.hdb)
                self.assertEqual(r.returncode, 1)
                self.assertIn('is empty (zero bytes) but', r.stderr)
                self.assertIn('restore sym from a backup', r.stderr)
                self.assertEqual(self.sym.read_bytes(), b'')
                self.assertEqual(self.entries(), sorted([part, 'sym']))
                d.rmdir()

    def test_refusal_stops_ra_ensure_dirs(self):
        (self.hdb / '2026.01.02').mkdir()
        self.sym.write_bytes(b'')
        env = {'PROCESS_LOG_DIR': str(self.tmp / 'logs'), 'TPLOG_DIR': str(self.tmp / 'tplogs'), 'HDB_DIR': str(self.hdb)}
        r = run(f'. "{LIB}"; ra_ensure_dirs; echo reached', env=env)
        self.assertEqual(r.returncode, 1)
        self.assertNotIn('reached', r.stdout)

    def test_stale_repair_lock_is_taken_over(self):
        """A lock left by a killed repairer (held for milliseconds when alive) does not block forever:
        the lock file of this build, and the lock directory an earlier build made."""
        lock = self.hdb / 'sym.repair.lock$'
        for kind, plant in (('file', lambda: lock.write_text('otherhost.4242.1.2\n')), ('directory', lock.mkdir)):
            with self.subTest(lock=kind):
                self.sym.write_bytes(b'')
                plant()
                r = run(f'. "{LIB}"; ra_ensure_sym "{self.hdb}"', timeout=60)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(self.sym.read_bytes(), HEADER)
                self.assertEqual(self.entries(), ['sym'])

    def test_held_repair_lock_is_waited_for_whatever_mkdir_reports(self):
        """While the lock exists nobody else repairs, also where `mkdir` exits 0 for a directory
        that is already there (uutils coreutils, Ubuntu 25.10 and later): with a mkdir lock a second
        repairer went straight in and its mv replaced a sym a writer had already extended."""
        lock = self.hdb / 'sym.repair.lock$'
        for kind, plant in (('file', lambda: lock.write_text('otherhost.4242.1.2\n')), ('directory', lock.mkdir)):
            with self.subTest(lock=kind):
                self.sym.write_bytes(b'')
                plant()
                p = subprocess.Popen([BASH, '-c', f'. "{LIB}"; ra_ensure_sym "{self.hdb}"'],
                                     env=dict(os.environ, PATH=f'{uutils_like_mkdir(self.tmp)}:{os.environ["PATH"]}'),
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    with self.assertRaises(subprocess.TimeoutExpired, msg='it must wait for the holder'):
                        p.wait(timeout=1.5)
                    self.assertEqual(self.sym.read_bytes(), b'', 'repaired while another process held the lock')
                    self.assertTrue(lock.exists(), 'the holder\'s lock was removed inside its 5 s')
                    # the holder finishes: it repairs, a writer extends the file, the lock goes
                    self.sym.write_bytes(WRITTEN)
                    lock.unlink() if kind == 'file' else lock.rmdir()
                    self.assertEqual(p.wait(timeout=30), 0)
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait()
                self.assertEqual(self.sym.read_bytes(), WRITTEN, 'the waiter replaced what the writer had added')
                self.assertEqual(self.entries(), ['sym'])


class Concurrent(Base):
    """Many callers at once, as the containers of a stack reaching a fresh volume."""
    CALLERS = int(os.environ.get('SYM_INIT_CALLERS', '16'))
    ROUNDS = int(os.environ.get('SYM_INIT_ROUNDS', '8'))

    # Each caller waits for the go file, then runs the step. One "writer" appends 4 bytes the
    # moment sym is non-empty, as q's locked extend would: if any caller replaced the file after
    # that (rename over it, rewrite), those bytes are gone.
    DRIVER = r'''
. "$LIB"
hdb=$1; n=$2; go="$hdb.go"
( until [ -s "$hdb/sym" ]; do :; done; printf 'a\000b\000' >> "$hdb/sym" ) & appender=$!
pids=""
i=0
while [ "$i" -lt "$n" ]; do
  ( until [ -e "$go" ]; do :; done; ra_ensure_sym "$hdb" ) & pids="$pids $!"
  i=$((i+1))
done
sleep 0.3
: > "$go"
rc=0
for p in $pids; do wait "$p" || rc=1; done
wait "$appender" || rc=1
rm -f "$go"
exit $rc
'''

    def round(self, prepare, path=None):
        env = dict(os.environ, LIB=str(LIB))
        if path:
            env['PATH'] = f'{path}:{env["PATH"]}'
        for i in range(self.ROUNDS):
            hdb = self.tmp / f'c{i}'
            hdb.mkdir()
            prepare(hdb)
            r = subprocess.run([BASH, '-c', self.DRIVER, 'driver', str(hdb), str(self.CALLERS)],
                               env=env, stdin=subprocess.DEVNULL, text=True,
                               capture_output=True, timeout=120)
            self.assertEqual(r.returncode, 0, f'round {i}: {r.stderr}')
            self.assertEqual((hdb / 'sym').read_bytes(), HEADER + b'a\x00b\x00',
                             f'round {i}: the file was replaced or rewritten after a writer appended to it')
            self.assertEqual(sorted(p.name for p in hdb.iterdir()), ['sym'], f'round {i}: leftovers')
            self.assertEqual((hdb / 'sym').stat().st_nlink, 1, f'round {i}')

    def test_concurrent_creation_yields_one_file_and_keeps_appended_bytes(self):
        self.round(lambda hdb: None)

    def test_concurrent_repair_of_a_zero_byte_sym_keeps_appended_bytes(self):
        self.round(lambda hdb: (hdb / 'sym').write_bytes(b''))

    def test_concurrent_repair_keeps_appended_bytes_where_mkdir_is_not_exclusive(self):
        """The same race on a userland whose mkdir exits 0 for an existing directory (uutils)."""
        self.round(lambda hdb: (hdb / 'sym').write_bytes(b''), path=uutils_like_mkdir(self.tmp))


class Entrypoints(Base):
    def test_ensure_sym_script(self):
        r = subprocess.run([BASH, str(ENSURE), str(self.hdb)], stdin=subprocess.DEVNULL, text=True, capture_output=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.sym.read_bytes(), HEADER)
        # HDB_DIR is the default argument
        other = self.tmp / 'other'
        other.mkdir()
        r = subprocess.run([BASH, str(ENSURE)], env=dict(os.environ, HDB_DIR=str(other)), stdin=subprocess.DEVNULL,
                           text=True, capture_output=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((other / 'sym').read_bytes(), HEADER)

    def test_ensure_sym_script_exit_status(self):
        r = subprocess.run([BASH, str(ENSURE), str(self.tmp / 'absent')], stdin=subprocess.DEVNULL, text=True,
                           capture_output=True)
        self.assertEqual(r.returncode, 0)
        self.assertIn('no such directory', r.stderr)
        (self.hdb / '2026.01.02').mkdir()
        self.sym.write_bytes(b'')
        r = subprocess.run([BASH, str(ENSURE), str(self.hdb)], stdin=subprocess.DEVNULL, text=True, capture_output=True)
        self.assertEqual(r.returncode, 1)

    def test_every_container_path_that_starts_a_writer_creates_sym_first(self):
        """run-proc.sh through ra_ensure_dirs; the entrypoints that start q themselves through ensure-sym.sh."""
        text = (ENTRYPOINTS / 'run-proc.sh').read_text()
        self.assertLess(text.index('\nra_ensure_dirs\n'), text.index('launch_q()'))
        for name in ('batch-entrypoint.sh', 'enrich-entrypoint.sh'):
            lines = (ENTRYPOINTS / name).read_text().splitlines()
            code = [i for i, l in enumerate(lines) if not l.lstrip().startswith('#')]
            guard = [i for i in code if 'ensure-sym.sh" /opt/ra/app/hdb || exit 1' in lines[i]]
            first_q = [i for i in code if lines[i].lstrip().startswith(('q ', 'if q '))]
            self.assertEqual(len(guard), 1, name)
            self.assertTrue(first_q, name)
            self.assertLess(guard[0], first_q[0], f'{name}: ensure-sym.sh must run before the first q')

    def test_no_launch_path_creates_sym_another_way(self):
        """Never `touch`, `mv -n`, or a redirect onto <hdb>/sym: only the hard link in ra_ensure_sym."""
        offenders = []
        files = [LIB] + sorted((ROOT / 'core/scripts').glob('*.sh')) + sorted(ENTRYPOINTS.glob('*.sh')) \
            + sorted(ROOT.glob('components/*/scripts/*.sh'))
        for f in files:
            for n, line in enumerate(f.read_text().splitlines(), 1):
                s = line.strip()
                if s.startswith('#'):
                    continue
                if ('touch' in s or 'mv -n' in s or '>' in s) and ('/sym"' in s or '/sym ' in s or s.endswith('/sym')):
                    offenders.append(f'{f.relative_to(ROOT)}:{n}: {s}')
        self.assertEqual(offenders, [])


@unittest.skipUnless(shutil.which('q') and os.environ.get('SYM_INIT_SOAK') == '1',
                     'set SYM_INIT_SOAK=1 with q on PATH for the larger q race (the unit suite runs the default size)')
class QRace(unittest.TestCase):
    def test_sixteen_real_writers(self):
        env = dict(os.environ, SYM_INIT_WRITERS=os.environ.get('SYM_INIT_WRITERS', '16'),
                   SYM_INIT_TRIALS=os.environ.get('SYM_INIT_TRIALS', '25'), RA_HOME=str(ROOT))
        r = subprocess.run(['q', 'tests/unit/run-unit.q', '-suite', 'sym-init', '-timeout', '600', '-q'], cwd=str(ROOT),
                           env=env, stdin=subprocess.DEVNULL, text=True, capture_output=True, timeout=900)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == '__main__':
    unittest.main()
