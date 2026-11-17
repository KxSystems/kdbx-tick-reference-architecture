# Final report: 2026-11-04/05 batch (Tick-X, branch `architecture-decomposition-by-component`)

Status: all work is **uncommitted** (about 80 changed or new paths). Nothing was pushed. The dual-mode and bmo-ai repos were not touched.
`core/VERSION` is 1.2.0. Detail for each item lives in the per-agent reports listed in section 6.

## 1. What changed

### Gateway and query-scaling
- **Custom gateway targets under query-scaling** (`reports/2026-11-04-gw-routing-fix.md`):
  - Local targets (`.kxgw.addTarget`) run inside the GW under every dispatch strategy.
  - Routed targets (`.kxgw.addRoutedTarget`) run on workers via `.qp.handlers`.
  - New `.kxgw.addEntryPoint` and `.kxgw.entryPoints`; the MCP tools call entry points directly.
- **Non-blocking composition**: `.kxgw.queryThen[target;query;callback]`, chainable, runs the continuation on the GW when the result arrives. A plain nested `.kxgw.query` still works as a warned synchronous fallback.
- **F1, a real product bug found by e2e verification**: query-scaling's `.u.i.*` helpers were wiped by tick.q's `.u.i` reset, so every RDB died and no query-scaling stack started. The helpers are now `.u.qs.*`, with a unit guard (static scan plus startup simulation).
- A q-keyword clash (`prev:`) that stopped the GW loading was renamed `inner`.

### End of day, leadership and index (B1–B3, B6)
- B1: `.rdb.fillPartitions` gives every partition every table, so `count` on the HDB answers.
- B2: the HDB no longer replaces a good index with an empty one (rebuild guard, degraded flag).
- B3: the TP registry is authoritative. A returning leader rejoins as follower, a promoted follower gets the union of HDB lists, and a failed EOD save is logged loudly with `rdb_eod_failed`.
- B6 mitigation: `TP_RECONNECT_MS` (2000) reconnects to the TP quickly.

### Launcher and operations (B4, B5, B7, B9–B12, minors)
- `RA_SCALE` is the single source for `-m`. Refusals: bad `-m`, `deploy/_*`, cycles, an already-running `[UP]` process, and a foreign port holder (`[BUSY]`).
- `-n` dry run, relative `-e` resolved from the caller's cwd, options accepted in any position.
- A `[DEAD]` start leaves the rest running (no rollback), and stderr is no longer lost for query-scaling starts.
- `restart.sh MCP` now waits for `/health`.

### MCP (B4, B13)
- `mcp.sh` is scoped by pid file, then `MCP_PORT`, and never by pattern kill.
- Capability gating (`REQUIRES_SEARCH`, `REQUIRES_SQL`, `REQUIRES_AI_LIBS`): the SQL and similarity tools are hidden unless the gateway supports them.

### Test layers
- **Unit layer** (`tests/unit/run-unit.q`, `.ut.*` shim): 1400 assertions in 30 suites, 14 skipped. These are the 15 pinned findings plus skips for kx.* modules.
- **Contract tests**: `tests/test_components.py` (about 11) and `tests/test_launcher.py` (24); 35 unittest in total.
- New e2e fixtures and harnesses: routing, lifecycle, `--scaled`, `--strict`, `--port-range` below the ephemeral range.
- `.gitlab-ci.yml` gains a `contract` job and a `unit` job (gated by `$KDBX_RUNNER=="1"` and tag `kdbx`).

### Docs
- `CONTRIBUTING.md` (new): how to add a component, re-entrancy and `queryThen`, TP state-name rule, MCP capability flags.
- Component READMEs are decoupled from `mkdocs.yml` by `scripts/mkdocs_hooks.py`, which generates the Components nav. The strict mkdocs build is clean.
- The stale-docs sweep (`reports/2026-11-05-docs-sweep.md`) updated: OPERATIONS, core README, ARCHITECTURE, IMPLEMENTATION, CLAUDE.md, the README tree, the tests/unit README and the gpu doc line.

## 2. Final verification (`reports/2026-11-05-final-regression.md`)

| Area | Result |
|---|---|
| Oracle `--with-mcp` | all suites pass except **1** test-side failure (N2); e2e_oracle 134/135 |
| B1–B13 replays | all fixed |
| 21-composition sweep (macOS) | 21 of 21 pass, no new bugs |
| Linux: core | 67/69 in 3 of 6 runs, 69/69 in the other 3 (**N1**) |
| Linux: every other harness | at or above baseline; GPU 61/66 with `libcurand` on the path |
| Linux: unit | 1386 pass, 0 fail, 14 skipped |
| unittest (contract) | 35 OK |

macOS counts: core 69, query-scaling 79, routing 55/62, query-api 60/60, intraday 60, batch 57, dual-mode 84/84/87, doc-ingest 69/71, MCP 73/79.

## 3. New findings that need a decision or a fix

