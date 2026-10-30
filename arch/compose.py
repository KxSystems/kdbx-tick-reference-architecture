#!/usr/bin/env python3
"""Compose an architecture diagram from the core base diagram plus component fragments.

    arch/compose.py [-c comp[,comp...]] [-m N] [-o name] [--mermaid] [--no-export]

Reads arch/base/core.drawio (the core diagram, with stable cell ids: fh, tp, rte, tplog, rdb,
hdb, hdb-disk, gw, query-lbl and the e-* edges) and, for each requested component,
components/<comp>/arch/fragment.drawio. A fragment's <root> holds:

  * new cells (vertices and edges) copied verbatim; edges may reference base ids;
  * modifications to base cells, written as an <mxCell id="<base id>" .../> element carrying
    any of these attributes (the element's other content is ignored):
      relabel="..."    replace the value (label); {m} is substituted with the -m scale
      restyle="k=v;.." append style entries (later keys override earlier ones)
      move="dx,dy"     shift the geometry
      resize="w,h"     set width and height
      remove="1"       drop the cell and every edge touching it
      stack="N"        render as a stack of N (the CLAUDE.md back-boxes/mask/front pattern);
                       "m" means the -m scale; {n} in the label becomes the count
  * new cells may also carry stack="N".

Every cell style is normalised to the repository sketch style (sketch=1;curveFitting=1;
jiggle=2;hachureGap=4). The result is written to arch/<name>.drawio (the editable source) and
exported to arch/<name>.drawio.png with the draw.io CLI (XML embedded) unless --no-export.
--mermaid prints a Mermaid flowchart of the same topology instead.

Default name: "core" with no components, the components joined by "+" otherwise, "composed"
for -c all.
"""
import copy
import html
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASE = ROOT / 'arch/base/core.drawio'
DRAWIO = '/Applications/draw.io.app/Contents/MacOS/draw.io'
SKETCH = {'sketch': '1', 'curveFitting': '1', 'jiggle': '2', 'hachureGap': '4'}
MASK_STYLE = 'rounded=1;whiteSpace=wrap;html=1;fillColor=#FFFFFF;strokeColor=none;sketch=0;'


def parse_style(s):
    out = []
    for kv in (s or '').split(';'):
        if kv:
            k, _, v = kv.partition('=')
            out.append((k, v))
    return out


def merge_style(base, extra, sketch=True):
    d, order = {}, []
    for k, v in parse_style(base) + parse_style(extra):
        if k not in d:
            order.append(k)
        d[k] = v
    if sketch:
        for k, v in SKETCH.items():
            if k not in d:
                order.append(k)
            d[k] = v
    return ';'.join(f'{k}={d[k]}' if d[k] != '' else k for k in order) + ';'


def load_root(path):
    tree = ET.parse(path)
    return tree, tree.getroot().find('.//mxGraphModel/root')


def apply_fragment(root, frag_root, scale):
    cells = {c.get('id'): c for c in root.findall('mxCell')}
    for fc in list(frag_root.findall('mxCell')):
        cid = fc.get('id')
        if cid in ('0', '1'):
            continue
        if cid in cells:
            cell = cells[cid]
            if fc.get('remove') == '1':
                root.remove(cell)
                for e in list(root.findall('mxCell')):
                    if cid in (e.get('source'), e.get('target'), e.get('parent')):
                        root.remove(e)
                del cells[cid]
                continue
            if fc.get('relabel') is not None:
                cell.set('value', fc.get('relabel').replace('{m}', str(scale)))
            if fc.get('restyle'):
                cell.set('style', merge_style(cell.get('style', ''), fc.get('restyle')))
            g = cell.find('mxGeometry')
            if fc.get('move') and g is not None:
                dx, dy = (float(v) for v in fc.get('move').split(','))
                g.set('x', str(float(g.get('x', 0)) + dx))
                g.set('y', str(float(g.get('y', 0)) + dy))
            if fc.get('resize') and g is not None:
                w, h = fc.get('resize').split(',')
                g.set('width', w)
                g.set('height', h)
            if fc.get('stack'):
                cell.set('stack', fc.get('stack'))
        elif any(fc.get(a) for a in ('remove', 'relabel', 'restyle', 'move', 'resize')) and fc.find('mxGeometry') is None:
            # a modification of a base cell another fragment already removed: nothing to do
            continue
        else:
            new = copy.deepcopy(fc)
            if new.get('value'):
                new.set('value', new.get('value').replace('{m}', str(scale)))
            if new.get('style') is not None and 'edgeLabel' not in new.get('style'):
                new.set('style', merge_style(new.get('style'), ''))
            root.append(new)
            cells[cid] = new


