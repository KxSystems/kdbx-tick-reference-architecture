# Docs sweep after the 2026-11-04 batch: 2026-11-05

Branch `architecture-decomposition-by-component`, nothing committed. Scope: apply the
documentation changes recommended in the 2026-11-04 and 2026-11-05 fix reports, then check
every non-report markdown file against the tree. Only markdown changed. No q, shell, Python or
test file was touched; dated files under `reports/` were left as history. Other agents had
stacks running (harness stacks on ephemeral ports) and were editing tests during this sweep, so
no harness was run from here; the unit runner, the contract tests and the docs build were.

Every statement below was checked against the tree as it stood on 2026-11-05 (`core/VERSION`
1.2.0) and against the latest counts in `reports/2026-11-05-e2e-verification.md`,
`reports/2026-11-05-fix-mcp.md` and `reports/2026-11-05-unit-known-failures.md`. Where a
recommendation in a report no longer matched the code, the code won; those cases are listed
under "Recommendations not applied as written".

## Verification

| Check | Result |
|---|---|
| `q tests/unit/run-unit.q -q` | 29 suites, 1349 assertions, 1335 passed, 0 failed, 0 errors, 14 skipped, PASS (8.5 s) |
| `python3 -m unittest discover -s tests` | 35 tests OK |
| `./scripts/gen-docs-symlinks.sh && /tmp/mkdocs-venv/bin/mkdocs build --strict` | 92 symlinks; exit 0, no WARNING or unrecognised-link INFO lines (the Material end-of-life banner is the only output) |
| `git diff --check` | clean |

The unit count moved from the 1320 / 1306 in `reports/2026-11-05-unit-known-failures.md` to
1349 / 1335: another agent added assertions between that report and this run (`gating-test.q`
29 is new since the checkpoint; `api-ext-test.q` 46, `search-params-test.q` 67).

## Part 1: recommended changes applied

### OPERATIONS.md

- Prerequisites, gpu row: the stack is refused without `kx.cuvs` and `kx.gpu` unless
  `RA_SKIP_MODULE_CHECK=1` (`core/scripts/lib/launch.sh` lines 167 to 174; the manifest declares
  both modules). The old text said the stack starts and degrades, which is only true with the
  skip.
- §2 Start: `-n` in the usage block and a dry-run example; the header prints the absolute `-e`
  path (`startup.sh` line 56 prints `RA_ENV_FILE`, which `ra_env_compose` resolves); no rollback
  after a `[DEAD]` with the `[UP]` list; a paragraph listing every refusal (`-m` validation,
  unknown / `_*` / `deploy` / cycle, already running, port in use) and the `-m` warning, all
  matched to the messages in `launch.sh` lines 182, 183, 194, 232 and `startup.sh` lines 65, 78,
  91; the topology record describes the running stack and a fresh start never reads it.
- §5 Restart: options in any position and relative `-e` (verified: `restart.sh` and `scale.sh`
  headers, `ra_resolve_caller_path`); the TP-restart paragraph with `TP_RECONNECT_MS`, the RDB
  replay and the RTE residual gap; the query-scaling RDB-restart paragraph (TP registry
  authoritative, one leader, union of HDB lists, `END OF DAY SAVE FAILED` / `rdb_eod_failed`
  from `core/src/rdb.q` lines 166 to 197); `restart.sh MCP` waits for `/health` (180 s loop in
  `components/mcp/scripts/hooks.sh`), `mcp.sh stop|status` scope, and the fact that `mcp.sh`
  with no action defaults to `start` (`ACTION="${1:-start}"`).
- Component table: `TP_RECONNECT_MS` added to the core settings cell; the mcp row says
  `kdbx_run_sql_query` is never listed against the gateway.
- Compositions table: the gpu row now says it ran with `RA_SKIP_MODULE_CHECK=1`; a note under
  the table says the `gpu` and `all` rows need the skip on a host without the modules (the
  2026-11-04 bug hunt reran both that way), records the L4 result (61/61, 66/66), and lists the
  2026-11-05 harness counts.
