# CLAUDE.md

Project notes for AI assistants working in this repo.

## Repo purpose

Shared collection of architecture diagrams and technical documents. The committed artifact for every diagram is a `.drawio.png` — a PNG with the draw.io XML embedded in a metadata chunk, so a single file is both the rendered preview and the editable source.

## Layout

- [arch/](arch/) — architecture diagrams (`.drawio.png` files), one per architecture variant
- [tick/](tick/) — base tick stack (TP / RDB / HDB / FH / RTE / GW); simplest reference pattern
- [tick-x/](tick-x/) — adds intraday writedown: RDB writes int-partitions, IDB serves them, CHAINED_RDB serves queries
- [samples/](samples/) — shared schemas, analytics, sample data, sample env
- [README.md](README.md) — top-level overview and per-variant entry points

Each architecture variant has its own `README.md` that embeds the matching `arch/<variant>.drawio.png`. When adding or modifying a diagram, also update the corresponding variant README to reference the new image.

## Diagrams

Use the `kdb-arch-style` skill for the drawing conventions. Repository-specific rules (the
composer `arch/compose.sh`, fragment format, stable base-cell ids, the PNG-only rule and its
exception for composed sources) are in [arch/STYLE.md](arch/STYLE.md). Diagrams are generated,
never hand-edited: change a fragment or `arch/base/core.drawio`, then run `./arch/compose.sh --all 2`.

## Architecture direction: core + pluggable components

As of 2026-10-14 the repository is pivoting from stacked variants (`tick/`, `tick-x/`,
and the separately maintained dual-mode level) to **one hardened core plus
self-contained pluggable components**. Read these before changing anything:

- [ARCHITECTURE.md](ARCHITECTURE.md) — the vision, the full inventory of what `tick-x/`
  adds to `tick/` and of every component in the dual-mode reference, the component
  contract (manifest, hooks, env fragments, self-containment rules), the composition
  matrix and the open decisions.
- [IMPLEMENTATION.md](IMPLEMENTATION.md) — the concrete, phased change list with the
  source file for every piece of code to extract, the core hooks to add, the hardening
  backports, the known defects (D1–D9) to fix during extraction, and the verification
  plan.

Working rules for this effort:

- Construction is preceded by the requirements interview: `.claude/skills/tickx-interview/`
  (`/tickx-interview`) interrogates the request one round at a time and emits the build brief
  (`-c` list, env fragment, catalog lines, harness commands, open items) that building starts
  from. Its first reference tree covers dual-mode search (`reference/dual-mode-search.md`).
- `~/Git/reference-architectures/dual-mode-reference-architecture` is read-only. It is the
  extraction source and the behavioural oracle for the fully composed stack. Never edit
  it, and never apply the cached D1–D9 patches there.
- `~/Git/delivery/bmo-ai` is never touched.
- Until Phase 3 of IMPLEMENTATION.md proves `core + intraday-writedown` reproduces
  `tick-x/`, keep `tick/` and `tick-x/` in place and runnable.
- Every component lives in `components/<name>/` with the same shape as the core
  (`README.md`, `src/`, `scripts/`, `tests/`, optional `utils/`, plus `component.q` and
  `component.env`). A component attaches only through the core hooks listed in
  ARCHITECTURE.md §5.2; it never edits a core file.
- Every phase ends with its e2e suite green on both macOS and Linux (Linux via
  `ssh nsansone@10.216.208.153`, VPN required).
- Each component ships its own `arch/<name>.drawio.png` in the sketch style above.
