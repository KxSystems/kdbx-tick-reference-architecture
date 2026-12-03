REPORT: launcher coexistence with PR #2 (development hand-back, AGENT.md §6). Read-only investigation.

NOT WRITTEN: reports/2026-11-30-launcher-coexistence.md. My standing instructions say the final message is the report and the delegating session saves it, so I created no file in the repo. This hand-back is the whole report.

HEADLINE
- The launcher can be kept. One component.q in PR #2's table format serves both systems, with a one-line change to launch.sh.
- Restoring the launcher verbatim is not enough. On core 2.0.0 code it starts a stack that reports [OK] but whose HDBs never register with the TP, so the end-of-day reload reaches no HDB.
- At PR head the resolver refuses `-c doc-ingest`, `-c all` and `-c intraday-writedown,query-scaling`. The launcher is the only thing that composes those stacks until per-table ownership lands.

FILES CHANGED
- None in the repo: `git status` clean, HEAD 8621ca8 on architecture-decomposition-by-component, three throwaway worktrees removed.
- Scratch only, under /private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/launchmerge/ (cmp/ holds the per-stack launcher and resolver outputs; launch.sh.parser.patch is the prototype parser line).

1. TRIAL MERGE
- No conflicts today. PR #2 already contains 8621ca8 (merge-base = 8621ca8), so `git merge --no-commit origin/stack-resolver` fast-forwarded to 00f1fc4.
- 326 files differ: 184 added, 119 modified, 23 deleted. The deletions are silent.
- Deleted: core/scripts/lib/launch.sh, samples/env/core.env, 9 component.env, 9 scripts/hooks.sh, query-scaling's scripts/scale.sh, utils/add-hdb-peer.q and tests/run_lifecycle_e2e.py.
- Conflicts will come only from what is committed on this branch after 8621ca8. A launcher file touched after that becomes a modify/delete conflict; an untouched one is deleted without a prompt. The recipe must therefore restore by explicit path list.

Recipe, tried in the worktree:
- a) Merge, then `git checkout <branch-tip> -- <the 23 deleted paths> core/scripts/{startup,shutdown,restart,monitor}.sh tests/test_launcher.py`. Take everything else from PR #2 (resolve.q, stack.sh, needs.q, contracts, CARD.md, stacks/, tests/resolver, docs).
- b) launch.sh `ra_manifest_field`: add `raw=$(printf '%s' "$raw" | tr '$()";' '     ')`. PR #2 writes hyphenated symbols as `` `$"dual-mode" `` and `` `$("query-api";"batch-ingest") ``. Without the line, `-c all` fails with `Unknown component: $"dual-mode"`; doc-ingest, gpu, mcp and dual-mode are affected. With it, the dry run for `-c all -m 2` lists 17 processes and exits 0, and the same parser still reads the branch-format manifests.
- c) Not built: bring the launcher's command lines up to the 2.0.0 q contract (section 3).
- d) Tests: keep PR #2's test_components.py and manifests-test.q. Fix the branch test_launcher.py fixture, which hardcodes `.comp.core:"1.0.0"`. Keep PR #2's test_launcher.py under another name and retarget its wrapper test to stack.sh.

