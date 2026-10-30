# Diagram style and authoring workflow for this repository

Moved out of `CLAUDE.md` on 2026-10-30 so the always-loaded file stays short. The portable
style rules (palette, sketch rendering, shapes, edges, stack-of-N) are the `kdb-arch-style`
skill; this file keeps what is specific to this repository: the composed-diagram workflow
(`arch/compose.sh`, fragments, stable cell ids) and the PNG-only rule and its exception.

## Diagram style

All diagrams in this repo use a consistent hand-drawn "sketch" style. Match it when authoring new diagrams or editing existing ones.

### Sketch rendering

Apply these attributes to every shape and edge:

```
sketch=1;curveFitting=1;jiggle=2;hachureGap=4
```

Font: `fontFamily=Verdana`. Font sizes 13 for body shapes, 15 for emphasised labels, 12 for edge labels.

### Default shape: rounded rectangle

Default to **rounded rectangles** for components, services, and processes — not ellipses or circles. Use:

```
shape=mxgraph.basic.rect;rounded=1;arcSize=10
```

Reserve other shapes for specific roles:
- `cylinder3` — data stores (logs, feeds, durable state)
- `cloud` — external systems / commercial feeds
- Stacked rounded rectangles — clusters / multi-instance services (see below)

### Color palette (semantic)

| Role | Fill | Stroke |
| --- | --- | --- |
| Data plane / q processes | `#E2EFDA` | `#70AD47` |
| Control plane / processing | `#DAEAF7` | `#5B9BD5` |
| External / sample components | `#FFF2CC` | `#D6B656` |
| Infrastructure / neutral | `#F5F5F5` | `#BDBDBD` |
| Temporal / state | `#e1d5e7` | `#9673a6` |
| Alternative / legacy | `#dae8fc` | `#6c8ebf` |

### Edges

```
edgeStyle=orthogonalEdgeStyle;rounded=1;sketch=1;curveFitting=1;jiggle=2;
strokeColor=#5B9BD5;strokeWidth=2;endArrow=block;endFill=1
```

- `strokeWidth=2` for primary flow, `1` for secondary/optional
- `dashed=1` for recovery / inference / fallback paths
- Edge labels: `fontSize=12;fontFamily=Verdana;labelBackgroundColor=#FFFFFF`

### Stack-of-N (clusters)

Sketch-mode hachure fills are semi-transparent, so naively stacking three filled rectangles produces ugly hachure bleed-through. The working pattern is:

1. **Back boxes** — outline only (`fillColor=none`), offset behind the front (e.g. +16/-14 for back, +8/-7 for mid).
2. **Mask** — a solid white rectangle (`fillColor=#FFFFFF;strokeColor=none;sketch=0`) at the front box's exact position, layered above the back outlines.
3. **Front box** — full sketch rectangle with fill + label, drawn on top of the mask.

Render order is mxCell document order; later cells render on top. See the RDB / HDB stacks in [tick.drawio.png](tick.drawio.png) for a worked example.

### Composition

Keep individual diagrams **simple and focused** on one concern (e.g. a single component's internal flow, or a single integration path). Compose larger architectures by referencing or visually nesting these simpler diagrams rather than building one mega-diagram. A reader should be able to grasp any single diagram in under 30 seconds.

## Authoring workflow

The repo standardises on **`.drawio.png` as the rendered artifact** — a PNG that embeds the full draw.io XML in a metadata chunk. It previews inline in the README and is fully editable in draw.io desktop, the VS Code extension, or by re-uploading to draw.io web.

**Exception for generated diagrams.** The core and component diagrams are *composed*, not hand-drawn: `arch/base/core.drawio` (the core, with stable cell ids `fh tp rte tplog rdb hdb hdb-disk gw query-lbl` and `e-*` edges) plus one `components/<name>/arch/fragment.drawio` per component are committed as **sources**, and `arch/compose.sh` renders `arch/core.drawio.png`, `arch/<component>.drawio.png` and `arch/composed.drawio.png` from them (`arch/compose.sh --all`; `arch/compose.sh -c a,b -m 2 -o custom` for a custom stack; `--mermaid` for a text flowchart). Never hand-edit a composed PNG or its sibling `arch/<name>.drawio` output: change the base or the fragment and re-run the composer. The fragment format (new cells, plus `relabel/restyle/move/resize/remove/stack` attributes on base cells, `{m}` scale substitution) is documented in `arch/compose.py`. The sketch style rules above apply to fragments; the composer normalises `sketch=1;curveFitting=1;jiggle=2;hachureGap=4` onto every cell and expands `stack="N"` into the back-boxes/mask/front pattern.

Hand-authored one-off diagrams (not part of the composed set) still follow the PNG-only rule below.

Match the existing sketch attributes exactly when editing — drift in `jiggle` / `hachureGap` / `curveFitting` is visible side-by-side.

### New diagram (hand-authored XML)

1. Write the `.drawio` XML to a temp path (e.g. `/tmp/foo.drawio`).
2. Export it to the repo's PNG location:
   ```sh
   /Applications/draw.io.app/Contents/MacOS/draw.io -x -f png -e \
     -o diagrams/foo.drawio.png /tmp/foo.drawio
   ```
3. Delete the temp `.drawio`. Add a README entry pointing at the new PNG.

### Editing an existing diagram

1. Extract the embedded XML from the PNG to a temp path:
   ```sh
   /Applications/draw.io.app/Contents/MacOS/draw.io -x -f xml \
     -o /tmp/foo.drawio diagrams/foo.drawio.png
   ```
2. Edit the temp XML.
3. Re-export over the original PNG using the export command above. Delete the temp file.

### CLI flags

`-x` export · `-f png|xml` format · `-e` embed source (PNG only) · `-o` output path. The transient `SharedImageManager` GPU errors on stderr are harmless Electron noise; success is the final `input -> output` line.