- Known limits: gpu bullet rewritten (refused, then degrades with the skip); deploy bullet adds
  `_*` and `-c all,mcp`; new bullets for the EOD partition fill, the RTE enrichment gap on a TP
  restart and the non-configurable leader choice; the two-stacks bullet covers `mcp.sh` scoping,
  `PROCESS_LOG_DIR`, stdio and the double-start refusal; the mcp bullet notes the absent SQL tool.
- Troubleshooting: thirteen new rows (the launcher refusals, `Config file not found ... (looked
  for ...)`, `No such file` from the hdb tier, `vectors index DEGRADED`, empty `searchVec` after
  a restart, `END OF DAY SAVE FAILED`). The `.Q.chk` command and the `rm -r <parent of
  HDB_DIR>/aiu/<procName>` recovery match `hdb-ext.q`'s degrade message (line 41) and the
  `AIUROOT` layout in the dual-mode README.

### core/README.md

- Configuration table: `TP_RECONNECT_MS` row (default and floor from `rdb.q` line 257).
- Start: two more usage lines (`-c ... -m`, `-c all -n`), `Config: [/path/to/.env]`, and the
  paragraph after the sample now lists the refusals, the `-m` rule, `-n` and the running-stack
  meaning of `.topology`.
- Restart one process: options in any order, relative `-e`, the TP-restart sentence with the RTE
  gap.
- End of day: `.rdb.addHdb` peers reload too, the `.rdb.fillPartitions` sentence, the loud
  failure (`.rdb.eodFailed`, `rdb_eod_failed`).
- Extension points: TP row notes the `.u.regRDB` wrap and `.u.rdbHdbs` announcement (defined by
  a TP extension, called guarded from `rdb.q` line 160); RDB row adds `.rdb.addHdb` on any role,
  `.rdb.fillPartitions`, `.rdb.eodFailed`; GW row adds `.kxgw.queryThen` / `.kxgw.dispatchThen`,
  `.kxgw.deferred` / `.kxgw.isDeferred`, `.kxgw.addEntryPoint` / `.kxgw.entryPoints` (all in
  `core/src/gw.q` lines 38 to 60 and 116 to 229).
- Directory tree: `tests/fixtures/` and `utils/rest.q` were missing.

### CONTRIBUTING.md

- §1.1: RDB and GW rows carry the 1.2.0 hooks.
- §2.2: the acyclic rule is enforced by the launcher with the path printed; `_*` and `deploy`
  refused even through `requires`.
- §2.5: line references re-measured against `core/src/rte.q` and `rdb.q` (the reconnect timer
  moved from 179 to 207, the close hook from 185 to 213, `.rdb.connectTP` from 143 to 217); the
  fast-cadence helpers listed as part of the pattern to copy; a new paragraph on the TP state
  names `.u.i .u.j .u.L .u.l .u.d .u.t .u.w` with the F1 incident as the example.
- §2.6: `verify` row corrected (startup ignores the status, restart passes it on); `scales` and
  `topology` rows; the `RA_SCALE` rule paragraph; the template stubs
  (`components/_template/scripts/hooks.sh` lines 89 and 93).
- §3: the re-entrancy paragraph replaced by "Composing on a tier result" and "Which messages are
  deferred", written from `core/src/gw.q` and `components/query-scaling/src/gw-ext.q`
  (`.gw.i.directCall`, `.z.pg`, `.gw.i.syncReason`, `.kxgw.dispatchThen`, `.kxgw.callback`),
  with a `queryThen` example and the registered entry points of the core, query-api and
  dual-mode (`gw.q` line 229, `components/query-api/src/gw-ext.q` line 17,
  `components/dual-mode/src/gw-ext.q` line 123). Test counts: routing-test 100, gw-dispatch 46,
  routing e2e 55 and 62.
- §5: `run_lifecycle_e2e.py` added to the pre-merge paragraph for script changes.
- §6: a bullet for MCP tool authors (`REQUIRES_<CAP>`, the table in `tools/__init__.py`, direct
  dispatch).
- §7: the 1.2.0 additions and the fact that the manifests still pin `1.0.0`.
- §10: three checklist lines (queryThen / addEntryPoint, TP state names, MCP tool module). No
  counts are quoted in the checklist, so none needed updating.

