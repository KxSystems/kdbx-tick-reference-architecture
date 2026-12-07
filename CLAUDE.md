# CLAUDE.md

Guide for AI coding assistants working in this repository.

## What this repository is

A KDB-X tick reference architecture: one hardened core (tickerplant, RDB, HDB, feed handler, real-time
engine, gateway) and self-contained components that attach to it at start-up with `-c`. The core
contract version is in `core/VERSION` (1.5.0).

Read in this order: [README.md](README.md) (what it is), [OPERATIONS.md](OPERATIONS.md) (run and
configure it), [ARCHITECTURE.md](ARCHITECTURE.md) (the design and the component contract),
[CONTRIBUTING.md](CONTRIBUTING.md) (add a component, change the core, test).

## Layout

- [core/](core/README.md): the tick stack. `src/` holds one file per process, `utils/` the code every
  process loads through `utils/main.q`, `scripts/` the lifecycle scripts over `scripts/lib/launch.sh`,
  `tests/` the core e2e harness.
- [components/](components/README.md): one directory per component, each with `component.q`
  (manifest), `component.env` (defaults), `src/`, `scripts/hooks.sh`, `tests/`, `README.md` and
  `arch/fragment.drawio`. Attachable: `intraday-writedown`, `query-scaling`, `query-api`,
  `batch-ingest`, `dual-mode`, `doc-ingest`, `gpu`, `mcp`. `deploy` is packaging (Docker, Compose,
  Helm, Terraform) and is not attachable. `_template` is the skeleton to copy.
- `config/catalog.q`: the deployment catalog, the default `CATALOG_FILE`. It places every table on its
  tiers; every process validates it against the schema at start.
- [samples/](samples/README.md): schemas, analytics, enrichments, sample data and `env/core.env`, the
  defaults under every env file.
- [tests/](tests/unit/README.md): contract tests (`test_*.py`), the q unit runner (`unit/`), the oracle
  ([tests/oracle/](tests/oracle/README.md)), the CI wrappers (`ci/`) and the UTC-midnight drivers
  (`live/`).
- [arch/](arch/STYLE.md): the architecture diagrams and the composer that generates them.
- `scripts/`, `mkdocs.yml`, `requirements-docs.txt`: the documentation site. `docs/` is generated and
  ignored.
- `.gitlab-ci.yml`: the pipeline (CONTRIBUTING.md, "Continuous integration").

Ignored by Git: `app/` (runtime state: logs, tickerplant logs, HDB), `docs/`, `site/` and `public/`
(the generated site), the test result directories, and local working files such as agent reports
and assistant configuration (`.gitignore` lists them).

## Run it

```bash
./core/scripts/startup.sh                                   # core only, shipped defaults (ports 5010-5014, 5016)
./core/scripts/startup.sh -e .env -c intraday-writedown     # attach components; dependencies are added
./core/scripts/startup.sh -e .env -c all -m 2 -n            # dry run: validate and print, start nothing
./core/scripts/monitor.sh status -e .env
./core/scripts/restart.sh RDB -e .env
./core/scripts/shutdown.sh -e .env
```

`-c all` includes `gpu`, so it is refused on a host without the `kx.cuvs` and `kx.gpu` modules
(macOS, for one) unless `RA_SKIP_MODULE_CHECK=1` is set; the dry run makes the same check.

`-e` names a file of plain `export X=value` lines. `samples/env/core.env` and each attached
component's `component.env` supply every default the file leaves out.

## Test it

```bash
python3 -m unittest discover -s tests            # contract tests, Python only
q tests/unit/run-unit.q -q                       # q unit layer, no stack
python3 core/tests/run_e2e.py                    # core on a disposable stack
python3 components/<name>/tests/run_e2e.py       # core + one component
python3 tests/oracle/run_oracle.py --with-mcp    # the fully composed stack
python3 tests/ci/run_suite.py --list             # the suites CI runs
./scripts/gen-docs-symlinks.sh && mkdocs build --strict
```

Each harness starts its own stack on free ports in a temporary directory and stops it. Run harnesses
one after another, never two at once on a host.

## Rules that keep the contract

- A component attaches only through the core hooks (CONTRIBUTING.md §1.1) and never edits a file under
  `core/`. A core change follows CONTRIBUTING.md §9, including the `core/VERSION` bump.
- A process bootstraps through `core/utils/main.q`. Never assign `.z.ts`, `.z.pc` or `.z.exit`; use
  `.timer.funcs` and `.hooks.pc`.
- Every write to an HDB partition goes through `core/utils/part.q`. Each partitioned table has one
  owning writer role, claimed with `.catalog.claim` (CONTRIBUTING.md §4.1).
- The manifest is data read by `sed` and by the tests: one definition per line, no expressions.
- Lifecycle scripts are Bash 3.2 and portable between BSD and GNU tools. They find processes by
  `-procName`, checkout path and port, and never kill by pattern.
- Entry points and gateway targets return `` `error`msg!(text;"") `` dictionaries; they do not signal.
- Don't weaken a test to make it pass.
- Work in this repository only. A checkout of the dual-mode reference architecture on the same
  host is read-only: the oracle compares against the results it recorded for itself.
- Nothing is committed or pushed without the owner's go.

## Diagrams

Diagrams are generated, never hand-edited. Change a component's `arch/fragment.drawio` or
`arch/base/core.drawio`, then run `./arch/compose.sh -c <name>` or `./arch/compose.sh --all 2`. Each
component README embeds `arch/<name>.drawio.png`; the core README embeds `arch/core.drawio.png`. The
conventions are in [arch/STYLE.md](arch/STYLE.md); the `kdb-arch-style` skill applies them when it is
installed.

## Working with agents

Batches of work are delegated: one session plans, briefs and integrates, and agents make the changes
and run the tests. The model roles, the rules every agent follows, the brief and hand-back formats,
the port ranges and the list of work that needs the owner's go are in [AGENT.md](AGENT.md).
