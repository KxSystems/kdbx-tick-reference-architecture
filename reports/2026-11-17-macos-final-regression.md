# macOS final regression, 2026-11-17 (core 1.4.0)

Hand-back of the `opus` regression agent, saved by the delegating session. Claims are the agent's.

**Verdict: no regressions.** Every suite came in at its expected count on the first run; nothing was re-run. No product source was changed.

## Tested snapshot

Taken once at 14:02:29 EST at `/private/tmp/tickx-macfinal-1117` (left in place). Branch `architecture-decomposition-by-component`, HEAD `45ff1dcb7557fee54943ba556559e309a1c24081`, `git diff` sha256 `c4d97c1e...b7c692` (8,674 lines), `git status --porcelain` 159 entries, content hash over 534 files (excluding `reports/`, `app/`, `.git`, venvs, caches, results) `dfa9982a...974941`, `core/VERSION` 1.4.0. The checkout's hashes were unchanged after the run. The dual-mode reference repo's `git status` is clean. Run sequentially under one `caffeinate -i -s`, 14:03:43 to 14:26:32.

## Results

| Suite | Expected | Observed | Verdict |
|---|---|---|---|
| unit (EST, America/Los_Angeles, UTC) | 37 suites, 2232, 2227 passed, 0 failed, 5 skipped | same in all three | PASS |
| unittest | 37 | 37 OK | PASS |
| core e2e x3, plus LA and UTC | 83 | 83/83 each | PASS, not flaky |
| `run_sub_e2e.py` logging / noPersist | 53 / 49 | 53/53, 49/49 | PASS |
| query-scaling | 98 | 98/98 | PASS |
| routing core / scaled | 55 / 62 | 55/55, 62/62 | PASS |
| lifecycle | 35 | 35/35 | PASS |
| composition | 81 | 81/81 | PASS |
| intraday-writedown | 66 | 66/66 | PASS |
| batch-ingest | 57 | 57/57 | PASS |
| query-api plain / scaled | 86 / 86 | 86/86, 86/86 | PASS |
| dual-mode plain / strict / scaled | 85 / 85 / 88 | 85/85, 85/85, 88/88 | PASS |
| doc-ingest plain / scaled | 79 / 81 | 79/79, 81/81 | PASS |
| mcp plain / with dual-mode | 73 / 79 | 73/73, 79/79 | PASS |
| gpu (`RA_SKIP_MODULE_CHECK=1`) | 50 | 50/50 | PASS |
| oracle `--with-mcp` | 163 | 163/163 | PASS |
| 21-composition sweep | if a runner exists | not run | NOT RUN |

The 5 unit skips are one each in coerce, insert-search, dual-mode catalog-ext, gpu api-ext and writedown. Oracle detail: api-test 71/71 (1 skipped, `searchVecGpu` without gpu), ingest 19/19, qsql-security ALL PASS, e2e 140/140 (11 deliberate skips), rest 10/10 (2 skips), D1-D7 all pass, the MCP tool list is exactly the eight gated tools and its canned suite passed 38 cases. Process logs were scanned: no end-of-day save failure; every error-level line belongs to a deliberate negative case; the earlier ERROR at scaled start-up (F3) did not appear.

## Findings (none blocks; no product defects)

1. `tests/unit/README.md` per-suite rows were stale (writedown 88 to 98, tp-state-names 53 to 54, sub-test 102 to 103). **Fixed by the delegating session.**
2. Cosmetic: `core/src/rte.q:93` logs the all-syms subscription as `[]` (`string` of the null symbol); the helper's own line shows it correctly.
3. Cosmetic: `core/utils/sub.q:265` prints the raw handle target (`::59144`) where other lines use `.sub.i.peer` (`localhost:59144`).
4. Test infra: `core/tests/run_e2e.py` `allocate_ports` has no base-port override, so assigned port ranges cannot be honoured (no collisions occurred).

## Not run or unverified

The 21-composition sweep has no runner in the repository (the 11-05 one lived in a session scratchpad). The oracle took 76 s against 21 minutes on 11-05; all checks executed but the speed difference was not investigated. Linux was out of scope. mkdocs `--strict` was not run. Development agents' claims were checked only through the suites; no extra live probes such as the bad `-colMap` exit.