def expand_stacks(root, scale):
    """Turn every vertex carrying stack="N" into back boxes (outline only), a white mask and
    the front box, per the CLAUDE.md stack-of-N pattern. Render order is document order."""
    for cell in list(root.findall('mxCell')):
        n = cell.get('stack')
        if not n:
            continue
        n = scale if n == 'm' else int(n)
        del cell.attrib['stack']
        if '{n}' in (cell.get('value') or ''):
            cell.set('value', cell.get('value').replace('{n}', str(n)))
        g = cell.find('mxGeometry')
        if g is None or n <= 1:
            continue
        x, y, w, h = (float(g.get(k, 0)) for k in ('x', 'y', 'width', 'height'))
        idx = list(root).index(cell)
        outline = merge_style(re.sub(r'fillColor=[^;]*;?', '', cell.get('style', '')), 'fillColor=none;')
        inserts = []
        offsets = [(16, -14), (8, -7)] if n > 2 else [(8, -7)]
        for i, (dx, dy) in enumerate(offsets):
            back = ET.Element('mxCell', id=f"{cell.get('id')}-back{i}", parent=cell.get('parent', '1'), style=outline, vertex='1', value='')
            ET.SubElement(back, 'mxGeometry', x=str(x + dx), y=str(y + dy), width=str(w), height=str(h)).set('as', 'geometry')
            inserts.append(back)
        mask = ET.Element('mxCell', id=f"{cell.get('id')}-mask", parent=cell.get('parent', '1'), style=MASK_STYLE, vertex='1', value='')
        ET.SubElement(mask, 'mxGeometry', x=str(x), y=str(y), width=str(w), height=str(h)).set('as', 'geometry')
        inserts.append(mask)
        for k, el in enumerate(inserts):
            root.insert(idx + k, el)


def strip_html(s):
    s = html.unescape(s or '')
    s = re.sub(r'<br\s*/?>|</div>|</p>', ' ', s)
    s = re.sub(r'<[^>]+>', '', s)
    return re.sub(r'\s+', ' ', s).strip()


def mermaid(root):
    verts = {}
    for c in root.findall('mxCell'):
        st = c.get('style') or ''
        if c.get('vertex') == '1' and c.get('parent') == '1' and 'edgeLabel' not in st and 'text;' not in st and strip_html(c.get('value')):
            verts[c.get('id')] = strip_html(c.get('value'))
    labels = {c.get('parent'): strip_html(c.get('value')) for c in root.findall('mxCell') if 'edgeLabel' in (c.get('style') or '')}
    lines = ['flowchart TB']
    for cid, v in verts.items():
        lines.append(f'    {cid.replace("-", "_")}["{v}"]')
    for e in root.findall('mxCell'):
        if e.get('edge') == '1' and e.get('source') in verts and e.get('target') in verts:
            lbl = labels.get(e.get('id'), '')
            arrow = '-.->' if 'dashed=1' in (e.get('style') or '') else '-->'
            lines.append(f'    {e.get("source").replace("-", "_")} {arrow}{"|" + lbl + "|" if lbl else ""} {e.get("target").replace("-", "_")}')
    return '\n'.join(lines)


def main(argv):
    comps, scale, name, want_mermaid, export = [], 1, None, False, True
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == '-c':
            comps = [c for c in argv[i + 1].split(',') if c]; i += 1
        elif a == '-m':
            scale = int(argv[i + 1]); i += 1
        elif a == '-o':
            name = argv[i + 1]; i += 1
        elif a == '--mermaid':
            want_mermaid = True
        elif a == '--no-export':
            export = False
        elif a in ('-h', '--help'):
            print(__doc__); return 0
        else:
            print(f'unknown argument {a}', file=sys.stderr); return 2
        i += 1
    if comps == ['all']:
        comps = sorted(p.name for p in (ROOT / 'components').iterdir()
                       if p.is_dir() and not p.name.startswith('_') and (p / 'arch/fragment.drawio').exists())
        name = name or 'composed'
    name = name or ('core' if not comps else '+'.join(comps))

    tree, root = load_root(BASE)
    for c in root.findall('mxCell'):
        if c.get('style') is not None and c.get('id') not in ('0', '1') and 'edgeLabel' not in c.get('style'):
            c.set('style', merge_style(c.get('style'), ''))
    for comp in comps:
        frag = ROOT / 'components' / comp / 'arch/fragment.drawio'
        if not frag.exists():
            print(f'component {comp} has no arch/fragment.drawio', file=sys.stderr); return 1
        _, frag_root = load_root(frag)
        apply_fragment(root, frag_root, scale)
    expand_stacks(root, scale)
    diagram = tree.getroot().find('diagram')
    diagram.set('name', name)
    diagram.set('id', f'{name}-arch')

    if want_mermaid:
        print(mermaid(root)); return 0

    out_xml = ROOT / 'arch' / f'{name}.drawio'
    tree.write(out_xml, encoding='unicode', xml_declaration=False)
    out_png = ROOT / 'arch' / f'{name}.drawio.png'
    if not export:
        print(out_xml.relative_to(ROOT)); return 0
    if not Path(DRAWIO).exists():
        print(f'draw.io CLI not found at {DRAWIO}; wrote {out_xml} only', file=sys.stderr); return 1
    r = subprocess.run([DRAWIO, '-x', '-f', 'png', '-e', '-o', str(out_png), str(out_xml)], capture_output=True, text=True)
    ok = out_png.exists() and 'Export failed' not in r.stdout + r.stderr
    print(f'{out_xml.relative_to(ROOT)} -> {out_png.relative_to(ROOT)}' if ok else f'export failed: {(r.stdout + r.stderr)[-300:]}')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
