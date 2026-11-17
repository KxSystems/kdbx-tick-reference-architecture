# Final regression: 2026-11-05 (core 1.2.0)

Branch `architecture-decomposition-by-component`, nothing committed. This pass is RESUME step 7:
the oracle, replays of the bug-hunt repros (B1–B13), a new-combination sweep, and Linux/GPU.

Setup:

- **Oracle.** Ran in the checkout, with `ORACLE_OUT` in the session scratchpad.
- **Steps 2 and 3.** Ran on a private copy of the current working tree: rsync without `.git`,
  `.venv`, `site` or caches. The dual-mode and MCP venvs were symlinked to the originals, and
  `DM_PYTHON` pointed at the original dual-mode venv.
  - Every port was moved off the defaults: core 7010–7020, workers from 7040, MCP 7800. The
    second stack for B4 used 7110+ and MCP 7810.
  - One stack at a time, except the deliberate B4 pair.
- **Linux.** Fresh rsync of the working tree to `~/tick-ref-test/final-1105` on the GPU host,
  using the host's existing uv Python 3.13 venv (by symlink). The directory was deleted afterwards.

Raw evidence is under `<scratchpad>/` (`oracle/`, `stacks/`, `sweep-results*.jsonl`,
`linux-final/`).

**No product code was changed.** I fixed nothing: the only defects found are test-side or are
design edges that need a decision (see "New findings").

## Step 1: oracle

`python3 tests/oracle/run_oracle.py --with-mcp`. It ran 21 minutes, with no other harness on the
host. The copied suites live under `tests/oracle/`; e2e_oracle works in a `mkdtemp` scratch
directory. The reference repository was not touched: its `git status` is clean and nothing in it
is newer than the run.

| Suite | Result | Baseline (last run) | Status |
|---|---|---|---|
| qsql-security-test.q | ALL PASS | ALL PASS | pass |
| api-test.q | 71/71 (+1 skipped) | 68/68 (+4) | pass; 3 searchVec/searchTokens "missing table/index" cases now pass instead of skipping; the remaining skip is searchVecGpu (gpu not attached) |
| ingest-test.q | 19/19 | 19/19 | pass |
| e2e (e2e_oracle.py) | **134/135**, 11 skipped (all `deliberate`) | 135/135 | **1 FAIL, test wrong (N2)** |
| rest-test.q (inside e2e) | 10/10 (+2 skipped) | 10/10 | pass |
| D1–D7 recorded reference defects | all 7 PASS | all PASS | pass |
| MCP canned suite (inside e2e) | 38 PASS, 1 SKIP (`kdbx_run_sql_query`, not registered) | 33 | pass; the SQL case is skipped by design (B13) |

The one failure is `MCP lists all ten kdbx tools` (`tests/oracle/e2e_oracle.py:726`, `len(tools) == 10`).

- With B13 gating, the server registers 8 tools against a dual-mode gateway.
  - Structured: `kdbx_meta`, `kdbx_query`, `kdbx_run_q_sql_query`.
  - Search: `kdbx_search`, `kdbx_search_content`, `kdbx_search_tokens`, `kdbx_hybrid_search`,
    `kdbx_list_indexes`.
- Two modules are skipped, and the server log names each reason:
  - `kdbx_run_sql_query` lacks `['SQL']`;
  - `kdbx_sim_search` lacks `['AI_LIBS']`.
- The product behaviour is the intended B13 design, so the test is wrong. It was not edited
  (outside my edit scope).

## Step 2: B1–B13 replays (private copy, ports off the defaults)

