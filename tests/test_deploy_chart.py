"""Helm chart (components/deploy/k8s/helm/kdbx-tick): the q command lines it renders.

The container commands are `sh -c` scripts whose q command is continued over several lines with
a trailing backslash. A template action that trims to its left (`{{- include ...}}`) placed on
the line after such a backslash eats the newline, and the render becomes `\\ -ext file`: the
shell reads backslash-space as a literal space, so q receives the token " -ext" as one more
value of the previous option and the role's extension files are never loaded (found by the
2026-12-02 deploy render: the RDB lost rdb-query.q and the GW its -ext list; the default
`-role leader \\ -procName RDB` lost -procName the same way).

The static check needs nothing; the render checks run when `helm` is on PATH and are skipped
otherwise.
"""
from pathlib import Path
import re
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
CHART = ROOT / 'components/deploy/k8s/helm/kdbx-tick'
HELM = shutil.which('helm') or next((p for p in ('/opt/homebrew/bin/helm', '/usr/local/bin/helm') if Path(p).exists()), None)
# a continued line, then only left-trimmed control actions, then a left-trimmed action that prints
EATEN = re.compile(r'\\[ \t]*\n(?:[ \t]*\{\{-[ \t]*(?:if|else|end|range|with|/\*)[^\n]*\n)*[ \t]*\{\{-[ \t]*(?:include|template|printf|\.|\$)')


class ChartCommandLines(unittest.TestCase):
    def test_no_printing_action_trims_away_the_newline_of_a_continued_line(self):
        for f in sorted((CHART / 'templates').glob('*.yaml')):
            with self.subTest(template=f.name):
                m = EATEN.search(f.read_text())
                self.assertIsNone(m, f'{f.name}: "{{{{-" after a line continuation renders "\\ <text>"' if m else '')

    def render(self, *sets):
        cmd = [HELM, 'template', 't', str(CHART)]
        for s in sets:
            cmd += ['--set', s]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    @unittest.skipUnless(HELM, 'helm is not installed')
    def test_rendered_commands_never_hold_an_escaped_space(self):
        for sets in ((), ('components.intradayWritedown.enabled=true',),
                     ('components.intradayWritedown.enabled=true', 'components.queryScaling.enabled=true')):
            with self.subTest(sets=sets):
                bad = [ln for ln in self.render(*sets).splitlines() if re.search(r'\\ +\S', ln)]
                self.assertEqual(bad, [])

    @unittest.skipUnless(HELM, 'helm is not installed')
    def test_the_rdb_and_gw_get_their_extensions_and_their_name_as_separate_words(self):
        out = self.render('components.intradayWritedown.enabled=true')
        lines = [ln.strip() for ln in out.splitlines()]
        self.assertIn('-ext components/intraday-writedown/src/rdb-query.q -procName RDB', lines)
        gw = [ln for ln in lines if ln.endswith('-procName GW')]
        self.assertEqual(len(gw), 1)
        self.assertTrue(gw[0].startswith('-ext components/intraday-writedown/src/gw-ext.q'), gw[0])
        self.assertIn('-procName RDB', [ln.strip() for ln in self.render().splitlines()])      # default: -role leader \ then the name

    @unittest.skipUnless(HELM, 'helm is not installed')
    def test_the_idb_is_given_the_tickerplant(self):
        out = self.render('components.intradayWritedown.enabled=true')
        self.assertRegex(out, r'-tpPort 5010 -tpHost tp\.\S+ -procName IDB')


if __name__ == '__main__':
    unittest.main()