### components/query-scaling/README.md

- Value and What-it-adds: "never blocks" qualified to direct calls of entry points; leader
  failover bullet and RDB-roles row say one leader, returning leader rejoins as follower; the
  worker count sentence says `-m` (default 1), `scale.sh` records, the next start uses its own
  `-m`.
- How it attaches: `gw-ext.q` installs `.z.pg` and `.kxgw.dispatchThen`; `tp-ext.q` wraps
  `.u.regRDB` and records `.u.rdbHdbs`; the `scales` / `topology` hooks.
- Mechanics: Deferred sync gains the direct-call rule; Component targets paragraph rewritten
  around `.kxgw.queryThen` (the old "`-30!` signals `'domain`" claim is gone: console and timer
  calls now run synchronously, `gw-ext.q` line 124); Leader failover rewritten (registration
  rule, HDB union, loud EOD failure).
- Composed with: query-api, dual-mode (entry points) and a new mcp line (direct dispatch).
- Trade-offs: the two-leader bullet (false since B3) replaced by the registry rule plus the
  leader-choice limitation; a bullet on composing client messages.
- Testing: Phase 7 coverage and the 79 count; the routing fixture list rewritten from
  `core/tests/fixtures/gw-local-target.q` (55 / 62, about two minutes per the wrapper's
  docstring); unit section now covers `routing-test.q` (100) and `failover-test.q` (40).

### components/README.md

- gpu row: the "verified by inspection: no kx.cuvs host" status replaced by the L4 proof of
  2026-10-30 (61/61, 66/66, `reports/2026-10-30-cagra.md`).
- mcp row: the tool list without `kdbx_sim_search` and `kdbx_run_sql_query`, the five search
  tools with dual-mode, `mcp.sh` scoped to one stack.
- Contract version: a sentence that only the major is compared, `core/VERSION` is 1.2.0 and
  every manifest pins `1.0.0` (checked: all ten `component.q` files).

### components/mcp/README.md and components/mcp/kdb-x-mcp-server/README.md

The component README was already rewritten by the fix (`reports/2026-11-05-fix-mcp.md`) and
matched the code; left alone. The vendored server README still listed `kdbx_sim_search` as a
tool: the row now names the module and the two tools it registers (`kdbx_similarity_search`,
raw-table `kdbx_hybrid_search`), and the paragraph below describes the `REQUIRES_<CAP>` gate
instead of "search tools are registered only when `.api.searchVec` exists".

### Other component READMEs

- `components/_template/README.md`: hook list gains `.rdb.fillPartitions`, `.kxgw.queryThen`,
  `.kxgw.addEntryPoint`; the gw-ext example replaces the "may call `.kxgw.query` itself"
  comment with a `queryThen` target and an `addEntryPoint` registration.
- `components/query-api/README.md`: How it attaches names the four entry points and the
  `.api.tables` staging exclusion (`api.q` line 59); Composed with → query-scaling says "direct
  calls are deferred, composing lambdas run synchronously" instead of "no change".
- `components/dual-mode/README.md`: the `RA_EXT_GW` row names the three entry points.

### ARCHITECTURE.md, IMPLEMENTATION.md, CLAUDE.md, README.md, tests/unit/README.md

- ARCHITECTURE.md: the "no code has been changed yet" status line replaced; §5.2 RDB and GW
  rows carry the 1.2.0 hooks; the Scripts row named launcher functions and hook names that never
  existed (`proc_alive`, `kill_proc`, `wait_ready`, `component_start` ...) and now lists the real
  ones (`ra_proc_pids`, `ra_kill`, `ra_wait_port`, `comp_<name>_*`); the §7 matrix statuses
  ("to be extracted", "needs hardening backports") replaced by the 2026-11-05 counts, with the
  oracle marked as not rerun on 1.2.0.
- IMPLEMENTATION.md: "Nothing here has been done yet" replaced; six decision-log rows for the
  2026-11-04/05 decisions; a new "Open items (2026-11-05)" section (subscriber helper spec,
  unit-findings requirements, `ai_utilities.q` replacement awaiting go-ahead, leader choice,
  doc-ingest catalogue overwrite, the two MCP findings, the regression still to run, the items
  deferred since 2026-10-30 including `RA_APP`); one 2026-11-05 progress entry pointing at the
  RESUME and e2e-verification reports. Dated entries untouched.
