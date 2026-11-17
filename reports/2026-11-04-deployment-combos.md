# Deployment-combination bug hunt — 2026-11-04

**Status:** findings only. Nothing in this report has been fixed yet; fixes await Nick's
decision on scope.

**Setup:**
- Tested a private copy of HEAD 2fdb6bf (`git archive`), in the session scratchpad. That copy
  is from before the routing fix in reports/2026-11-04-gw-routing-fix.md.
- Every port was moved off the defaults: core from 7010, workers from 7040, MCP on 7800.
- One stack ran at a time, except the deliberate side-by-side tests.
- macOS. No GPU host (gpu was tested with `RA_SKIP_MODULE_CHECK=1`).
- Raw notes: `<scratchpad>/combos/notes.txt`.

## Results by composition

| Composition | Start (exit / time) | Smoke | Restart | Shutdown |
|---|---|---|---|---|
| core | 0 / 3 s | targets `all rdb hdb`; rdb/hdb/all, tier dictionary, bad target and bad tier, REST meta OK; EOD writes the partition; a full restart replays the TP log | RDB, HDB, GW, FH, RTE OK. TP: B6 | OK |
| intraday-writedown (1-min flush) | 0 / 3 s | tiers disjoint, `.watermark` present, EOD merges and clears the staging area, full restart recovers | CHAINED_RDB, IDB, RDB OK; `monitor.sh` restarts dead processes | OK |
| query-scaling -m 2 | 0 / 3 s, 14 processes | all targets go through the router; REST on its own port; `scale.sh status` OK | QP_0, RDB_1, HDB_0, REST_GW_0, QR, GW, HDB OK. RDB: B3 | OK |
| query-scaling -m 0 / -m abc | 0 / 4 s | no workers start, every query fails: B10 | — | OK |
| query-api | 0 / 2 s | `.api.*` OK; `system` calls rejected | GW OK | OK |
| batch-ingest | 0 / 3 s | load visible without a restart; append, overwrite and error paths OK; `reload-hdb.sh` OK | HDB OK | OK |
| dual-mode | 0 / 3 s | real pipeline: 17 chunks; searchVec, searchTokens and listIndexes OK | HDB and GW: the index loads from disk | OK. After an EOD, a full restart empties the index: B1, B2 |
| doc-ingest | 0 / 5 s | `.rag.*` OK, including the rejection cases; EOD OK | INGEST and HDB OK; collections survive a full restart | OK |
| gpu | refused, exit 1 (clear message) | with the skip: degrades as documented | HDB OK | OK |
| deploy | **accepted**: B7 | — | — | — |
| mcp | 0 / 11 s | health and ready OK; four tools; `kdbx_run_sql_query` always fails: B13 | MCP OK | also kills another stack's MCP: B4 |
| intraday-writedown + query-scaling -m 2 | 0 / 4 s | the known double count reproduces (documented) | RDB_1, IDB OK | OK |
| dual-mode + query-scaling -m 2, `VECTOR_HDB_COUNT=2` | 0 / 4 s | the reader links to the writer's index; search goes through both workers | HDB_1, HDB_0, QP_1 OK | OK. After EOD + restart: B1, B2 |
| query-scaling,dual-mode (reversed `-c` order) | 0 / 4 s | OK | — | OK |
| doc-ingest + query-scaling -m 2 | 0 / 6 s | rag OK; refresh reaches all 3 HDBs | INGEST, HDB_0 OK | OK |
| mcp + dual-mode | 0 / 28 s | 9 tools OK | GW restart: MCP reconnects | OK |
| batch-ingest + intraday-writedown | 0 / 3 s | after an EOD `count weather` errors: B1 | — | OK |
| `all -m 1` / `all -m 2` (with the skip) | 0 / 9 s / 6 s | every readiness check passes | several processes restarted, all OK | OK |
| custom component from `_template` | core-only works; with query-scaling "Unknown target" (fixed since by the routing fix) | | DEMO OK | OK |
| two stacks side by side; shutdown with no `-e` | — | each shutdown leaves the other stack's q processes alone | — | MCP: B4 |
| port held by a foreign process | exit 1 after 14 s | the other processes are left running (no rollback) | — | OK |

## Bugs by severity

All paths are relative to the repo root, at HEAD 2fdb6bf.

### B1 (high): partitions written at end of day can miss tables

Once a date has been loaded by batch-ingest, dual-mode or doc-ingest, the first end-of-day
save breaks queries to the HDB tier.