2. MANIFEST: ONE component.q CAN CARRY BOTH (recommended)
- The brief names core/utils/manifests.q; that file does not exist on either side. Manifest readers on the branch are launch.sh, tests/unit/manifests-test.q, tests/test_components.py and components/mcp/tests/unit/manifest-test.q.
- launch.sh reads only three fields: `core`, `requires`, `modules` (launch.sh:165, 173, 206). All three are still one-line definitions in every PR #2 component.q.
- `.comp.processes`, `.comp.overrides`, `.comp.extends`, `.comp.env` and `.comp.tiers` are read by tests and docs only. The launcher's process facts live in hooks.sh.
- Option A, one file with the dictionary fields kept beside the tables: the resolver tolerates processes/overrides/extends/tiers (iw resolved to 8 rows, exit 0) but refuses `.comp.env` (resolve.q `.res.loadc`: "sets .comp.env, but the settings a process reads come from its files"). Not viable as-is, and it would duplicate facts.
- Option B, a separate launcher manifest file: unnecessary, and a third source of truth.
- Option C, launcher loads the table contract in q: unnecessary for three header fields, and it makes the launcher depend on q before anything starts.
- Recommendation: one component.q in PR #2's format, dictionary fields dropped, launcher keeps its sed reader with the one-line fix. The contract to agree is that `.comp.core`, `.comp.requires` and `.comp.modules` stay single-line definitions.
- Supporting fact: branch-format manifests are not loadable q (`` .comp.name:`intraday-writedown; `` signals 'writedown); PR #2's are.
- The real duplication is hooks.sh + component.env against `.comp.roles` + `.comp.defaults`. It needs a drift-guard test rather than a format change.

3. WHAT EACH SYSTEM OWNS AT RUN TIME

| | Launcher (startup.sh etc.) | Resolver (stack.sh) |
|---|---|---|
| Settings | -e file, samples/env/core.env, component.env, hook `env` | -e file, `.comp.defaults`, written to stack.env |
| Ports | core_port_of and hook `port` | port column of `.comp.roles` |
| Start order | fixed in startup.sh: pre_core hooks, TP RDB HDB FH RTE GW, start hooks | AFTER column derived from @needs, waits on ports |
| Record | $PROCESS_LOG_DIR/.topology | $PROCESS_LOG_DIR/.stack/ and .pids/ |
| Stop | SIGKILL | SIGTERM, then SIGKILL after RA_STOP_TIMEOUT |
| Scale | scale.sh rewrites .topology | `stack.sh scale SETTING=n` re-resolves |
| Watchdog | monitor.sh reads .topology | PR's monitor.sh reads .stack |

- Shared: process identity (q, this user, this checkout, -procName, -p), the pause flag path and startup.log.
- Default settings agree where both define them: 66 common for gpu,mcp,query-scaling and 32 for intraday-writedown, no value differences.
- PR #2 renamed at least CAGRA_INDEX_HOME to CAGRA_DIR (0 q/sh/py references to the old name at PR head). The restored gpu fragment needs that, and each component.env needs an audit.

Command lines on the trial tree, launcher (q stubbed to record arguments) against `stack.sh print`:

| Stack | Rows | Identical | Differences |
|---|---|---|---|
| core | 6 | 4 | HDB lacks `-tpPort`; RDB carries `-hdbPort` and `-tplogDir`, which the resolver's row omits |
| iw | 8 | 5 | same, on HDB, RDB and CHAINED_RDB |
| qs2 | 14 | 8 | same, on HDB, HDB_0, HDB_1, RDB, RDB_0, RDB_1 |
| dm, query-api | 6 | 4 | as core |

Live check on ports 42010-42016 in the private tree, started and stopped by me:
- Launcher-started core stack on 2.0.0 code: six [OK], but `.u.hdbList[]` on the TP returned 0 registered HDBs. rdb.q 2.0.0 reloads only HDBs on that list.
- `stack.sh status` then said "No stack installed".
- `stack.sh up` then printed "Already running" for all six, reported [OK], exited 0 and installed a stack.tsv whose HDB row has `-tpPort 42010` while the running HDB has none. Both .topology and .stack then existed. That is the double-ownership risk, demonstrated.
- In the other direction, launcher startup.sh refuses a running stack by -procName and port (code reading and its B12 test; not run live).

How startup.sh should choose: it should not auto-select. startup.sh, shutdown.sh, restart.sh, monitor.sh and scale.sh stay the launcher; stack.sh is the resolver. Each refuses when the other's record is live in the same PROCESS_LOG_DIR. The e2e harnesses call startup.sh on both sides, so they exercise whichever implementation sits behind that name.

Resolver at pristine PR head:
- tests/resolver/run.sh: 4 passed, 3 failed (iw-qs2, iw-qs3-dm, iw-qs3-dm-gpu).
- `stack.sh print -c doc-ingest`, `-c all` and `-c intraday-writedown,query-scaling` are refused: "both write the directory ... HDB_DIR ... but run different code".
- components/deploy/docker/entrypoints/run-proc.sh:24 still sources core/scripts/lib/launch.sh, which PR #2 deletes. components/deploy/component.q:5 acknowledges this.

4. ONE-SIDED ITEMS
- Components: the same 10 directories on both sides.
- Branch only: the 23 files above. scale.sh calls add-hdb-peer.q, which calls `.rdb.addHdb`; PR #2 removed that function, since HDBs self-register through `-tpPort`.
- PR only: core/component.q, core/needs.q, core/CARD.md, core/scripts/{resolve,needs,cards,catalog,doclint,generate,qdoc,ready}.q, catalog.sh, stack.sh, needs.q in 6 components, CARD.md in 8, ADDONS.md, CATALOG.md, RESOLVER.md, stacks/*.md, samples/env/example.env, tests/resolver/**, core/tests/fixtures/gw-local-target-addon.
- Tests that changed meaning: tests/test_launcher.py (branch 26 launcher tests, PR 14 wrapper/runner tests under the same name), tests/test_components.py, tests/unit/manifests-test.q, components/mcp/tests/unit/manifest-test.q, core/tests/run_e2e.py (PR checks .stack/stack.tsv and adds -x; branch checks .topology).

5. TESTS RUN

| Tree | Unit layer | Python |
|---|---|---|
| Branch 8621ca8 | 37 suites, 2229 assertions, 2221 passed, 8 skipped | 37 tests OK |
| Trial merge 00f1fc4, before restoring anything | 37 suites, 2225 assertions, 2217 passed, 8 skipped | 23 tests OK |

- tests/unit/README.md on the branch records 2232 assertions / 2227 passed on 2026-11-17; I observed 2229 / 2221 today.
- Trial tree with launcher files restored, PR tests as-is: 23 Python tests, 1 failure (WrapperArguments.test_restart_takes_one_name).
- Branch test_launcher.py on it: 26 tests, 5 failures. The four whose output I read are the fixture's `.comp.core:"1.0.0"` against core 2.0.0.
- Branch test_components.py on it: 19 sub-test failures. Branch manifests-test.q on it: 165 assertions, 49 failed, 17 errors. Both assert the dictionary fields, so PR #2's versions should be taken.
- No e2e suite was run.

6. EFFORT AND RISKS
- Effort: about 1 to 2 development days, plus a regression pass by another agent on both runners.
- Work items: restore 27 paths; parser line; `-tpPort` on HDB and HDB_i and removal of `-hdbPort`/RDB_HDB_PORTS; scale.sh without add-hdb-peer; component.env audit including CAGRA_DIR; test fixture and rename; a drift-guard test comparing launcher and resolver command lines (run/cmp.sh in scratch is a working prototype); a mutual-refusal guard; a docs section, since PR #2's docs call the launcher retired.
- Risks: silent EOD regression if the launcher is restored unchanged; two records for one stack; two sources of truth drifting; a 27-file hand restore inside a merge commit is hard to review.

FOLLOW-UPS
- Put the question in section 4 of the recommendation (resolver refusing three stacks) to the PR #2 author before either merge.
- Have a regression agent run the e2e suites on both runners once the launcher's command lines are updated.