- CLAUDE.md: the Layout section listed only `arch/ tick/ tick-x/ samples/ README.md`; it now
  lists `core/`, `components/`, `config/`, `tests/`, `reports/`, OPERATIONS.md and
  CONTRIBUTING.md, with the two legacy trees marked frozen. The "until Phase 3 proves parity"
  rule became "parity proven, trees stay until the deletion decision" (the intraday-writedown
  harness has been green since 2026-10-26; the deletion is open in IMPLEMENTATION.md).
- README.md: the "Initial Directory Tree" lacked `core/`, `components/`, `config/`, `reports/`
  and `samples/env/`; added.
- tests/unit/README.md: counts updated to 29 suites / 1349 / 1335 / 14 skipped; six new suite
  rows (rdb-partition-fill 24, tp-reconnect 22, index-rebuild 22, eod-fill 18, gating 29,
  failover 40); changed counts for gw-dispatch (32 → 46), routing (36 → 100), search-params
  (65 → 67), api-ext (45 → 46); the api-stub description mentions the real
  `.kxgw.entryPoints` / `.kxgw.addEntryPoint` it now loads; "about five seconds" → "under ten".

## Part 2: stale items found, with evidence

| File | Stale statement | Evidence | Action |
|---|---|---|---|
| OPERATIONS.md:47, 170, 187 | gpu "starts and degrades" without the modules | `launch.sh` 167-174 refuses; `deployment-combos.md` ran gpu with the skip | fixed |
| OPERATIONS.md:92 | `.topology` recorded for "the other scripts" | `launch.sh` header: startup never reads it; `scale.sh` keeps it current | fixed |
| OPERATIONS.md:127-132 | restart section silent on TP, RDB-under-scaling, MCP | `rdb.q` 253-308, `tp-ext.q`, `mcp/scripts/hooks.sh` | fixed |
| OPERATIONS.md:190 | `-c deploy` rejected (was false at HEAD, true now) | `launch.sh` 182-183 | reworded, `_*` added |
| OPERATIONS.md:197 | "a stack never kills the other's processes" (false for MCP before B4) | `mcp.sh` header and `find_server` | reworded with the scoping rule |
| OPERATIONS.md:141 | no `TP_RECONNECT_MS` anywhere | `rdb.q` 33, 257 | added |
| core/README.md:114 | `Config: [.env]` | `startup.sh` 56 prints the resolved path | fixed |
| core/README.md:131-134 | `.topology` "so the other scripts know it"; no `-n`, no `-m` rule | `startup.sh` header | fixed |
| core/README.md:275-277 | RDB/GW hook rows lack 1.2.0 hooks | `gw.q` 38-60, `rdb.q` 28-30 | fixed |
| core/README.md:346-348 | tree lacks `fixtures/`, `rest.q` | `ls core/tests core/utils` | fixed |
| CONTRIBUTING.md:166-175 | rte.q line numbers 179 / 185 / rdb.q 143 | grep: 207 / 213 / 217 | fixed |
| CONTRIBUTING.md:296-308 | re-entrancy paragraph: nested query "not routed", console `-30!` `'domain` | `gw-ext.q` 61-70, 121-134 (sync safety net with warning; console runs synchronously) | rewritten |
| CONTRIBUTING.md:186-198 | hooks table lacks `scales`, `topology`; `verify` "never fail" | `launch.sh` 49-51; `mcp/scripts/hooks.sh` returns 1 | fixed |
| CONTRIBUTING.md:363 | versioning names 1.1.0 only | `core/VERSION` 1.2.0 | fixed |
| query-scaling/README.md:145-148 | restarted leader re-registers as leader, both save | `tp-ext.q` 49-61 registers it as follower | fixed |
| query-scaling/README.md:124-126 | failover sets `MAIN_FLAG` only | `tp-ext.q` 65-69 also hands over the HDB union | fixed |
| query-scaling/README.md:107-115 | console `.kxgw.query` "`-30!` signals `'domain`" | `gw-ext.q` 124: "no client sync message to suspend" → synchronous | fixed |
| query-scaling/README.md:136 | query-api "rides the router unchanged" | direct-call rule: only direct entry-point calls ride it | fixed |
| query-scaling/README.md:48 | "worker count from `-m`" without the record rule | `hooks.sh` 23-31 | fixed |
| components/README.md:18 | gpu "verified by inspection: no kx.cuvs host" | `reports/2026-10-30-cagra.md`, IMPLEMENTATION 2026-10-30 entry: 61/61, 66/66 on the L4 | fixed |
| components/README.md:19 | mcp row without the tool list / gating | `tools/__init__.py` | fixed |
| kdb-x-mcp-server/README.md:33 | `kdbx_sim_search` listed as a tool | it is a module registering `kdbx_similarity_search` and `kdbx_hybrid_search` | fixed |
| query-api/README.md:96-98 | query-scaling "no change" | entry points registered, composing lambdas synchronous | fixed |
| ARCHITECTURE.md:3-5 | "No code in this repository has been changed" | the tree | fixed |
| ARCHITECTURE.md:283 | `proc_alive`, `kill_proc`, `wait_ready`, `component_start` ... | `launch.sh` header: `ra_proc_pids`, `ra_kill`, `ra_wait_port`, `comp_<n>_*` | fixed |
| ARCHITECTURE.md:515-521 | matrix statuses "to be extracted", "needs hardening" | harness counts 2026-11-05 | fixed |
| IMPLEMENTATION.md:5 | "Nothing here has been done yet" | progress log | fixed |
| CLAUDE.md:11-17 | layout without `core/` or `components/`; "each variant README embeds its diagram" | `ls` | fixed |
| CLAUDE.md:51-52 | "until Phase 3 proves parity, keep tick/ and tick-x/" | intraday harness green since 2026-10-26 (IMPLEMENTATION) | reworded |
| README.md:33-52 | tree without `core/`, `components/` | `ls` | fixed |
| tests/unit/README.md:230-257 | 23 suites / 1113 assertions, old per-suite counts | this run | fixed |
| _template/README.md:38-43 | "may call `.kxgw.query` itself ... keep handlers light" | `.kxgw.queryThen` is the documented way | fixed |