- **Repro:**
  ```
  ./core/scripts/startup.sh -e <env> -c batch-ingest,intraday-writedown
  batch-load.sh -t energy -d 2022.01.01
  # on the TP:
  .u.endofday[]
  # then:
  .kxgw.query[`all;"count weather"]
  ```
- **Observed:** the hdb result is the error `./2022.01.01/weather. OS reports: No such file`.
  With dual-mode, `count energy`, `count content` and `.api.query` over a date range fail the
  same way. Query-scaling stacks fail too.
- **Expected:** every partition carries every table, empty where it has no rows.
- **Where to look:**
  - `core/src/rdb.q:81-85` (`.rdb.i.hdpf`) saves table by table with `.Q.dpft` and never runs
    `.Q.chk`.
  - `rdb.q:69-75` deliberately skips writing empty tables.
  - The intraday merge in `components/intraday-writedown/src/rdb-writedown.q` (around line 100)
    has the same gap.
  - `.Q.chk` only runs at load time: `batch.q:523` and `enrich-load.q`.

### B2 (high): restarting the HDB after B1 empties the vector index

- **Repro:** dual-mode with the corpus loaded, then `.u.endofday[]`, then shut the stack down and
  start it again.
- **Observed:**
  - The log says `Persisted vectors index stale (disk 17 rows vs live 0); rebuilding`.
  - An empty index is saved over the good one, and `searchVec` then succeeds with no results.
  - Running `.Q.chk` and restarting the HDB rebuilt all 17 rows.
- **Where to look:** `components/dual-mode/src/hdb-ext.q:204-206`. When counting the live rows
  fails, the count is treated as 0 and the rebuild goes ahead. It should refuse instead.

### B3 (high/medium): restarting the RDB under query-scaling leaves HDBs stale after end of day

- **Repro:** `restart.sh RDB` on a query-scaling stack, then an end-of-day.
- **Observed:**
  - The TP promotes RDB_0 to leader, and the restarted core RDB also registers as a leader.
  - At end of day both try to save. The core RDB's save fails (`./sym. OS reports: No such
    file`) and it keeps the day's rows in memory.
  - RDB_0 reloads only its own HDB_0. The core HDB and HDB_1 keep stale data, so the router
    alternates between hdb results `0 0` and `30 31`.
- **Where to look:**
  - `components/query-scaling/src/tp-ext.q:15-24` (leader promotion);
  - `core/src/rdb.q:89,107-114`: a promoted follower's `-hdbPort` list holds only its own HDB.
- **Docs:** the query-scaling README only says "both save the same partition (last write wins)".

### B4 (medium): shutting down one stack kills another stack's MCP server

`shutdown.sh` and `restart.sh MCP` both do this.

- **Repro:** stack A with `-c mcp` on 7800 and stack B with `-c mcp` on 8100, both from the same
  checkout. Run `shutdown.sh -e A`: B's server goes down too. Reproduced twice.
- **Where to look:** `components/mcp/scripts/mcp.sh:109-111`. The
  `pgrep -f "$SERVER_DIR/.venv/bin/mcp-server"` fallback matches every stack's server. The status
  check at line 117 has the same problem.

### B5 (medium): startup reuses the previous run's worker and REST counts

- **Repro:** start with `-m 2`, shut down, then start with `-m 3` on the same directories.
- **Observed:**
  - The header says 2 workers but 3 start.
  - The leader RDB's reload list holds only 2 HDBs, so HDB_2 is never reloaded at end of day.
  - After `scale.sh up 1` and `rest-up 1`, a default start claims 2 workers and 2 REST adapters
    but starts 1 of each. The leader's reload list then names an HDB that doesn't exist.
- **Where to look:**
  - `components/query-scaling/scripts/hooks.sh:18-28` prefers the saved topology over `-m`.
  - `core/scripts/startup.sh:46` runs the env hooks before line 57 records the new topology.
  - dual-mode's reader links (`components/dual-mode/scripts/hooks.sh:23`) inherit the same
    problem.

### B6 (medium): after a TP restart the RDB and RTE wait up to 60 s, and the RTE loses rows

- **Repro:** `restart.sh TP` on a core stack.
- **Observed:**
  - The RDB and RTE resubscribe only on their 60 s timers.
  - The RDB replays the TP log, so the raw tables are complete.
  - The RTE never backfills: the TP log ends at energyRaw 129 / energy 105, so 24 enriched rows
    are lost for good.
- **Where to look:** `core/src/rte.q:179,199` (60 s timer, no replay) and the RDB's 60 s
  housekeeping timer. OPERATIONS.md §5 doesn't mention any of this. The outstanding
  subscriber-helper spec (reports/2026-11-04-subscriber-helper-spec.md, R2 and R7–R9) covers the
  same ground.

### B7 (low/medium): `-c deploy` and `-c _template` are accepted

- **Observed:** startup prints "core + deploy", records `COMPONENTS=deploy` in the topology and
  runs the stack. OPERATIONS.md says deploy is rejected.
- **Where to look:** `core/scripts/lib/launch.sh:149` (`ra_add_component`) has no guard. Only
  the `all` branch at line 168 skips them.

### B8 (low/medium): under query-scaling, a client lambda that computes on a `.kxgw.query` result loses its own result

- **Observed:**
  - `1+.kxgw.query[`rdb;"count energy"]` returns 15, not 16.
  - A lambda that runs searchVec and then a content lookup returns only the searchVec result.
- **Cause:** the deferred `-30!` reply in `components/query-scaling/src/gw-ext.q`. The routing
  fix's synchronous fallback covers only registered GW-local handlers, not ad-hoc lambdas that
  clients send.
- **Docs:** the query-scaling README says query-api "rides the router unchanged".
- **Still to check:** whether `.api.*` functions that post-process a `.kxgw.query` result are
  affected. `count .api.query[...]` returned the whole table.

### B9 (low): a `requires` cycle hangs startup forever

- **Repro:** throwaway components where a requires b and b requires a, or one that requires
  itself. Startup hangs with no output.
- **Where to look:** `core/scripts/lib/launch.sh:149-156`. A component is recorded only after
  its requirements have been resolved, so a cycle recurses forever.

### B10 (low): `-m 0` and a non-numeric `-m` are accepted

- **Observed:** no workers start, startup still reports "ready.", and every query fails with "No
  available QP workers".
- **Where to look:** `core/scripts/startup.sh:31` doesn't validate `-m`, and the readiness check
  `0<=count ...` at `components/query-scaling/scripts/hooks.sh:126` always passes.

### B11 (low): a relative `-e` path is resolved against the repo root

- **Repro:** from another directory, `$REPO/core/scripts/startup.sh -e rel.env` reports "Config
  file not found: rel.env" even though the file exists there.
- **Where to look:** `ra_init` changes to `$RA_HOME` (`launch.sh:40`) before `-e` is checked
  (line 50). Every script that sources the library is affected.

### B12 (low): starting the same stack twice reports success

- **Observed:** the duplicate processes die with "Address already in use", the health check finds
  the original processes, and startup prints "Stack started" with exit 0
  (`startup.sh:60-78`).
- **Related:** when a process really is dead, startup exits 1 but leaves the live ones running,
  with no rollback.

### B13 (low): the MCP tool `kdbx_run_sql_query` always fails

The GW has no SQL interface loaded (`.s.e`), and the tool sends a raw lambda to the GW
(`kdbx_run_sql_query.py:56`).

### Minor

- `restart.sh -e E RDB` fails with "Unknown procName: -e", because `$1` is read before the
  options are parsed (`restart.sh:13`).
- `-c all,mcp` fails with "Unknown component: all".
- `.api.tables[]` lists the staging table `energyRaw`, but `.api.meta` on it returns an error.
- `restart.sh MCP` doesn't wait for `/health`.
- `shutdown.sh` with no `-e` creates `app/proclogs` inside the checkout.

**Not reproduced:** in one mcp stack the core RDB disappeared, with nothing in its log and no
shutdown kill. Repeating the same steps didn't reproduce it, so it may have been killed from
outside.

## Doc mismatches

- **OPERATIONS.md:47, 170, 187** say gpu "starts and degrades" without the GPU modules. In fact
  `-c gpu` and `-c all` are refused without `kx.cuvs` and `kx.gpu` unless
  `RA_SKIP_MODULE_CHECK=1`, which OPERATIONS.md never mentions.
- **OPERATIONS.md:190** says `-c deploy` is rejected (B7).
- **OPERATIONS.md:197** says "a stack never kills the other's processes" (B4).
- **OPERATIONS.md:119-130** (restarts) doesn't cover the TP-restart stall and RTE row loss (B6),
  or the leader failover that `restart.sh RDB` triggers under query-scaling (B3).
- **MCP README lines 25 and 43** list a tool `kdbx_sim_search` that doesn't exist, and promise
  the client "never sees a tool that would fail" (B13).
- **query-scaling README** says query-api "rides the router unchanged", which hides B8.

## Behaved as documented

- The intraday-writedown + query-scaling double count.
- gpu without `kx.cuvs`, once the module check is skipped.
- The custom-target "Unknown target" defect, since fixed.
