# Requirements: fixing the unit-test findings and coverage gaps (OUTSTANDING)

Status: **requirements only, not ready to start.** Do not run until Nick gives the go.

Prerequisite: the 2026-11-04 batch has landed and been through the regression pass. That batch is the
gateway routing fix, the end-of-day and index fixes, the query-scaling, MCP and gateway fixes
including `.kxgw.queryThen`, and the launcher fixes. This work edits files those agents own
(`core/utils/*`, `components/*/src/*`, `component.q` manifests). Starting earlier would collide.

Source of the findings: the "Runtime findings" table in `reports/2026-10-30-contract-unit.md`, found
by the unit layer written on 2026-11-04. Each finding is already pinned in its suite as a
`.ut.skip` (the intended behaviour) plus a `(Xn repro)` assertion of the current behaviour.

## 1. How this work is verified

For every finding F, "done" means all of:
1. the `(F repro)` assertion is changed to assert the fixed behaviour;
2. the matching `.ut.skip` becomes a real assertion;
3. a new assertion for any boundary the fix touches (below);
4. `q tests/unit/run-unit.q -q` shows 0 failed and 0 errors, and the skip count drops by
   the number of findings fixed;
5. the e2e harness that covers the file still gives its last counts (core 55/55, the component suites as
   recorded by the regression pass, not the numbers from before the batch).

## 2. Findings with user-visible effect (fix first)

| Id | File | Requirement | Boundary tests to add | Risk |
|---|---|---|---|---|
| G1 | `core/utils/catalog-gen.q` | A schema directory with exactly one non-staging table must produce a valid `.catalog.placement` (`enlist` the single row before `flip`). The output must load and pass `.catalog.validate`. | 0 tables, 1 table, 2 tables; 1 table plus a staging table | Low |
| G2 | `components/gpu/src/hdb-gpu-ext.q` `.hdb.cuvs.i.envB` | `CUVS_SEARCH_PERSISTENT=1` (and `CUVS_ENABLE`) must enable the setting. `getenv` returns a char vector, so compare with a vector (`"1"~` on `enlist`/first, or match on the string). Audit every `getenv` comparison in components for the same atom-vs-vector pattern. | values `"1"`, `"0"`, empty and unset against the default | Low |
| G3 | `components/gpu/src/hdb-gpu-ext.q` `.hdb.cuvs.normalize` | Without `kx.cuvs`, the q fallback must compute the normalisation. The trap handler receives the error text, so the fallback must be tried by an explicit check or a handler that ignores its argument. | known vectors `(3 4e;0 2e)` give unit rows. A zero vector gives a defined result (no divide-by-zero crash) | Medium: GPU path stays unexercised on this Mac; the Linux host must rerun |
| M1 | every `components/*/component.q` | **Decision needed (D1 below).** Manifests are readable by sed and Python, but not by `\l`. | whichever form is chosen, `tests/test_components.py`, `launch.sh` and the unit manifests suite all parse every manifest | Medium: touches all 10 manifests and two parsers |
| Q3 | `components/query-api/src/api.q` `.api.meta` | `.api.meta (::)` must return the documented result. Replace the non-short-circuit `and` over `key params` with a nested conditional. | `(::)`, `()!()`, `enlist[`table]!enlist `x`, an unknown table | Low |
| Q4 | `components/query-api/src/api-cmp.q` `.api.compareWindows` | Must consult `.catalog.allowed` exactly as `.api.query` does: an hdb-only table sent to `rdb` is rejected with the same error text, not dispatched. | allowed and disallowed tier per role, `all`; same error as `.api.query` | Medium: a behaviour change for callers who relied on the loose check |

## 3. Robustness gaps (fix second)

| Id | File | Requirement |
|---|---|---|
| Q1 | `api.q` `.api.i.resolveFnNames` | An unresolved function name must be dropped (or fail startup with the name, see D2), not kept as a string. |
| Q2 | `api.q` `.api.i.nsFns` | Exclude the `::` entry from the namespace allowlist. |
| R1 | `core/utils/rest.q` `.restgw.requireDate` | A string or list input returns the BAD_REQUEST error, not `'type`. |
| R2 | `core/utils/rest.q` `.restgw.i.ph` | A 500 whose JSON `details` is not a string must not make the rewrite handler itself signal. |
| R3 | `components/query-scaling/src/rest-gw.q` `.restgw.tag` | A char-atom reason must not signal. |
| B1 | `components/batch-ingest/src/batch.q` `.batch.applyColMap` | A `-colMap` source column missing from the file stops the loader with an error that names the column and lists the file's columns. |
| D1 | `components/doc-ingest/src/ingest.q` `.ingest.lf` | Parse numeric text to a number (not a per-character ASCII cast); non-numeric text returns null. |
| D2 | `ingest.q` `.ingest.mval` | A string-keyed metadata dict reads back its value. |
| D3 | `ingest.q` `.ingest.sf` / `.ingest.lf` | A non-dict argument returns `""` / `0N`. |

