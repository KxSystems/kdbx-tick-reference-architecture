"""Component contract checks: every components/<name>/ is self-contained and declared.

Runs without q or a stack. For each component (directories under components/ not starting
with an underscore, excluding deploy):
  * component.q exists and declares every manifest field as a single-line symbol list
  * requires names existing components and the dependency graph is acyclic
  * every variable exported by component.env is declared in .comp.env
  * no file under the component loads from a tree outside core/ and components/ (the retired
    root-level tick/, tick-x/ and dual-mode/ layouts are the forbidden load paths)
  * README.md exists, starts with a `# ` title, has the required sections, and is picked up
    by the generated docs nav (scripts/mkdocs_hooks.py; mkdocs.yml is never edited by hand)
  * scripts/hooks.sh, if present, parses (bash -n) and defines only comp_<name>_* functions
  * .comp.writers / .comp.owns declare table ownership: every <role>.<selector> names one of
    the component's writer roles, and every claim beyond the core defaults is made at run time
    by src/catalog-ext.q, loaded in every process (ra_add_ext ALL in scripts/hooks.sh)
  * .comp.version and .comp.core are semver strings, .comp.core's major equals core/VERSION's
    major, and .comp.modules names only KDB-X-shipped kx.* modules that the component's own
    sources actually `use` (the KDB-X-only dependency rule; the launcher checks they are
    installed)
"""
import importlib.util
import pathlib
import re
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location('mkdocs_hooks', ROOT / 'scripts/mkdocs_hooks.py')
mkdocs_hooks = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(mkdocs_hooks)
COMPONENTS = ROOT / 'components'
FIELDS = ('name', 'requires', 'processes', 'overrides', 'extends', 'env', 'tiers')
STRING_FIELDS = ('version', 'core')          # semver strings, e.g. .comp.core:"1.0.0";
SYMBOL_FIELDS = ('modules', 'writers', 'owns')   # symbol lists like the FIELDS above
CORE_OWNERSHIP_DEFAULTS = {'rdb.persisted', 'batch.rest'}   # core/utils/catalog.q's built-in claims
SEMVER = re.compile(r'^(\d+)\.(\d+)\.(\d+)$')
USE_MODULE = re.compile(r'use\s*`(kx\.[a-z0-9_.]+)')
CORE_VERSION = (ROOT / 'core/VERSION').read_text().strip()
REQUIRED_SECTIONS = ('## Value to the system', '## How it attaches', '## Composed with', '## Trade-offs', '## Testing')
FORBIDDEN_PATHS = re.compile(r'(^|[^A-Za-z0-9_./-])(tick|tick-x|dual-mode)/(src|utils|scripts|tests)/')


def components():
    if not COMPONENTS.exists():
        return []
    return sorted(p for p in COMPONENTS.iterdir() if p.is_dir() and not p.name.startswith('_') and p.name != 'deploy')


def manifest(comp):
    text = (comp / 'component.q').read_text()
    out = {}
    for field in FIELDS + SYMBOL_FIELDS:
        m = re.search(rf'^\.comp\.{field}:(.*?);\s*(/.*)?$', text, re.M)
        if not m:
            continue
        raw = m.group(1).replace('enlist', '').replace('`symbol$()', '').replace('`$()', '')
        out[field] = [s.strip() for s in re.split(r'`', raw) if s.strip()]
    for field in STRING_FIELDS:
        m = re.search(rf'^\.comp\.{field}:"([^"]*)";\s*(/.*)?$', text, re.M)
        if m:
            out[field] = m.group(1)
    return out


def used_modules(comp):
    """kx.* modules the component's runtime sources (not its tests) load with `use`."""
    found = set()
    for f in comp.rglob('*.q'):
        parts = f.relative_to(comp).parts
        if 'tests' in parts or '.venv' in parts:
            continue
        found.update(USE_MODULE.findall(f.read_text(errors='replace')))
    return found