Checked and found current (no change): `components/intraday-writedown/README.md`,
`components/batch-ingest/README.md`, `components/doc-ingest/README.md`,
`components/gpu/README.md` (counts match the cagra report; the `addRoutedTarget` row was already
updated by another agent), `components/deploy/README.md`, `components/mcp/README.md`,
`samples/README.md`, `tests/oracle/README.md` (baselines are the reference's recorded numbers,
which is what it documents), `arch/STYLE.md`, `.claude/skills/tickx-interview/SKILL.md` and
`reference/dual-mode-search.md` (no tool list, no counts). `tick/README.md` and
`tick-x/README.md` describe the frozen legacy trees (`tick/src/gw.q` still implements `both`),
so their content is correct for the code they sit beside and was left alone.

## Recommendations not applied as written

- `fix-eod-index.md` wanted "`q -q <<< '.Q.chk[...]'`" in a troubleshooting row and a
  `searchVec` row saying "before this fix". Kept the command, dated the second row (2026-11-04)
  so it reads as history rather than a relative reference.
- `fix-launcher.md` wanted the compositions row sentence about `deploy` on OPERATIONS.md line
  190 to say "now true". Written as a plain statement of the behaviour instead.
- `checkpoint-qs-mcp.md` §8 wanted "`.kxgw.query` from a GW console works again
  (synchronously)" in OPERATIONS.md. Put in the query-scaling README's Component targets
  paragraph and CONTRIBUTING §3 instead, where the console case was documented before.
- `checkpoint-qs-mcp.md` §8 also recommended a query-scaling README line that `REQ_TIMEOUT` is
  per chain step; written into the Component targets paragraph rather than the Trade-offs list.
- `fix-mcp.md` recommended an IMPLEMENTATION.md entry for B4/B13 alone; folded into the single
  2026-11-05 entry with the rest of the batch, as the brief asked.