Common pattern behind most of these: `and`/`or` over arguments that are not short-circuit in q, and
char atom vs char vector. For each fix, grep the whole tree for the same expression shape
(`(99h=type d) and`, `10h=type` with `like`, `"x"~getenv`) and fix or list the other hits in the
report. The sweep is part of the requirement, not optional.

## 4. Coverage gaps (the unit layer's "not unit-tested" list)

These have no pure surface today. Requirements, in priority order:

1. **`components/dual-mode/src/hdb-ext.q` index build and search.** Add a suite with a small in-memory
   corpus: index build, persist, reload, the stale-index rebuild decision (the end-of-day fix that
   refuses to overwrite a good index with an empty one), `.hdb.search`/`searchTokens` result shape. Needs `kx.ai`.
   Skip with `.ut.skip` where it is absent.
2. **`components/doc-ingest` insert and search.** Suite over the in-process collection store: insert,
   duplicate id, dimension mismatch, unknown collection, search ordering.
3. **`components/query-scaling/src/{qp,qr}.q`.** Beyond routing-test.q: QR queueing, worker
   selection, `.qr.targetRequires`, timeout and requeue logic against stubbed handles.
4. **`core/src/{rdb,hdb,rte,fh,u,tick}.q` process bodies.** Extract pure helpers where it is cheap (the
   partition-fill and TP-reconnect decisions already have suites from the end-of-day fix). Leave
   process-level behaviour to the e2e suites.
5. **kx.test-native path.** Run the suites on a host that has `kx.test` installed (the Linux host, if
   it ships it), so the shim and the native backend are compared. Today the native path is unexecuted.
6. **The `unit` CI job.** Run it once on a real runner tagged `kdbx` with `KDBX_RUNNER=1` and a licence.
   Record the first run in the report.
7. **Step 1 e2e proofs** box in `reports/2026-10-30-contract-unit.md` is still unticked. Tick it from the
   regression pass results.

## 5. Decisions needed from Nick before building

- **D1 (M1) manifest format.** (a) Keep the manifests as sed/Python-readable data and document that
  `\l` doesn't work; update the template's "pure data" comment. Or (b) make them valid q:
  `` `$"batch-ingest" `` / `` enlist `$"query-api" ``, and update `launch.sh` and
  `tests/test_components.py` to parse that form. Recommendation: (a). Nothing loads manifests in q, and
  (b) touches all 10 files and two parsers for no user benefit. If a q-side loader is ever wanted
  (the interview skill or a catalog tool), revisit then.
- **D2 (Q1) unresolved function names.** An unresolved name in the qsql allowlist: silently drop,
  or fail startup? Recommendation: drop and log a warning with the name, because a missing
  optional module shouldn't stop the GW.
- **D3 (Q4)** Is the stricter `compareWindows` check acceptable as a behaviour change? Recommendation: yes.
  It brings it in line with `.api.query`, and the old behaviour only produced an error from the wrong tier.
- **D4 (coverage).** Should coverage item 3 (qp/qr) and item 4 (extracting helpers from core process
  bodies) be in this work, or stay as backlog? Recommendation: items 1 and 2 in, items 3 and 4 later,
  since 4 edits core source for test seams.

## 6. Plan and estimate

One development agent (fable) fixes sections 2 and 3 in a single pass, since the changes are small, spread
across files, and share the sweep. A second agent (opus) runs the regression pass: unit suite, contract
tests, core and component harnesses, one Linux rerun for G2 and G3. Coverage items 1, 2 and 6 go in a
third step if D4 says so. Expect 3 hours of agent time for the fixes, and the regression pass on top.

## 7. Acceptance

- All 15 findings fixed, with the repro assertions flipped and skips converted.
- Sweep results listed: every other hit of the same expression shape fixed or recorded.
- `q tests/unit/run-unit.q -q` clean, `python3 -m unittest discover -s tests` clean.
- Harness counts equal to or above the regression pass baseline; Linux rerun recorded.
- `reports/2026-11-04-unit-findings-fix.md` written, and an IMPLEMENTATION.md progress entry.