class ComponentContract(unittest.TestCase):
    def test_manifest_fields(self):
        for comp in components():
            with self.subTest(component=comp.name):
                self.assertTrue((comp / 'component.q').is_file(), 'component.q missing')
                m = manifest(comp)
                for field in FIELDS:
                    self.assertIn(field, m, f'.comp.{field} missing or not a one-line symbol list')
                self.assertEqual(m['name'], [comp.name], 'name must equal the directory name')

    def test_contract_version_fields(self):
        """.comp.version / .comp.core / .comp.modules: present, semver, core major matches, kx.* only."""
        self.assertRegex(CORE_VERSION, SEMVER, 'core/VERSION is not semver')
        core_major = SEMVER.match(CORE_VERSION).group(1)
        for comp in [COMPONENTS / '_template'] + components():
            with self.subTest(component=comp.name):
                m = manifest(comp)
                for field in STRING_FIELDS:
                    self.assertIn(field, m, f'.comp.{field} missing or not a one-line "x.y.z" string')
                    self.assertRegex(m[field], SEMVER, f'.comp.{field} is not semver')
                self.assertEqual(SEMVER.match(m['core']).group(1), core_major,
                                 f'.comp.core {m["core"]} major differs from core/VERSION {CORE_VERSION}')
                self.assertIn('modules', m, '.comp.modules missing or not a one-line symbol list')
                for mod in m['modules']:
                    self.assertRegex(mod, r'^kx\.[a-z0-9_.]+$',
                                     f'module {mod} is not a KDB-X-shipped kx.* module (only kx.* may be declared)')
                self.assertEqual(len(m['modules']), len(set(m['modules'])), 'duplicate module declared')

    def test_ownership_fields(self):
        """.comp.writers / .comp.owns: present, well formed, and backed by a run-time claim."""
        seen = {}
        for comp in [COMPONENTS / '_template', COMPONENTS / 'deploy'] + components():
            with self.subTest(component=comp.name):
                m = manifest(comp)
                for field in ('writers', 'owns'):
                    self.assertIn(field, m, f'.comp.{field} missing or not a one-line symbol list')
                for entry in m['owns']:
                    self.assertRegex(entry, r'^[A-Za-z][A-Za-z0-9_]*\.[A-Za-z][A-Za-z0-9_]*$',
                                     f'.comp.owns entry {entry} is not <role>.<selector>')
                    role, selector = entry.split('.', 1)
                    self.assertIn(role, m['writers'], f'{entry}: role {role} is not in .comp.writers')
                    other = seen.setdefault(selector, (role, comp.name))
                    self.assertEqual(other[0], role,
                                     f'selector {selector} is declared for {other[0]} by {other[1]} and for {role} here')
                claims = [e for e in m['owns'] if e not in CORE_OWNERSHIP_DEFAULTS]
                if not claims:
                    continue
                ext = comp / 'src/catalog-ext.q'
                self.assertTrue(ext.is_file(), f'{claims} need src/catalog-ext.q to claim them at run time')
                text = re.sub(r'[ \t]', '', ext.read_text())
                for entry in claims:
                    role, selector = entry.split('.', 1)
                    self.assertIn(f'.catalog.claim[`{role};`{selector};', text,
                                  f'src/catalog-ext.q has no .catalog.claim for {entry}')
                hooks = (comp / 'scripts/hooks.sh').read_text()
                self.assertRegex(hooks, r'(?m)^\s*ra_add_ext\s+ALL\s+\S*catalog-ext\.q',
                                 'scripts/hooks.sh does not load src/catalog-ext.q in every process (ra_add_ext ALL)')

    def test_modules_match_sources(self):
        """Every kx.* module a component's runtime sources `use` is declared in .comp.modules."""
        for comp in components():
            with self.subTest(component=comp.name):
                declared = set(manifest(comp).get('modules', []))
                used = used_modules(comp)
                self.assertFalse(used - declared, f'`use`d but not declared in .comp.modules: {sorted(used - declared)}')

    def test_requires_tree(self):
        names = {c.name for c in components()}
        graph = {c.name: manifest(c).get('requires', []) for c in components()}
        for name, reqs in graph.items():
            with self.subTest(component=name):
                for r in reqs:
                    self.assertIn(r, names, f'requires unknown component {r}')
        # acyclic
        seen = {}
        def visit(n, stack):
            self.assertNotIn(n, stack, f'dependency cycle through {n}')
            if seen.get(n):
                return
            for r in graph.get(n, []):
                visit(r, stack + [n])
            seen[n] = True
        for n in graph:
            visit(n, [])

    def test_env_declared(self):
        for comp in components():
            envfile = comp / 'component.env'
            if not envfile.exists():
                continue
            with self.subTest(component=comp.name):
                declared = set(manifest(comp).get('env', []))
                exported = set(re.findall(r'^\s*export\s+([A-Z][A-Z0-9_]*)=', envfile.read_text(), re.M))
                self.assertFalse(exported - declared, f'exported but not declared in .comp.env: {sorted(exported - declared)}')

    def test_no_legacy_paths(self):
        pruned = ('.venv', 'node_modules', '__pycache__', 'e2e-results')   # tool-managed trees, not component code
        for comp in components():
            for f in comp.rglob('*'):
                if any(part in pruned for part in f.relative_to(comp).parts):
                    continue
                if not f.is_file() or f.suffix not in ('.q', '.sh', '.py', '.env', '.md', '.yaml', '.yml'):
                    continue
                with self.subTest(file=str(f.relative_to(ROOT))):
                    self.assertIsNone(FORBIDDEN_PATHS.search(f.read_text(errors='replace')),
                                      'references a root-level tick/, tick-x/ or dual-mode/ load path (use core/ or components/)')

    def test_readme_sections(self):
        for comp in components():
            with self.subTest(component=comp.name):
                readme = comp / 'README.md'
                self.assertTrue(readme.is_file(), 'README.md missing')
                text = readme.read_text()
                self.assertRegex(text, r'^# \S', 'README must start with a `# <Component name>` title (the docs nav entry)')
                for section in REQUIRED_SECTIONS:
                    self.assertIn(section, text, f'README lacks section {section!r}')

    def test_readme_in_generated_nav(self):
        """The docs nav is generated from components/*/README.md; every component must appear once
        with its README title. deploy is included too: it has a README even though it is not
        attachable. mkdocs.yml itself must not list component READMEs by hand."""
        nav = mkdocs_hooks.component_nav()
        paths = [next(iter(e.values())) for e in nav]
        self.assertEqual(len(paths), len(set(paths)), 'duplicate component entries in the generated nav')
        for comp in components() + [COMPONENTS / 'deploy']:
            with self.subTest(component=comp.name):
                path = f'components/{comp.name}/README.md'
                self.assertIn(path, paths, 'component README not picked up by scripts/mkdocs_hooks.py')
                title = next(k for e in nav for k, v in e.items() if v == path)
                self.assertNotEqual(title, comp.name, 'README has no `# ` title, so the nav would show the directory name')
        if (ROOT / 'mkdocs.yml').exists():
            self.assertNotRegex((ROOT / 'mkdocs.yml').read_text(), r'^\s*- [^#\n]*: components/[^/\s]+/README\.md',
                                'component READMEs are generated into the nav; do not list them in mkdocs.yml')

    def test_hooks_parse_and_namespace(self):
        for comp in components():
            hooks = comp / 'scripts/hooks.sh'
            if not hooks.exists():
                continue
            with self.subTest(component=comp.name):
                subprocess.run(['bash', '-n', str(hooks)], check=True)
                prefix = 'comp_' + comp.name.replace('-', '_') + '_'
                for fn in re.findall(r'^([A-Za-z_][A-Za-z0-9_]*)\s*\(\)\s*\{', hooks.read_text(), re.M):
                    self.assertTrue(fn.startswith(prefix), f'hook function {fn} is not namespaced {prefix}*')


if __name__ == '__main__':
    unittest.main(verbosity=2)
