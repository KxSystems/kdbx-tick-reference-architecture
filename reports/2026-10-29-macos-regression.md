# Regression report — resume checklist 1/2/6/7 + verification plan 1/2/5 (macOS, 2026-10-29)

Repo: /Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture (branch core-functionality-improvements, nothing committed/stashed/checked out). Harnesses run strictly one at a time; `pgrep -fl procName` is empty at the end. Logs: /private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/regress/*.log

## Harnesses and checks

| Harness / check | Expected | Actual |
| --- | --- | --- |
| `python3 core/tests/run_e2e.py` (after the `env $penv` launch_q edit) | 55/55 | **55/55** (22.8 s) |
| `python3 components/intraday-writedown/tests/run_e2e.py` | 56/56 | **56/56** |
| `python3 components/query-scaling/tests/run_e2e.py` | 69/69 | **69/69** |
| `python3 components/query-api/tests/run_e2e.py` | 59/59 | **59/59** (qsql-security suite ALL PASS) |
| `python3 components/query-api/tests/run_e2e.py --scaled` | 59/59 | **59/59** (qsql-security ALL PASS) |
| `python3 components/batch-ingest/tests/run_e2e.py` | 53/53 | **53/53** |
| `python3 components/dual-mode/tests/run_e2e.py` | 66/66 real MiniLM | **66/66**, real model via components/dual-mode/.venv, 0 SKIPs |
| `python3 components/dual-mode/tests/run_e2e.py --scaled` | 69/69 | **69/69**, real model |
| `python3 -m unittest discover -s tests` | 8/8 | **8/8 OK** (4.4 s) |
| `bash -n` every .sh under core/ and components/ (excl. .venv/node_modules) | clean | **clean** |
| `git diff --check` | clean | **clean** (before and after my edits) |
| `ruff check` (uvx ruff 0.17.3, `--isolated --select E4,E7,E9,F` = ruff defaults) | — | 35 findings before my edits: 2 in scope (fixed, see below), 33 under components/mcp/kdb-x-mcp-server (unused imports, F541, E402 — other agent's directory, not touched). In-scope dirs (core, dual-mode, query-api, query-scaling, batch-ingest, intraday-writedown): **All checks passed**. Note: a plain `uvx ruff check` reports 366 because components/mcp/kdb-x-mcp-server/pyproject.toml enables extra rule families (YTT, EXE, PL…) and the repo lines are >88 cols (E501 adds ~470 when E is fully selected). No ruff config exists at the repo root. |
| `./scripts/gen-docs-symlinks.sh && /tmp/mkdocs-venv/bin/mkdocs build --strict` | pass | **pass** (62 symlinks, built in 0.77 s; only INFO lines about CLAUDE.md relative dir links) |
| Deploy smoke (checklist 6): `RA_HOME=$PWD RA_STACK=query-api … bash -x components/deploy/docker/entrypoints/run-proc.sh HDB` | exec's q HDB | **FAILS as shipped** — exits silently before exec (see defect below). With a one-line fix applied to a scratch copy it exec's `env q core/src/hdb.q -p 47012 -T 60 -hdbDir … -schemaDir … -s 0 -procName HDB`, answers IPC (`.z.f`, port, `.z.x` correct), and was killed cleanly. |
| Housekeeping: `pandas` in components/dual-mode/requirements.txt | remove if unused | **removed** — grep of components/dual-mode (excl. .venv) finds pandas only in comments (embed_text.py line 290 says it "does not need pandas"; ai_utilities.q comment). |

## Files changed

| File | Reason |
| --- | --- |
| `components/dual-mode/requirements.txt` | dropped `pandas` (nothing under components/dual-mode imports it) |
| `core/tests/run_e2e.py` (line 123) | ruff E741: loop variable `l` renamed `ln` in the `envvars` comprehension; behaviour identical (core harness and every component harness ran green afterwards) |
| `components/dual-mode/scripts/embed_text.py` (~line 316) | ruff E731: `group_key = lambda …` became a nested `def group_key(r)`; behaviour identical (dual-mode harnesses 66/66 and 69/69 ran with this edit) |

No .sh, .q, IMPLEMENTATION.md, ARCHITECTURE.md, reports/, memory, or components/{deploy,doc-ingest,gpu,mcp} files were edited.

## Failures / defects found

### components/deploy/docker/entrypoints/run-proc.sh never reaches `exec` (needs the deploy agent)

Root cause: the script runs under `set -euo pipefail` and its redefined `launch_q` does

```
extra="$extra $(ra_call "$c" core_args "$name" 2>/dev/null)"
penv="$penv $(ra_call "$c" core_env "$name" 2>/dev/null)"
```

`ra_call` returns 1 when the component does not define that hook (query-api defines neither `comp_query_api_core_args` nor `comp_query_api_core_env`; most components lack `core_env`). In bash a simple assignment takes the exit status of its command substitution, so `set -e` terminates the script right after `extra=' '` — no message, no q. Verified with `bash -c 'set -e; f(){ return 1; }; x=" $(f)"; echo survived'` → rc=1 on bash 3.2.57, and the `-x` trace of the real run ends at `+ extra=' '` (scratchpad/regress/runproc.out, 163 lines). In a container every q service of any stack whose component lacks a hook would exit 1 immediately. The core launch.sh is unaffected (it does not use `set -e`).

Fix (proved on a scratch copy, scratchpad/regress/run-proc-patched.sh, trace in runproc2.out): append `|| true` inside both substitutions —

```
extra="$extra $(ra_call "$c" core_args "$name" 2>/dev/null || true)"
penv="$penv $(ra_call "$c" core_env "$name" 2>/dev/null || true)"
```

(alternatively `set +e` around the hook loop). Same pattern is worth checking in the non-core branch (`ra_call "$c" owns` is in an `if`, so that one is safe).

No other failures: every harness matched its baseline on the first run; no regression from the `comp_<n>_core_env` / `env $penv` launcher change.

## Not done / out of scope

- Resume-checklist items 3, 4, 5 (Linux reruns, kx.gpu proof on the L4, oracle suites against `-c all -m 2`) were not in this task.
- run-proc.sh was not edited (deploy/ belongs to the other agent); the fix above is ready to paste. The smoke ran with `HDB_PORT=47012` and `RA_TOPOLOGY_FILE` pointed at the scratch dir so it could not collide with any running stack or write /tmp/.topology.
- Ruff findings under components/mcp/kdb-x-mcp-server (unused imports, f-strings without placeholders, E402 in server.py) were left for that component's owner; none are runtime bugs.
- doc-ingest/gpu/mcp harnesses were not rerun (not requested; other agent is working there).
