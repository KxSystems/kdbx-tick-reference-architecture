"""MkDocs hook: build the Components section of the nav from components/*/README.md.

Listed in mkdocs.yml under `hooks:` (a MkDocs core feature, no plugin). At config time it
finds the `Components` section of the curated nav and appends one entry per
components/<name>/README.md, so adding a component never needs a hand edit of mkdocs.yml.
tests/test_components.py imports `component_nav` and asserts every component is picked up.

Rules:
  * directories under components/ whose name starts with `_` are skipped (the template);
  * the nav title is the README's first `# ` heading (the directory name if it has none);
  * order follows the catalogue table in components/README.md (the first
    `[...](<name>/README.md)` link per row); components not in the table follow, alphabetically;
  * an entry already present in the curated section (same path) is kept, not duplicated.
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1]
COMPONENTS = ROOT / 'components'
TITLE = re.compile(r'^#\s+(.+?)\s*$', re.M)
CATALOGUE_LINK = re.compile(r'\]\(([A-Za-z0-9_-]+)/README\.md\)')


def readme_title(readme):
    m = TITLE.search(readme.read_text(errors='replace'))
    return m.group(1).strip() if m else readme.parent.name


def catalogue_order():
    """Component names in the order components/README.md lists them (duplicates dropped)."""
    index = COMPONENTS / 'README.md'
    if not index.is_file():
        return []
    seen = []
    for name in CATALOGUE_LINK.findall(index.read_text(errors='replace')):
        if name not in seen:
            seen.append(name)
    return seen


def component_nav():
    """[{title: 'components/<name>/README.md'}, ...] for every component with a README."""
    if not COMPONENTS.is_dir():
        return []
    found = {p.name: p / 'README.md' for p in COMPONENTS.iterdir()
             if p.is_dir() and not p.name.startswith('_') and (p / 'README.md').is_file()}
    ordered = [n for n in catalogue_order() if n in found] + sorted(n for n in found if n not in catalogue_order())
    return [{readme_title(found[n]): f'components/{n}/README.md'} for n in ordered]


def _entry_path(item):
    return next(iter(item.values())) if isinstance(item, dict) and len(item) == 1 else None


def on_config(config, **kwargs):
    nav = config.get('nav') or []
    for item in nav:
        if isinstance(item, dict) and 'Components' in item:
            section = item['Components']
            if not isinstance(section, list):
                section = item['Components'] = [{'Overview': section}]
            present = {_entry_path(e) for e in section}
            section.extend(e for e in component_nav() if _entry_path(e) not in present)
            return config
    nav.append({'Components': component_nav()})
    config['nav'] = nav
    return config
