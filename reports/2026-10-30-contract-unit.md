# Contract versioning and kx.test unit layer — 2026-10-30

Implements reports/2026-10-28-torqx-alignment.md §3.2 and §6 steps 1–2, minus kdbx-modules /
`di.*` / modules.lock / depcheck (decision: only KDB-X-shipped `kx.*` modules may be declared as
dependencies, plus `kx.gpu` / `kx.cuvs` for the gpu component).

Status: IN PROGRESS (checkpointed after every sub-step).

## kx.test availability

`use`kx.test` → `"notfound: kx.test"` on this macOS host (KDB-X 5.0 2026.01.22, modules under
`~/.kx/mod/kx`: ai, datagen, kurl, log, objstor, pq, taq, …; no `test/` dir, no `test.q_`).
The runner therefore implements the §6.2 "standard wrapper" API (`.ut.*`) itself and uses it
when kx.test is absent; kx.test, when installed, is loaded as `.test` and its assertions /
mocks are available to suites. The kx.test-native path is NOT EXECUTED here.

## Step 1 — version the contract

- [x] core/VERSION = 1.0.0
- [x] .ra.coreVersion in core/utils/main.q (after .ra.fatal; fatal if core/VERSION is missing)
- [x] .comp.version:"0.1.0" / .comp.core:"1.0.0" / .comp.modules in all 10 manifests (_template + 9).
  Modules derived by grepping `use`kx.` in runtime sources: dual-mode `kx.ai; gpu `kx.cuvs`kx.gpu;
  query-scaling `kx.rest (rest-gw.q); every other component `symbol$() (core itself loads kx.log, kx.rest)
- [x] tests/test_components.py: +test_contract_version_fields (semver, core major, kx.* only, template included)
  +test_modules_match_sources (every `use`kx.* in src is declared). unittest discover: 8/8 -> 10/10
- [x] launch.sh: ra_core_version / ra_semver_major / ra_is_semver / ra_module_roots / ra_module_present /
  ra_check_component_contract, called from ra_add_component before requires are resolved. RA_SKIP_MODULE_CHECK=1 honoured.
  NOTE: on a host without kx.cuvs/kx.gpu (this mac) `-c gpu` / `-c all` now refuse to start unless RA_SKIP_MODULE_CHECK=1
- [x] docs: components/_template/component.q header, components/README.md 'Contract version', ARCHITECTURE.md §5.1
- [x] negative check (query-api manifest temporarily set to .comp.core:"2.0.0", then reverted — grep confirms "1.0.0"):

```
$ ./core/scripts/startup.sh -c query-api   (with .comp.core:"2.0.0")
Component query-api requires core 2.0.0 (major 2) but this core is 1.0.0 (major 1): contract mismatch, refusing to start
exit code: 1
```
  No q process was started (the check runs in ra_resolve_components, before ra_env_compose).
  Module check on this host: `ra_check_component_contract gpu` -> "Component gpu needs KDB-X module kx.cuvs but
  no cuvs/ directory or cuvs.* file exists under: ~/.kx/mod/kx ~/q/mod/kx ... RA_SKIP_MODULE_CHECK=1 ..." (exit 1);
  passes with RA_SKIP_MODULE_CHECK=1; dual-mode (kx.ai), query-scaling (kx.rest) pass.
- [x] e2e proofs (core, query-api) — done after the fact: `reports/2026-11-05-final-regression.md` (core 69/69
  macOS, 67–69/69 Linux pending N1; query-api 60/60 plain and `--scaled` on both; every other harness at
  baseline) and `reports/2026-11-16-round-report.md` (N1 fixed: core 75/75 ×5 macOS, Linux at or above
  baseline; oracle 158/158). Ticked 2026-11-16.

## Step 2 — unit layer (2026-11-04)

- [x] tests/unit/run-unit.q — verified end to end and fixed. Every CLI mode exercised: all
  suites, `-suite <filter>`, `-timeout 3`, `-junit <path>`, from another cwd with `RA_HOME`,
  plus a deliberately failing and a deliberately hanging throwaway suite (deleted afterwards):

  ```
  $ q tests/unit/run-unit.q -timeout 3 -q            (with zzfail-test.q / zzhang-test.q present)
    components/batch-ingest/tests/unit/cellparsers-test.q  16 assertions, 0 failed, 0 errors ...
    tests/unit/zzfail-test.q                                7 assertions, 3 failed, 1 errors, 1 skipped
    tests/unit/zzhang-test.q                                1 assertions, 0 failed, 1 errors  (3000 ms)
    [timeout] tests/unit/zzhang-test.q :: <timeout> — exceeded 3s budget, killed
  run-unit: 24 assertions in 3 suite(s): 16 passed, 4 failed, 3 errors/timeouts, 1 skipped — FAIL
  exit=1; no hung child left (pgrep); junit.xml well-formed (python xml.dom.minidom)
  $ q tests/unit/run-unit.q -suite nosuch -q   -> "no suites found matching nosuch", exit=2
  ```

  Runner defects found and fixed (as shipped it could not run a single assertion):
  1. `setenv[`LOG_FILE;"0"]` — char atom to setenv, 'type at start-up.
  2. `system"q ..."` — a system string whose first token is `q` is intercepted by q as one of
     its own `\` commands: the child started but its pid was never captured ('type). Fixed
     with an `env ` prefix; the q binary is now `first .z.X` (works when q is not on PATH).
  3. `.ut.i.alive`: `"0"~first system ...` compares a char atom to a 1-char string, always
     0b — the parent never waited for the child ("child q wrote no report"), the timeout
     never fired and the hung child was left running. Fixed with `enlist "0"`.
  4. `.ut.i.rec`: `upsert` of a plain list of strings is taken as COLUMNS ('length), so no
     assertion was ever recorded. Fixed by upserting a dictionary row.
  5. JUnit: `.ut.i.case each t, enlist "</testsuite>"` bound right-to-left (the closing tag was
     fed to .ut.i.case); the `<testsuite>` line was not enlisted (chars razed into the lines);
     `string value c` on mixed counts; counts rendered as `4i`. All fixed; the XML is validated
     in the runner proof above.
  6. `.ut.eq` used `@[f;(r;e);..]` for a two-argument lambda — every `.ut.eq` failed with
     "predicate error". Fixed with `.`.
  7. `.ut.err` with the pattern `"*"` (a char atom) signalled 'type inside `like`. Patterns are
     promoted with `(),`.
  8. A failing `use`kx.test` prints every path it tried; the runner now checks the module roots
     on disk first (as launch.sh's `ra_module_roots`), so the summary line stays clean.

  Added to the runner (backwards compatible — the other agent's two suites run unchanged):
  `.ut.like[s;pat]` (glob that survives q `like`'s 'nyi on `a*b*c`, used by `.ut.err`),
  `.ut.loadDefs[file;names]` (load named top-level definitions from a process script),
  `.ut.tmpdir[]`, `.ut.home`, child `cd $RA_HOME`, `-timeout`/`-junit` as before.
- [x] suites — 21 written here (+ the pre-existing cellparsers, extended for a char-atom test
  bug, + the routing work's gw-dispatch and routing suites) = 23 suites, 1113 assertions:

  ```
  $ time q tests/unit/run-unit.q -q
  run-unit: 23 suite(s), 120s budget each, kx.test not installed (.ut shim only)
    ... (per-suite lines; the table with counts is in tests/unit/README.md)
  run-unit: 1113 assertions in 23 suite(s): 1099 passed, 0 failed, 0 errors/timeouts, 14 skipped — PASS
  4.457s wall, exit=0
  ```

  Core: catalog (51), catalog-gen (24), hooks-timer (14), main (46, loads main.q for real
  with kx.log), manifests (172), metrics (58), rest (28), tls (23). Components: batch-ingest
  batch-helpers (60) / hdbwrite (23) / cellparsers (16); doc-ingest coerce (74); dual-mode
  catalog-ext (35) / search-params (65, both SEARCH_PARAM_MODE values); gpu api-ext (45, GPU
  paths skipped); intraday-writedown catalog-ext (15) / writedown (56: flush, EOD merge, IDB
  reload on a scratch HDB); mcp manifest (18); query-api qsql-check (70) / query-build (139,
  built parse trees executed in-process); query-scaling rest-tag (13). The 14 skips are
  GPU/module/IPC-bound behaviour and the pinned runtime findings below; each skip names its reason.
- [x] tests/unit/README.md — running, layout, writing a suite, the `.ut` API, stubbing patterns,
  pitfalls, pinned gaps, kx.test-native path, unit vs e2e, CI gating, the suite table.
- [x] .gitlab-ci.yml — `test` stage: `contract` (python:3.12-slim, `unittest discover -s tests`,
  every push/MR) and `unit` (`q tests/unit/run-unit.q -q`, JUnit report + results artifact,
  tag `kdbx`, present only when `$KDBX_RUNNER == "1"`; licence via runner install or
  `KDB_LICENSE_B64` -> `$QLIC/kc.lic`). `pages` unchanged. `python3 -c "import yaml ..."` parses.
- [x] `python3 -m unittest discover -s tests` — 35/35 OK (baseline 10 at the start of the
  session; the routing work added the rest; one failure caused by a `dual-mode/tests/` string
  in a suite comment was fixed on this side).

## Runtime findings (not fixed here — runtime sources are out of scope for this work)

Each is pinned in the named suite as a `.ut.skip` (the intended behaviour) plus a `(Xn repro)`
assertion of the current behaviour, so the fix flips a visible line.

| Id | Where | Finding | Repro |
| --- | --- | --- | --- |
| G1 | `core/utils/catalog-gen.q` | A schema dir with ONE non-staging table produces `.catalog.placement:(!) . flip ((`only; `rdb`hdb));` — the single row is flipped itself, giving `` `only`rdb!`only`hdb ``, which `.catalog.validate` rejects ("unknown tier for table(s) only"). Needs `enlist` around a single row. | `q core/utils/catalog-gen.q -schemaDir <dir with one table.q>`, load the output: `key .catalog.placement` is `` `only`rdb `` |
| G2 | `components/gpu/src/hdb-gpu-ext.q` `.hdb.cuvs.i.envB` | `"1"~v` compares a char atom to getenv's char vector: always 0b, so `CUVS_SEARCH_PERSISTENT=1` can never enable persistence (the atom-vs-vector trap the same file warns about for CUVS_ENABLE). | `setenv[`X;enlist "1"]; .hdb.cuvs.i.envB[`X;1b]` -> 0b |
| G3 | `components/gpu/src/hdb-gpu-ext.q` `.hdb.cuvs.normalize` | `@[{.cuvs.cagra.normalize x}; m; {[x] "e"$x%'sqrt sum each x*x}]` — the trap handler receives the error TEXT, so the q fallback runs on a string and signals 'type; the CPU path never executes. | without kx.cuvs: `.hdb.cuvs.normalize (3 4e;0 2e)` -> 'type |
| M1 | every `components/*/component.q` | `.comp.name:`batch-ingest;` / `enlist `query-api` are not valid q (`` `batch `` minus `ingest`): the manifests are readable by sed/Python only, never with `\l`. Either document that (the template says "pure data") or write `` `$"batch-ingest" `` and teach launch.sh/test_components.py the form. | `q -c "system\"l components/batch-ingest/component.q\""` -> 'ingest |
| Q3 | `components/query-api/src/api.q` `.api.meta` | Documented to accept `(::)`, but `hasT:(99h=type params) and `table in key params` is not short-circuit: `key (::)` signals 'type. | `.api.meta (::)` -> 'type (`()!()` works) |
| Q4 | `components/query-api/src/api-cmp.q` `.api.compareWindows` | Never consults `.catalog.allowed`, unlike `.api.query`: an hdb-only table is dispatched to the rdb and fails there. | compareWindows on `content` with target `rdb` -> dispatched |
| Q1 | `api.q` `.api.i.resolveFnNames` | `@[value;x;::]` hands the error text to `::`, so an unresolved name survives as a string on `.api.qsqlAllowedFns` (harmless: a string matches no node; the `where not (::)~/:` filter is a no-op). | `.api.i.resolveFnNames ("count";"nope")` -> `(count;"nope")` |
| Q2 | `api.q` `.api.i.nsFns` | A namespace dictionary's empty-symbol entry is `::` (101h) and is counted as a function, so `::` is allowlisted. Harmless today. | `count .api.i.nsFns enlist `.func` is one more than the functions defined |
| R1 | `core/utils/rest.q` `.restgw.requireDate` | `(not -14h=type d) or null d` evaluates `null d` on a vector: a string or list signals 'type, not the BAD_REQUEST error. Unreachable through kx.rest (typed parameter). | `.restgw.requireDate "2026.04.01"` -> 'type |
| R2 | `core/utils/rest.q` `.restgw.i.ph` | `(10h=type d) and d like ...` is not short-circuit: a 500 whose JSON `details` is not a string makes the rewrite handler itself signal 'type. kx.rest always emits a string there. | stub `.z.ph` returning `.j.j `code`details!("500";42)` -> 'type |
| R3 | `components/query-scaling/src/rest-gw.q` `.restgw.tag` | A one-char reason (char atom) passes the type test and then `like` signals. Error texts are never one char. | `.restgw.tag "x"` -> 'type |
| B1 | `components/batch-ingest/src/batch.q` `.batch.applyColMap` | A `-colMap` source column absent from the file: `c?first m` is `count c` and the amend signals 'length — the loader dies with a bare q error instead of naming the column. | `COL_MAP:enlist (`Nope;`x); .batch.applyColMap t` -> 'length |
| D1 | `components/doc-ingest/src/ingest.q` `.ingest.lf` | `"j"$` on text is a per-character ASCII cast: `"3"` reads as 51, `"many"` as `109 97 110 121`. JSON numbers arrive as floats, so the normal path is fine. | `.ingest.lf[(enlist `page_number)!enlist "many"; `page_number]` |
| D2 | `ingest.q` `.ingest.mval` | The "string key" fallback re-casts the key to a symbol and looks that up again, so a string-keyed metadata dict always reads as "". | `.ingest.mval[(enlist "source")!enlist "{}"; `source]` -> "" |
| D3 | `ingest.q` `.ingest.sf` / `.ingest.lf` | `if[not (99h=type d) and f in key d; ...]` is not short-circuit: a non-dict atom reaches `key d` and signals 'type instead of returning "" / 0N. | `.ingest.lf[3;`page_number]` -> 'type |

Suite-side: the model suite `cellparsers-test.q` asserted `.batch.parse.floats "7"` — a char
atom, which `vs` rejects; a one-char CSV cell is a 1-char string, so the assertion now uses
`enlist "7"` (one of several char-atom traps collected in the README's pitfalls list).

## Files changed

- `tests/unit/run-unit.q` — the eight fixes and the additions above (CLI and suite format unchanged)
- `tests/unit/README.md` — new
- `tests/unit/fixtures/main-cases.q` — new (the main.q assertions; loaded by main-test.q)
- `tests/unit/{catalog,catalog-gen,hooks-timer,main,manifests,metrics,rest,tls}-test.q` — new
- `components/batch-ingest/tests/unit/{batch-helpers,hdbwrite}-test.q` — new; `cellparsers-test.q` — one assertion fixed
- `components/doc-ingest/tests/unit/coerce-test.q` — new
- `components/dual-mode/tests/unit/{catalog-ext,search-params}-test.q` — new
- `components/gpu/tests/unit/api-ext-test.q` — new
- `components/intraday-writedown/tests/unit/{catalog-ext,writedown}-test.q` — new
- `components/mcp/tests/unit/manifest-test.q` — new
- `components/query-api/tests/unit/{qsql-check,query-build}-test.q`, `api-stub.q` — new
- `components/query-scaling/tests/unit/rest-tag-test.q` — new (routing-test.q belongs to the routing work)
- `.gitlab-ci.yml` — `test` stage (`contract`, `unit`); `pages` unchanged
- `reports/2026-10-30-contract-unit.md`, `IMPLEMENTATION.md` (progress log) — this entry

Not touched: `core/src`, `core/utils`, `components/*/src`, `components/*/utils`,
`tests/test_components.py`, `tests/unit/gw-dispatch-test.q`, `components/query-scaling/tests/unit/routing-test.q`.

## Open items

- Step 1 "e2e proofs (core, query-api)" is still unticked above (that run belongs to the Step 1 session).
- The 15 runtime findings above: G1, G2 and G3 are bugs with user-visible effect (one-table
  deployments, GPU persistence setting, CPU normalise fallback); the rest are robustness gaps.
  Fixing each flips the matching `(Xn repro)` assertion and lets the `.ut.skip` beside it become
  a real assertion.
- The `unit` CI job has not run on a real GitLab runner yet: it needs a runner tagged `kdbx`
  with KDB-X and a licence, and `KDBX_RUNNER=1` set on the project. The YAML parses and the
  command it runs is the one proved above.
- kx.test-native path (`.test.mock`, native assertions) is still not executed anywhere; the
  shim is the only backend on the macOS hosts.
- Not unit-tested here (no pure surface, or needs a peer): `core/src/{tick,rdb,hdb,rte,fh,u}.q`
  process bodies, `components/query-scaling/src/{qp,qr}.q` beyond what routing-test.q covers,
  `components/dual-mode/src/hdb-ext.q` index build/search, `components/doc-ingest` insert/search,
  the `deploy` component (no q). These stay with the e2e suites.