| Bug | Repro replayed | Result | Evidence |
|---|---|---|---|
| B1 | `-c batch-ingest`: `batch-load.sh -t energy -d 2022.01.01`, `.u.endofday[]`, `.kxgw.query[`all;"count weather"]` | **fixed** | `2022.01.01/` now holds energy, weather and weatherHeatIndex; `count weather` = `rdb 4, hdb 17`; `select count i by date from energy` on hdb = 2022.01.01 1228 / today 17 |
| B1 + intraday | same with `-c batch-ingest,intraday-writedown` (FLUSH_INTV_MIN=1, 70 s of flushes) | **fixed** | both partitions hold 3 tables; `all` = `rdb 6, hdb 73, idb 0`; no error |
| B1 + query-scaling | same with `-c batch-ingest,query-scaling -m 2` | **fixed** | 4 repeated `all` queries all `rdb 6, hdb 7`; HDB, HDB_0 and HDB_1 each `2026.11.05 7` |
| B2 | dual-mode: 17-chunk DUKES corpus (real model), probe search, EOD, full shutdown and startup | **fixed** | after EOD every partition has content/vectors/energy/weather (stubs filled); after the restart `count .hdb.aiu.indexedIDs` = 17, bm25 = 17, `degraded ""`, vectorCapable 1b; the log says "Loaded persisted vectors index from disk: 17 rows (skipped HNSW rebuild)"; the probe vectorID is first before EOD, after EOD and after the restart |
| B3 | query-scaling -m 2: `restart.sh RDB`, then EOD | **fixed** | the restarted core RDB rejoins with MAIN_FLAG 0b; RDB_0 is leader; `.u.RDB_HDBS` holds the union (7012, 7041, 7044); after EOD HDB, HDB_0 and HDB_1 all count 33; six routed `hdb` counts are all 33; `.rdb.eodFailed` null on all three; no "SAVE FAILED" |
| B4 | two `-c mcp` stacks from one checkout (MCP 7800/7810); `restart.sh MCP -e A`, then `shutdown.sh -e A` | **fixed** | `restart.sh MCP` returned in 5 s after "Waiting for the MCP server /health... ready."; after A's shutdown: A `/health` 000, B 200, `mcp.sh status -e B` running, `-e A` not running (exit 1); B's 6 q processes untouched |
| B5 | `-m 2` run, then `-m 3` on the same dirs; then `scale.sh up 1`, `rest-up 1`, default start | **fixed** | `-m 3`: header "3 worker triplet(s)", 17 OK, the leader's `hdbPort` = 7012 7041 7044 7047, `.u.RDB_HDBS` has RDB_2. After scale-up (`SCALE=4 REST_GW_COUNT=2`) a default start prints "[1] (default...)" and "1 worker triplet(s), 1 REST adapter(s)", 11 OK, leader list 7012 7041, record rewritten `SCALE=1 REST_GW_COUNT=1` |
| B6 | core: `restart.sh TP` | **fixed (mitigation); RTE gap remains as documented** | RDB "TP back" and RTE "Connected to TP ... subscribed" 2 s after the kill; TP `.u.w` has energy and energyRaw back within 2 s; both timers back to 60000 and `tpFastReconnect` 0b. Residual: TP log energyRaw 35 vs RDB energy 32, so 3 raw rows were never enriched (OPERATIONS.md §5 documents this) |
| B7 | `-c deploy`, `-c _template`, `-c query-scaling,deploy` | **fixed** | each exits 1 with "Component deploy is not attachable — it is the packaging layer..." or "Component _template is not attachable: components/_* are templates to copy..." |
| B8 | query-scaling -m 2, FH paused | **fixed** | `.kxgw.query[`rdb;"count energy"]` = 18, `1+.kxgw.query[...]` = 19, a two-query lambda returns `a 18, b 1260, sum 1278`, client `.kxgw.queryThen[`rdb;"count energy";{x+100}]` = 118. The GW logs exactly 3 "Synchronous .kxgw.query ... compose with .kxgw.queryThen" warnings (the composing messages only). Direct `.api.*` calls stay deferred: **0** such warnings in the GW logs of the query-api/dual-mode/mcp/all stacks under `-m 2` in step 3, including the MCP tools' direct calls |
| B9 | throwaway components a→b→a and self→self | **fixed** | exit 1: "Component requires cycle: zcyca -> zcycb -> zcyca (fix .comp.requires ...)" and "zself -> zself" |
| B10 | `-m 0`, `abc`, `01`, `-1` | **fixed** | exit 1, "Invalid -m '<v>': the scale must be a positive integer"; nothing created |
| B11 | `startup.sh -e env` from the env's own directory | **fixed** | exit 0, `Config: [<absolute path>]`, 6 OK |
| B12 | second `startup.sh -e env` on the live stack | **fixed** | exit 1, "ERROR: this stack is already running", 5 `[UP]` lines, nothing launched (GW `.z.i` unchanged). Foreign holder of HDB_PORT: exit 1 at once with "[BUSY] HDB port 7012 is already in use by another process ... nothing was started"; 0 processes left |
| B13 | core + mcp; mcp + dual-mode | **fixed** | core: 3 tools (meta, query, run_q_sql); a call to `kdbx_run_sql_query` returns "Unknown tool"; the log has "Skipping module 'kdbx_run_sql_query': the connected process lacks ['SQL']". With dual-mode: 8 tools, no SQL or raw-table tools |
| minor: `restart.sh -e E RDB` | | **fixed** | restarts RDB |
| minor: `-c all,mcp` | | **fixed** | accepted (dry run lists all components) |
| minor: `.api.tables` lists energyRaw | | **fixed** | `.api.tables` = energy weather weatherHeatIndex (+ content vectors with dual-mode); `.api.meta` answers for every listed table; energyRaw → "Unknown table: energyRaw" |
| minor: `restart.sh MCP` doesn't wait | | **fixed** | see B4 |
| minor: shutdown with no `-e` creates `app/proclogs` | | **fixed** | no `app/` in the copy afterwards |

### Custom component from `_template`

The throwaway component was `components/zdemo` in the copy, deleted afterwards. Its GW extension
registers three targets with `.kxgw.addTarget`:

- `demoEcho`, local;
- `demoCount`, a `.kxgw.queryThen` onto `rdb`;
- `demoChain`, two nested `queryThen` steps, rdb then hdb.

| Run | Result |
|---|---|
| core only (`-c zdemo`) | pass. `.kxgw.targets` = all rdb hdb demoEcho demoCount demoChain; echo returns `via gwLocal`; demoCount returns `n 2`; demoChain returns `rdb 2, hdb 0`; an unknown target's error lists the demo targets |
| `-c zdemo,query-scaling -m 2` | pass. Same answers (demoCount 5, demoChain `rdb 5, hdb 0`, matching `.kxgw.query[`rdb;...]` 5); `1+.kxgw.query[`demoCount;...]` composes correctly (one sync warning, as designed); `.kxgw.queryThen[`demoChain;...;{x`rdb}]` = 5; after `restart.sh GW` demoChain answers again; 0 sync warnings for the target calls themselves |

## Step 3: new-combination sweep (private copy, macOS)

Each composition ran through the same steps:

1. startup (exit code and time);
2. a smoke query, one direct call per GW target (every tier with a table it holds, `all`,
   `searchVec`/`searchTokens`/`listIndexes` with dual-mode and the corpus loaded, `.api.query`
   and `.api.meta` on every `.api.tables` entry with query-api, `.rag.ping` with doc-ingest, MCP
   tool list plus a `kdbx_query` call with mcp);
3. `restart.sh` of one process of every type, waiting for `monitor.sh` healthy and re-running the
   smoke query until it passed (up to 80 s);
4. EOD, then the smoke query again, and the logs checked for "SAVE FAILED";
5. `shutdown.sh` with two decoys from the same checkout running: an `RDB` on port 7197 and a
   `ZZDECOY` process.

Batch-ingest stacks loaded energy 2022.01.01 first. Dual-mode stacks loaded the DUKES corpus with
the real model. Driver: `<scratchpad>/bin/sweep.py`.

| Composition | Start (exit / time) | Smoke passes | Restarts (each healthy, smoke green) | GW recovery > 5 s | Shutdown scope | MCP tools | Status |
|---|---|---|---|---|---|---|---|
| core | 0 / 2.6 s, 6 OK | 8/8 | TP RDB HDB FH RTE GW | RDB 58 s, HDB 59 s (N4) | 0 left, decoys 2/2 alive, all ports closed | - | pass |
| intraday-writedown | 0 / 2.8 s, 8 OK | 10/10 | + IDB CHAINED_RDB | HDB 57, IDB 59, CHAINED_RDB 59 s | clean | - | pass |
| query-scaling -m 2 | 0 / 3.6 s, 14 OK | 13/13 | + QR RDB_0 HDB_0 QP_0 REST_GW_0 | - | clean | - | pass |
| query-api | 0 / 2.6 s, 6 OK | 8/8 | 6 types | RDB 57, HDB 59 s | clean | - | pass |
| query-api,query-scaling -m 2 | 0 / 3.6 s, 14 OK | 13/13 | 11 types | - | clean | - | pass |
| batch-ingest | 0 / 2.6 s, 6 OK | 8/8 | 6 types | RDB 57, HDB 59 s | clean | - | pass |
| dual-mode | 0 / 2.7 s, 6 OK | 8/8 | 6 types | RDB 51, HDB 59 s | clean | - | pass (rerun*) |
| dual-mode,query-scaling -m 2, VECTOR_HDB_COUNT=2 | 0 / 3.8 s, 14 OK | 13/13 | 11 types | - | clean | - | pass (rerun*) |
| query-scaling,dual-mode -m 2 (reversed) | 0 / 3.7 s, 14 OK | 13/13 | 11 types | - | clean | - | pass |
| doc-ingest | 0 / 4.9 s, 7 OK | 9/9 | + INGEST | RDB 55, HDB 59 s | clean | - | pass (rerun*) |
| doc-ingest,query-scaling -m 2 | 0 / 5.4 s, 15 OK | 14/14 | 12 types | - | clean | - | pass (rerun*) |
| mcp | 0 / 7.9 s, 6 OK | 8/8 | 6 types | RDB 53, HDB 59 s | clean | 3 before and after restarts | pass |
| mcp,dual-mode | 0 / 18.2 s, 6 OK | 8/8 | 6 types | RDB 31, HDB 59 s | clean | 8 / 8 | pass |
| mcp,dual-mode,query-scaling -m 2 | 0 / 7.0 s, 14 OK | 13/13 | 11 types | - | clean | 8 / 8 | pass |
| intraday-writedown,query-scaling -m 2 | 0 / 4.1 s, 16 OK | 15/15 | 13 types | IDB 6 s | clean | - | pass |
| batch-ingest,intraday-writedown | 0 / 3.2 s, 8 OK | 10/10 | 8 types | HDB 57, IDB 59, CHAINED_RDB 59 s | clean | - | pass |
| doc-ingest,dual-mode | 0 / 6.3 s, 7 OK | 9/9 | 7 types | RDB 45, HDB 59 s | clean | - | pass |
| gpu (no kx.cuvs) | **1** / 0.1 s, refused: "Component gpu needs KDB-X module kx.cuvs ... (or set RA_SKIP_MODULE_CHECK=1)" | - | - | - | nothing started | - | pass (expected refusal) |
| gpu, RA_SKIP_MODULE_CHECK=1 | 0 / 2.7 s, 6 OK | 8/8 | 6 types | RDB 57, HDB 59 s | clean | - | pass (logs the documented "kx.cuvs module unavailable" degradation) |
| all -m 1, skip | 0 / 19.7 s, 14 OK | 16/16 | 14 types | - | clean | 8 / 8 | pass |
| all -m 2, skip | 0 / 19.0 s, 17 OK | 16/16 | 14 types | - | clean | 8 / 8 | pass |
| (also) `-c query-api,query-scaling -m 2` REST | | `/energy/meta` on REST_PORT 200 with JSON; GW port 404 (GW runs `-noRest` under query-scaling, as documented) | | | | | pass |

\* The first sweep run marked dual-mode, dual-mode,query-scaling, doc-ingest and
doc-ingest,query-scaling as FAIL. In all four cases my smoke client was wrong, not the product:

- it expected an envelope from `.api.searchTokens`, which is documented to return a bare table;
- it treated "no vectors loaded" in a doc-ingest stack without a corpus as a failure.

I fixed the client and reran all four: all pass. In the first run, every restart and EOD in those
four stacks was healthy, and searchTokens returned three rows every time.

Process logs: no "SAVE FAILED", and no `error` lines other than the documented gpu degradation.
The warnings are the expected reconnect and promotion lines, for example "RDB [RDB] asked to be
leader but [RDB_N] holds the role — registering it as a follower" after the RDB restart. Nothing
new from the 11-04 changes showed up:

- `queryThen` deferral: no sync fallback for direct calls;
- leader logic: one leader, every EOD saved;
- `fillPartitions`: every EOD filled the partitions;
- `TP_RECONNECT_MS`: subscribers back in about 2 s;
- launcher refusals: all as designed.

`monitor.sh status` does not list `MCP` (it is not a q process), so the sweep's restart loop did
not cover it. `restart.sh MCP` was covered in B4.

## Step 4: Linux / GPU host

The host was unreachable at 10:20 (ssh timeout) and reachable at 11:47 EST. The run used a fresh
rsync to `~/tick-ref-test/final-1105`, the host's dual-mode venv by symlink, and a fresh MCP venv
in that directory (`uv sync --frozen`). The runner was `tmp/run.sh`, a copy of the earlier
`run-harness.sh` pointed at the new directory. Host: NVIDIA L4, bash 5.3, kx.cuvs at
`~/.kx/mod/kx/cuvs`.

| Harness | Linux result | Baseline | Status |
|---|---|---|---|
| core/tests/run_e2e.py | **67/69** in 3 of 6 runs, 69/69 in 3 | 69 | **flaky: N1** (Phase 7c "RDB replayed today's log after the TP restart ... got: 4") |
| query-scaling run_e2e.py | 79/79 | 79 | pass |
| run_routing_e2e.py | core 55/55, scaled 62/62 | 55/62 | pass |
| intraday-writedown | 60/60 | 60 | pass |
| batch-ingest | 57/57 | 57 | pass |
| query-api plain / --scaled | 60/60, 60/60 | 60/60 | pass |
| dual-mode plain / --strict / --scaled | 84/84, 84/84, 87/87 | 84/84/87 | pass (real model) |
| doc-ingest plain / --scaled | 69/69, 71/71 | 69/71 | pass |
| mcp / --with-dual-mode | 73/73, 79/79 | 73/79 | pass |
| gpu / --scaled (plain env) | 60/60, 65/65 (kx.gpu VWAP check SKIPPED: `libcurand.so.10` not on the library path) | 61/66 | env: N3 |
| gpu / --scaled with `LD_LIBRARY_PATH=~/miniforge3/lib` | **61/61, 66/66** ("gpu-benchmark: GPU path", "cpu-vs-gpu VWAP: CPU and GPU results match") | 61/66 | pass |
| query-scaling run_lifecycle_e2e.py | 35/35 | 35 | pass |
| `q tests/unit/run-unit.q -q` | 1400 assertions in 30 suites: 1386 pass, 0 fail, 0 errors, 14 skipped | (mac 1320) | pass (the unit agent has since added suites) |
| `python3 -m unittest discover -s tests` | 35 OK | 35 | pass. A first run had 4 errors because my rsync excluded `tick/` and `tick-x/`, which test_lifecycle needs; rerun after syncing them: OK |

The gpu run on a real GPU host covered:

- **`searchVecGpu` as a routed target**, in the scaled run:
  - "searchVecGpu target registered on the GW";
  - "the GPU index name routes to searchVecGpu";
  - "non-designated worker HDB_1 is not a GPU server";
  - "the GW serves the cagra index once the worker advertises cuvsCapable (within 30s)".
- The full CAGRA build, persist and search path.

The unit findings G2 and G3 were checked on the host with kx.cuvs loaded through `cuvs_run`:

- **G2 is still open.** `.hdb.cuvs.i.envB` with `CUVS_SEARCH_PERSISTENT=1` returns `0b`
  (`"1"~v` compares a char atom with getenv's vector), so the setting cannot be switched on.
- **G3 is latent on the GPU host.** `.cuvs.cagra.normalize` handles both real and float input:
  `(3 4;0 2)` becomes `(0.6 0.8e;0 1e)`, so the broken q fallback is never reached. A zero row
  comes back as `0N 0Ne`.
- Both are pinned as repro assertions in `components/gpu/tests/unit/api-ext-test.q` and are listed
  as "build on Nick's go" in reports/2026-11-04-unit-findings-requirements.md. I did not fix them:
  the fix would flip the unit agent's pinned assertions.

Host cleanup:

- I deleted `~/tick-ref-test/final-1105` after removing the venv symlink first; the shared venv
  target is intact.
- No q or MCP processes of mine are left.
- Nothing else under `~/tick-ref-test` was touched.
- The only residue is two small new entries in `~/.cache/uv/archive-v0`, from the MCP venv sync.
- Disk use on `/` rose about 40 GB during the session, from something other than this work: my
  directory was 5.1 GB and deleted, and usage kept growing while nothing of mine ran. Flagging it
  in case another user's job is filling the disk.

## New findings

| # | Severity | Product or test | Summary | Repro | Suspected location |
|---|---|---|---|---|---|
| N1 | medium (product edge) / flaky test | both | **A TP restart after a manual `.u.endofday[]` goes back to the calendar date.** The TP reopens the pre-EOD log, and the RDB replays the day it has already saved, so the post-EOD rows drop out of its memory. They exist only in the next day's TP log, and nothing replays them until that day's log is reopened. The new core Phase 7c (B6) check trips on this: it compares the post-EOD count with the replay of the restarted TP's log. It fails on Linux in about half the runs ("got: 4"); on macOS (3/3 here and the 11-05 verification) the two counts happened to coincide. | Deterministic on macOS: core stack, pause FH, `.u.endofday[]` (TP `.u.d`=2026.11.06), FH 3 s (RDB energy 4), `restart.sh TP` → TP `.u.d`=2026.11.05, `.u.i` 28, RDB energy 7 (the pre-EOD count, already in the HDB); both `tpLog2026.11.05` and `tpLog2026.11.06` exist | `core/src/tick.q:59` (`d::.z.D` in `.u.tick`). Test: `core/tests/e2e-test.q:184-195` (Phase 7c runs after the forced EOD in Phase 5) |
| N2 | low | test | The oracle expects 10 MCP tools; with B13 gating there are 8 against a dual-mode gateway | `run_oracle.py --with-mcp` | `tests/oracle/e2e_oracle.py:726` |
| N3 | low | test environment | Off its alias, the gpu e2e's kx.gpu benchmark runs CPU-only on the GPU host: `use`kx.gpu` needs `libcurand.so.10` (in `~/miniforge3/lib`), which only the interactive `q` alias in `.bashrc` puts on the path. The VWAP check SKIPs, giving 60/65 instead of 61/66 | `components/gpu/tests/run_e2e.py` without `LD_LIBRARY_PATH` | `components/gpu/tests/e2e-test.q:168,174` run `q` directly; routing them through `cuvs-env.sh`'s `cuvs_run` (as the HDB is) would make the GPU path independent of the shell |
| N4 | low (documented) | product, as documented | After `restart.sh RDB/HDB/IDB/CHAINED_RDB` in a stack without query-scaling, the GW answers "No available RDB/HDB" for up to 60 s (measured 31–59 s): the tier reconnect runs on the 60 s housekeeping tick. Under query-scaling, worker restarts recover in 2–6 s | sweep, every core-mode stack | `core/src/gw.q:238-246`. OPERATIONS.md:145 documents it; an enhancement would apply the `TP_RECONNECT_MS` scheme to `.hooks.pc[`gwConnections]` |
| (obs.) | info | - | `.api.searchTokens` returns a bare table; `.api.searchVec` returns a `success`/`result`/`error` envelope. Both are documented, but a client has to handle both shapes | - | `components/dual-mode/src/gw-ext.q:97` |
| (obs.) | info | not mine | The main checkout's `app/proclogs/` gained three `q_20261105T1523*.log` files (10:23–10:24 local): a q started without `-procName`/`PROCESS_LOG_DIR` loaded `config/catalog.q`. My stacks ran only in the private copy, so this is probably another agent's run | - | - |

## Fixes made

None. Every failure was either test-side (N2, N3, my own smoke client, my rsync exclude) or a
design edge needing a decision (N1). G2 and G3 are small and clear, but they are pinned by repro
assertions in the unit suite, which another agent owns, and they await Nick's go.

Test or harness corrections I made only in my scratch tooling: the smoke predicates for
searchTokens and the empty corpus. No repository file other than this report was written.

## Unresolved

1. **N1**: choose between two fixes.
   - The test only: run Phase 7c before the forced EOD, or compare against the replay of the
     restarted TP's current log.
   - The TP as well: on boot take `d` as the later of `.z.D` and the newest `tpLog<date>` in
     `TPLOG_DIR`. Then add an OPERATIONS.md note that a TP restart after a manual EOD rolls back
     to the calendar date.
2. **N2**: update `tests/oracle/e2e_oracle.py:726` to expect the 8-tool set, the 3 structured
   tools plus the 5 search tools.
3. **N3**: run the gpu suite's kx.gpu benchmark through `cuvs_run`, or document that the GPU
   numbers need `LD_LIBRARY_PATH=~/miniforge3/lib` on the harness.
4. **G2/G3** are still open: G2 reproduced on Linux, G3 is latent with kx.cuvs. Their unit repro
   assertions must flip together with the fixes.
5. The leader choice on failover is still non-deterministic (open from the 11-05 verification).
   It was not re-examined beyond the B3 check.
6. Pre-existing and documented: the RTE does not replay after a TP restart (B6 residual, 3 of 35
   rows in the replay), and the GW reconnects on a 60 s tick (N4).

Nothing of mine is left running locally or on the host. Locally: `ps` shows no process with the
scratchpad path, `pgrep mcp-server` is empty, and nothing listens on 7010–7199 or 7800–7899. On
the host, `pgrep -fa final-1105` is empty.
