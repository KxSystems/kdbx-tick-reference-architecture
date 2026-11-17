# Unit-findings fix, 2026-11-17

Hand-back of the `fable` development agent (brief: `reports/2026-11-04-unit-findings-requirements.md`; decisions D1(a) manifests stay data, D2 drop and warn, D3 stricter `compareWindows` accepted, D4 coverage items 3 and 4 out). Saved by the delegating session; the agent's claims are not independently verified except where marked. No commit or push; the dual-mode reference and bmo-ai were not touched.

## 1. Per finding

Each finding was re-verified against the current tree first. "Already fixed" means round 3 (uncommitted) had fixed it and the suites already assert the fixed behaviour.

| Id | Before | Change | Tests |
|---|---|---|---|
| G1 `catalog-gen.q` | open: one table gave a wrong `flip`; a dir with no table emitted an empty catalog, exit 0 | `flip enlist (` for one table; `symList` helper; 0 tables prints `no tables defined in <dir>` and exits 2 | `catalog-gen-test.q` 24 to 32: one table, one plus staging, two, zero; generated file loads and validates |
| G2 `envB` | already fixed (`1=first "J"$v`) | none | `api-ext-test.q` |
| G3 `normalize` | already fixed (trapped module lookup, q fallback) | none | `api-ext-test.q` |
| M1 manifests | open by design | D1(a): `_template/component.q` header says "pure data, not loadable q", names the readers, forbids `\l` | `manifests-test.q` 172 to 174: `\l` signalling asserted as documented; `launch.sh` `ra_manifest_field` agrees with the suite's parse for all 10 manifests |
| Q3 `.api.meta (::)` | already fixed | none | `query-build-test.q` |
| Q4 `compareWindows` | already fixed (`.catalog.allowed`) | none | `query-build-test.q` |
| Q1 `resolveFnNames` | open | trap handler drops the name and logs `qsql allowlist: dropping unresolved function name` | `qsql-check-test.q` |
| Q2 `nsFns` | open: `::` entry on the allowlist | excludes the empty-symbol key | `qsql-check-test.q` |
| R1 R2 R3 REST | already fixed | none | `rest-test.q`, `rest-tag-test.q` |
| B1 `applyColMap` | open: `'length` | `.batch.colMapMissing`; error names the missing column and the data columns; the header step does the same check and exits 1 | `batch-helpers-test.q` 60 to 63; live: bad `-colMap` exits 1 with the file's columns, good one loads 1,228 rows |
| D1 `.ingest.lf` | open: per-character ASCII cast | `.ingest.i.parseLong`; non-numeric gives 0N | `coerce-test.q` |
| D2 `.ingest.mval` | open | string-keyed dict reads back | `coerce-test.q` |
| D3 `.ingest.sf`/`lf` | open | nested-if guards, non-dict gives `""` / 0N | `coerce-test.q` |

Skips on the pre-existing suites: 9 to 4.

## 2. Sweep (whole tree, comments excluded)

- Shape A (`(99h=type x) and <expr that can signal>`): fixed `ingest.q` lines 120, 124 (D3), 283 (`.rag.search` signalled instead of returning `.rag.emptyHit` after a failed GW call) and 295. Safe, no change: `ingest.q:347`, `api.q:246,254,338,618,867`, `batch.q:368`. **Latent, not fixed (not in this agent's files):** `components/dual-mode/src/hdb-ext.q:248,281` (`cols` on a non-table). `ai_utilities.q` (about 40 hits) is out of scope with the held replacement. Test-only hits are noise: a wrong type records an evaluation error, never a false pass.
- Shape B (`10h=type` with `like`): no product hits remain.
- Shape C (getenv against a char atom): none in product code.
- Shape D (flip of a single row): only `catalog-gen.q` (fixed); `ai_utilities.q:2605` listed.

## 3. Files changed

`core/utils/catalog-gen.q`, `components/query-api/src/api.q`, `components/batch-ingest/src/batch.q`, `components/doc-ingest/src/ingest.q`, `components/_template/component.q` (comment), tests `catalog-gen-test.q`, `manifests-test.q`, `qsql-check-test.q`, `batch-helpers-test.q`, `coerce-test.q`, and five rows of `tests/unit/README.md`.

## 4. Counts (agent's runs)

Unit: 35 suites at its last run; its five suites green (32, 174, 63, 101 with 1 skip, 102); the only reds were in the other agent's `hdb-index-test.q`, mid-edit. unittest 37/37. Private-copy harnesses: core 83, query-api 86 plain and scaled, batch 57, doc-ingest 79/79, dual-mode 85, query-scaling 98, gpu 50 (macOS, `RA_SKIP_MODULE_CHECK=1`).

## 5. Live Linux re-probes for G2 and G3 (after the regression agent's pre-fix record)

G2: with `CUVS_SEARCH_PERSISTENT=1`, `CUVS_ENABLE=1` and `-cuvsServe 1`, on the HDB: `.hdb.cuvs.i.envB[`CUVS_SEARCH_PERSISTENT;0b]` expects `1b`; `.hdb.cuvs.searchDefaults` expects a `persistent` key at `1b`; a `.api.searchVec` through the gpu target succeeds. G3: with kx.cuvs resident `.hdb.cuvs.normalize (3 4e;0 2e)` expects `(0.6 0.8e;0 1e)`, and the build log has no "normalize did not produce unit-norm rows".

## 6. Doc text to integrate (not applied by the agent)

CONTRIBUTING.md:24 manifest line; ARCHITECTURE.md section 5.1 note that the manifest is data and is never loaded with `\l`; the tests/unit/README "Pinned runtime gaps" paragraph; the IMPLEMENTATION.md progress entry; final suite totals.

## 7. Unverified

GPU paths for G2 and G3 (no CUDA on macOS). D1's `"3.0"` giving 3 is the agent's choice for "numeric text". The core harness allocates its own free ports, so the agent's private-copy runs did not use its assigned range.