| Id | Severity | Finding | Recommendation |
|---|---|---|---|
| N1 | medium | A TP restarted after a manual `.u.endofday[]` goes back to the calendar date (`core/src/tick.q:59`, `d::.z.D`) and reopens the pre-EOD log. The RDB then replays a day already saved to the HDB, and post-EOD rows drop out of its memory. Reproduced on macOS (RDB energy count 4 before the restart, 7 after). It makes core Phase 7c (`core/tests/e2e-test.q:184-195`) flaky on Linux. | **Nick decides:** fix the test only (run the check before the forced EOD), or also have the TP take its date from the newest log on boot. I lean to both, because the edge is real. |
| N2 | low, test | `tests/oracle/e2e_oracle.py:726` expects ten MCP tools, but B13 gating registers 8 against a dual-mode gateway. | Update the test to expect 8. |
| N3 | low, test env | The gpu suite's kx.gpu benchmark runs CPU-only unless `libcurand` is on `LD_LIBRARY_PATH`. | Run it through `cuvs_run`, as the HDB is. |
| N4 | low, documented | Without query-scaling, the GW takes 31–59 s to reconnect after an RDB, HDB, IDB or CHAINED_RDB restart (60 s timer; OPERATIONS.md:145). | Leave documented, or shorten the timer. |

## 4. Other outstanding issues

**Design decisions pending from Nick**
- Follower promotion order after failover is non-deterministic (first alive follower in registry order, which depends on the startup race). Recommendation: sort candidates by process name and update the failover tests.
- The query-api README says validation failures reach IPC callers as an error string, but the GW contract is an `` `error`msg `` dict. One has to change.
- Two MCP tools are both named `kdbx_hybrid_search` (`kdbx_sim_search.py` and `kdbx_hybrid_search.py`).

**Known limits and defects**
- B6 residual: the RTE loses rows published while the TP is down, until the subscriber helper exists (3 of 35 raw rows were never enriched in the replay).
- intraday-writedown plus query-scaling double counts (documented).
- doc-ingest collection catalogue can be overwritten after a failed load (unowned).
- `mcp.sh` with no argument starts a server instead of printing usage (a one-line fix).
- The MCP server fails to import a lowercase `LOG_LEVEL` in `.env` when run from the repo root.
- `.rdb.i.announceHdbs` is sent to every TP unconditionally. This is harmless.

**Unit-test findings (specified, not built; `reports/2026-11-04-unit-findings-requirements.md`)**
- G1 `catalog-gen.q` with one table; G2 `CUVS_SEARCH_PERSISTENT` atom-vs-vector (the final regression confirmed it still reads false on Linux); G3 the `.hdb.cuvs.normalize` fallback (latent on the GPU host); M1 manifests aren't valid q (recommendation: keep as data).
- Q1–Q4 in `api.q`/`api-cmp.q`, R1–R3 in the REST code, B1 `.batch.applyColMap`, D1–D3 in `.ingest.*`.
- Coverage gaps: dual-mode index, doc-ingest search, qp/qr, core process bodies, the native kx.test path.
- Decisions D1–D4 are needed first.

**Held until Nick says go**
- The shared subscriber helper (`reports/2026-11-04-subscriber-helper-spec.md`, R1–R17, decisions D1–D4). It also closes B6.
- The 15 unit-test fixes (above).
- The `ai_utilities.q` replacement (`hdb-index.q`).
- Out-of-tree components (`RA_COMPONENT_PATH`, `RA_APP`), the gateway differential against `di.torq.proc.gateway`, a discovery component, and `.hooks` for every `.z.*`.

**Housekeeping**
- `reports/2026-10-30-contract-unit.md`: tick the "Step 1 e2e proofs" box, now supported by the final regression.
- Fill the TBD counts in `reports/2026-11-04-fix-eod-index.md`.
- Run the `unit` CI job once on a real `kdbx` runner. The kx.test-native path has never run.
- Three stray files, `app/proclogs/q_20261105T1523*.log`, appeared in the main checkout from a q process started without `PROCESS_LOG_DIR`. Source unknown; delete if not wanted.
- GPU host: `~/tick-ref-test/tmp/cagra-stack` (1.2 GB) can be cleaned up. Disk on `/` grew about 40 GB during the session from something that wasn't ours, so check what else is writing there.

## 5. Constraints honoured
- Only the `architecture-decomposition-by-component` branch was worked on. No commit and no push.
- The reference repo's `git status` is clean, and the bmo-ai repo was untouched.
- On the EC2 host, work stayed under `~/tick-ref-test`, and the fresh copy `final-1105` was deleted afterwards.
- No foreign q or MCP process was killed.

## 6. Source reports
`2026-11-04-gw-routing-fix`, `-fix-launcher`, `-fix-eod-index`, `-deployment-combos`, `-checkpoint-eod-index`, `-checkpoint-qs-mcp`, `2026-11-05-e2e-verification`, `-unit-known-failures`, `-fix-mcp`, `-docs-sweep`, `-final-regression`, plus the specs `2026-11-04-subscriber-helper-spec` and `2026-11-04-unit-findings-requirements`.