## Could not verify

- `RA_COMPONENT_PATH` (named in the brief as "not approved") appears nowhere in the tree or in
  `reports/`. The nearest item is the `RA_APP` app-outside-repo layout in
  `reports/2026-10-28-torqx-alignment.md` §4 and the IMPLEMENTATION 2026-10-30 entry
  ("deferred"). IMPLEMENTATION's open items name `RA_APP` as deferred and not approved; if
  `RA_COMPONENT_PATH` is a different proposal it is not recorded anywhere I could find.
- Whether the `comp_<name>_scales` / `comp_<name>_topology` hooks were counted in the 1.2.0 bump.
  They are additive launcher hooks in the same uncommitted tree as the bump, so CONTRIBUTING §7
  and components/README list them under 1.2.0; `reports/2026-11-04-fix-launcher.md` does not
  mention `core/VERSION`.
- The "no `Synchronous .kxgw.query` warning" statement for the query-api `--scaled` run is the
  e2e agent's observation of the GW log (`e2e-verification.md` row 5), not an assertion in the
  suite; both READMEs now say so with the date.
- The OPERATIONS compositions table rows (processes, startup seconds, what was smoke-tested)
  come from the 2026-10-30 attach validation and were not re-run here; only the gpu row's
  precondition was corrected.
- The oracle, the Linux rerun and the gpu rerun have not run on core 1.2.0 (RESUME step 7);
  ARCHITECTURE §7 and IMPLEMENTATION's open items say so rather than claiming them.

## Code or doc contradictions that look like product issues, not doc errors

1. **`mcp.sh` with no action starts a server.** `ACTION="${1:-start}"` (`components/mcp/scripts/mcp.sh`
   line 26) while the usage line reads `{start|stop|restart|status}`. Running the script to see
   its usage, with no stack up and no `-e`, started a server on the default `MCP_PORT` 8000
   against a GW port nothing was listening on, wrote `app/proclogs/MCP.pid` and a log into the
   checkout, and the server exited on its own. I removed the two files and the empty `app/`
   directory they created; `pgrep -fl mcp-server` and `lsof -i :8000` were empty afterwards.
   `startup.sh`, `shutdown.sh`, `monitor.sh` and `scale.sh` print usage on a missing or bad
   action; `mcp.sh` should too. Documented in OPERATIONS §5 meanwhile.
2. **Leader choice on failover is non-deterministic** (first alive follower in connection
   order). Documented as a limit; the design question is in `e2e-verification.md`.
3. **`.rdb.i.announceHdbs` is sent to the TP unconditionally** (`rdb.q` line 160) but only
   consumed when a TP extension defines `.u.rdbHdbs`; harmless (guarded in the message), noted
   in core/README's TP row so a reader of a core-only TP log is not surprised.
4. **Two tools named `kdbx_hybrid_search`** across `kdbx_sim_search.py` and
   `kdbx_hybrid_search.py` (from `fix-mcp.md`); they cannot coexist against this gateway, but
   FastMCP would warn and drop one against a process that has both `.ai` and `.api.searchVec`.
   Listed in IMPLEMENTATION's open items.
5. **The query-api README's "Validation failures signal; over IPC the caller receives the
   message as an error string"** versus the GW's documented contract that errors are returned as
   `` `error`msg `` dictionaries. Not changed here (it describes `api.q`'s actual behaviour), but
   it is an inconsistency between the core contract and the component worth a decision.

## Files changed by this sweep

`OPERATIONS.md`, `core/README.md`, `CONTRIBUTING.md`, `components/query-scaling/README.md`,
`components/README.md`, `components/_template/README.md`, `components/query-api/README.md`,
`components/dual-mode/README.md` (one table cell), `components/mcp/kdb-x-mcp-server/README.md`,
`ARCHITECTURE.md`, `IMPLEMENTATION.md`, `CLAUDE.md`, `README.md`, `tests/unit/README.md`, and
this report. `components/mcp/README.md`, `components/gpu/README.md`,
`components/intraday-writedown/README.md` and `reports/2026-10-30-contract-unit.md` show as
modified in `git status` from other agents' work, not from this sweep.
