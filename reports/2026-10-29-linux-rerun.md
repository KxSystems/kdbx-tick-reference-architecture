# Linux regression, round 3 — 2026-10-29 17:53–18:02 UTC, host nsansone@10.216.208.153 (EC2 L4, Ubuntu, bash 5.3, q at ~/.kx/bin)

Purpose: re-prove on Linux the local files changed since the Part 2 run of reports/2026-10-29-linux-gpu.md:
core/scripts/shutdown.sh, core/src/gw.q + new core/utils/rest.q, components/query-scaling/src/rest-gw.q,
samples/analytics/{energy,weather,content}-analytics.q, components/intraday-writedown/scripts/hooks.sh,
core/tests/rest-test.q, tests/oracle/*.

## Sync

`rsync -a --delete` of the local tree (17:53 UTC) into ~/tick-ref-test/ with excludes .git, /tick/, /tick-x/, app/, .venv/,
*/e2e-results, /site/, /docs/, public/, __pycache__, /reports/, .ruff_cache, plus /pylib/ and /tmp/ so the host's dual-mode venv,
MCP venv, pylib, tmp and tick/tick-x trees were left alone (dry run checked first: 1 deletion only — the repo-side rename
components/deploy/k8s/helm/kdbx-tick/dashboards/dual-mode-overview.json -> kdbx-tick-overview.json). Post-sync md5 of
shutdown.sh and gw.q identical to local; core/utils/rest.q and samples/analytics/content-analytics.q present. The sync also
carried other agents' edits (core/scripts/lib/launch.sh, components/deploy/*, MCP server sources, READMEs, arch/*).

Runner: the existing ~/tick-ref-test/tmp/run-harness.sh (PATH+=~/.kx/bin:~/.local/bin, UV_PYTHON=3.13, TMPDIR=~/tick-ref-test/tmp,
PYTHONPATH=~/tick-ref-test/pylib, E2E_OUT=tmp/results-<name>). Harnesses were run one at a time, as `core3 iw3 qs3 dm3 oracle3 unit3`.

## Results — expected vs actual

| Harness / suite | Expected | Actual (Linux) | Wall | Log |
| --- | --- | --- | --- | --- |
| core/tests/run_e2e.py | 55/55 | **55/55**, 0 FAIL, 0 SKIP, exit 0 | 21 s | tmp/core3.log |
| components/intraday-writedown/tests/run_e2e.py | 56/56 | **56/56**, 0 FAIL, 0 SKIP, exit 0 | 139 s | tmp/iw3.log |
| components/query-scaling/tests/run_e2e.py | 69/69 | **69/69**, 0 FAIL, 0 SKIP, exit 0 | 68 s | tmp/qs3.log |
| components/dual-mode/tests/run_e2e.py | 66/66 real | **66/66**, "embedding: real model via components/dual-mode/.venv/bin/python", exit 0 | 31 s | tmp/dm3.log |
| tests/oracle/run_oracle.py --with-mcp: api-test.q | 68/68 | **68/68 (+4 skipped, not applicable)**, 0 fail | — | tmp/oracle3.log |
| … ingest-test.q | 19/19 | **19/19** | — | |
| … qsql-security-test.q | ALL PASS | **ALL PASS** | — | |
| … e2e (e2e_oracle.py) | 135/135 | **135/135**, 0 FAIL, 11 SKIP (all classified `deliberate`) | 85 s total | |
| … rest-test.q (inside e2e) | 10/10 | **10/10 (+2 skipped, not applicable)** | — | |
| … D1–D7 baseline failures | all PASS | **all 7 PASS** (incl. D7 "REST malformed date parameter is not a 200", D6 grep -P on Linux) | — | |
| python3 -m unittest discover -s tests | 8/8 | **Ran 8 tests … OK**, exit 0 | 6 s | tmp/unit3.log |

Zero FAIL lines in any log; every harness reported "leftover work dirs:" and "leftover procs:" empty.

Changed files exercised: shutdown.sh — core Phase 3 (exit 0, stopped every stack port, left unrelated q named TP alone) and
every harness's teardown; gw.q/rest.q/rest-gw.q — core `rest-test.q passed`, query-scaling 69/69, oracle D7 PASS and
rest-test.q 10/10; hooks.sh (QP_i -idbPort) — intraday-writedown 56/56 and the oracle's composed stack with
intraday-writedown; analytics samples — all stacks load them; tests/oracle/* — oracle exit 0 with the expected table.

## Files changed locally

None. No Linux-only defect surfaced, so nothing was edited, and nothing was re-synced.

## Not verified

- gpu, doc-ingest, mcp, query-api, batch-ingest and the `--scaled` variants were not rerun (not in scope; Part 2 numbers stand).
- CAGRA / kx.cuvs still not installed on the host (unchanged from Part 2).
- The MCP server ran from the existing venv created in Part 2 (`uv sync --frozen` only runs when .venv/bin/mcp-server is
  absent); the synced MCP source edits are picked up because the project is installed editable, and the oracle's MCP phase
  (canned suite 33 cases, kdbx://schemas) passed — but the lock file was not re-resolved.
- bash 3.2/macOS compatibility of the changed scripts was not re-tested here (nothing changed).

## Leftover host state (all under ~/tick-ref-test, all created by me or by the previous session)

- Tree now at the 17:53 UTC local snapshot (6.4 GB total, unchanged size); venvs, pylib, tick/, tick-x/ untouched.
- New this session: tmp/{core3,iw3,qs3,dm3,oracle3,unit3}.log, tmp/results-{core3,iw3,qs3,dm3,unit3}/ (results-oracle3 is
  empty — run_oracle.py writes to ORACLE_OUT, not E2E_OUT), and ~/tick-ref-test/tests/oracle/e2e-results/ (comparison.txt,
  results.json, api/ingest/rest/security outs, proclogs; the rsync exclude protects it from --delete).
- No q, MCP or Python processes (`pgrep -fa "tick-ref-test|mcp-server"` empty), no *e2e-* work dirs in tmp/ or /tmp.
- Disk: 139 GB free before and after. Nothing outside ~/tick-ref-test was created, and nothing I did not create was
  deleted, moved or truncated.

Local copies: /private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/linux-results3/
