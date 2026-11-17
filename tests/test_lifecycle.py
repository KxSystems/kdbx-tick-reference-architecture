"""Portable shell fixtures: lifecycle commands must not touch another stack."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

class Lifecycle(unittest.TestCase):
    def check_scope(self, action, extra=()):
        for level in ('tick', 'tick-x'):
            with self.subTest(level=level), tempfile.TemporaryDirectory() as tmp:
                folder = Path(tmp)
                (folder / 'pgrep').write_text('#!/bin/sh\nprintf "91001\\n91002\\n91003\\n"\n')
                (folder / 'ps').write_text('#!/bin/sh\ncase "$2" in\n'
                    f'91001) echo "q {level}/src/gw.q -p 5013 -procName GW" ;;\n'
                    f'91002) echo "q {level}/src/gw.q -p 6013 -procName GW" ;;\n'
                    '91003) echo "q unrelated/src/gw.q -p 7013 -procName GW" ;;\nesac\n')
                (folder / 'q').write_text('#!/bin/sh\nexit 0\n')
                # the legacy scripts default every directory under ROOT/app: keep the test out of the checkout
                lenv = folder / 'test_env'
                lenv.write_text(f'. "{ROOT}/samples/sample_env"\n' + ''.join(
                    f'export {k}="{folder}/{d}"\n' for k, d in (('TPLOG_DIR', 'tplogs'), ('HDB_DIR', 'hdb'),
                                                               ('PROCESS_LOG_DIR', 'proclogs'), ('IDB_DIR', 'idb'))))
                (folder / 'proclogs').mkdir()
                for name in ('ps', 'pgrep', 'q'):
                    (folder / name).chmod(0o755)
                log = folder / 'killed'
                envfile = folder / 'bashenv'
                envfile.write_text('kill() { printf "%s\\n" "$*" >> "$KILL_LOG"; }\n')
                env = dict(os.environ, PATH=tmp+':'+os.environ['PATH'], BASH_ENV=str(envfile), KILL_LOG=str(log))
                subprocess.run(['bash', str(ROOT / level / 'scripts' / action), *extra, '-e', str(lenv)], cwd=ROOT, env=env, check=True, capture_output=True)
                self.assertEqual(log.read_text().splitlines(), ['-9 91001'])

    def test_shutdown_is_scoped(self):
        self.check_scope('shutdown.sh')

    def test_restart_is_scoped(self):
        self.check_scope('restart.sh', ('GW',))

if __name__ == '__main__':
    unittest.main()
