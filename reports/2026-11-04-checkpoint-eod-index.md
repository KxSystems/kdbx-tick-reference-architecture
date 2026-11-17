# Checkpoint — B1 / B2 / B6 fix (EOD partition fill, index rebuild policy, TP reconnect) — 2026-11-04

Branch `architecture-decomposition-by-component`, nothing committed or pushed. Work stopped at
Nick's request mid-regression; the tree loads. The full write-up (root causes, design, doc text)
is [reports/2026-11-04-fix-eod-index.md](2026-11-04-fix-eod-index.md); this file is the resume
point. Bug numbers refer to [reports/2026-11-04-deployment-combos.md](2026-11-04-deployment-combos.md).

## 1. Status per bug

### B1 (high) — partitions written at EOD miss tables: **done, regression partly run**

- Root cause: an HDB takes its table list from the LAST date partition; every writer (EOD
  `.Q.dpft`, intraday merge, batch, enrich, doc-ingest) wrote only its own tables, the realtime
  EOD deliberately skips an empty table over a partition another writer created (to avoid
  truncating it), and nothing reconciled the partitions. First EOD after a one-table batch date
  → `./2022.01.01/weather. OS reports: No such file`; with dual-mode the mirror image (today has
  no `content`/`vectors`, so they fall back to the HDB's in-memory schema stubs).
- Design: `.rdb.fillPartitions[root]` in `core/src/rdb.q` — a catalog-aware `.Q.chk`
  (union of tables across partitions ∩ `.catalog.partitioned`; schema from the latest partition
  holding the table; empty splay written only where a table dir is MISSING; sym file untouched;
  strays reported; `par.txt` delegated to `.Q.chk`). Called, trapped, by both EOD paths after
  their writes and before the HDB `\l .` signals: `.rdb.i.hdpf` (core) and the writedown
  `.rdb.eod`. Why: it completes the `eodTables` skip instead of removing it (the skip still
  protects another writer's rows); catalog-driven so a stray dir is never propagated; whole-root
  scan because the new tables may be missing from any older date (one `key` per partition).
  Single HDB root under query-scaling (every HDB_i mounts `$HDB_DIR`; dual-mode's per-process
  AIUROOT dirs hold index files, not partitions). IDB int-partitions need no fill (read per splay).

### B2 (high) — HDB restart after B1 empties the vector index: **done in code, dual-mode e2e NOT yet green**

- Root cause: `hdb-ext.q` `.hdb.aiu.loadOrBuild` read the live `vectors` rows unprotected; in
  the B1 state the table is the in-memory schema stub (0 rows), so "stale (disk 17 vs live 0),
  rebuilding" ran `.aiu.deleteTable` (removes the persisted copy) and persisted an empty index.
  `.hdb.aiu.indexVectors` (also the afterLoad `full` hook) read the live rows AFTER
  `deleteTable`; `.hdb.bm25.loadOrBuild` had the same shape.
- Design: pure `.hdb.aiu.rebuildDecision[persisted;loaded;live;empty]` →
  `` `keep|`rebuild|`refuse|`unavailable `` + reason, and `.hdb.aiu.verifiedEmpty[]` (table in
  `.Q.pt` AND counts 0 under protection). A failed live read keeps and SERVES the persisted copy
  (flag `.hdb.aiu.degraded`, capability `vectorIndexDegraded`, metric
  `hdb_vector_index_degraded`, `.hdb.aiu.status[]`), or withholds capability when nothing is
  persisted. `indexVectors` reads live rows BEFORE `deleteTable` and refuses an empty rebuild over
  a non-empty resident index unless verifiably empty. Same two guards on BM25. Why serve rather
  than withhold: the persisted copy is intact (the report confirmed 17 rows came back after
  `.Q.chk`); refusing every search was judged worse for a reference stack — written up as a
  trade-off in the README.
- Audit: gpu CAGRA is safe by construction (build only when the artifact is absent, no persist on
  an empty/failed build) — unchanged. doc-ingest partitions go through `.hdbw.savePart` which
  `.Q.chk`s — fine; its collection catalogue has the "failed load → empty → overwrite" pattern
  (`.ingest.loadCollections` / `.ingest.saveCollections`), NOT fixed (outside ownership), noted.
- **Caught late:** the first dual-mode harness run after the change died at HDB start —
  `and` is not short-circuit, so `(`vectorIDs in key `.hdb.bm25) and 0<count .hdb.bm25.vectorIDs`
  evaluated the undefined global on a fresh HDB. Fixed to a nested `$[...]`
  (`.hdb.bm25.indexVectors`). `hdb-ext.q` smoke-loads with `BUILD_INDEX` off after the fix (see §4);
  the dual-mode harnesses have NOT been rerun since.

### B6 (medium) — TP restart: 60 s resubscribe, RTE loses rows: **mitigation done, e2e green**

- Root cause: reconnect sits on the shared 60 s `.z.ts` tick; the RTE never replays.
- Design: `TP_RECONNECT_MS` (default 2000, floor 250). On disconnect (`.hooks.pc`) and on each
  reconnect tick while the handle is null, `rdb.q`/`rte.q` save the housekeeping period and lower
  `\t` to the cadence; the first successful reconnect restores it. 0 and already-fast periods are
  left alone; armed at startup if the TP is down. `core/utils/timer.q` untouched (q has one
  timer, so the only way to a faster reconnect is a temporarily faster tick). The one
  cadence-sensitive timer entry, the writedown flush, now rate-limits itself to one flush per
  `FLUSH_INTV_MIN` (`.rdb.i.flushDue`) so fast ticks do not fragment staging. Residual gap written
  down (RTE rows published while disconnected are never enriched) — real fix is the subscriber
  helper spec, not built.

## 2. Files changed (all uncommitted)

| File | Change |
|---|---|
| `core/src/rdb.q` | `.rdb.fillPartitions`; fill call in `.rdb.i.hdpf` (trapped via `@[{.rdb.fillPartitions x};…]`); `TP_RECONNECT_MS` helpers `.rdb.tpReconnectMs`, `.rdb.i.tpTimerSaved`, `.rdb.i.tpFastOn/Off`, `.rdb.tpFastReconnect`; timer entry `rdbReconnectTP` and `.hooks.pc[`rdbTp]` arm/restore; startup arming; gauge `rdb_tp_fast_reconnect`; header. `.rdb.hdbPeers`/`.rdb.addHdb` untouched |
| `core/src/rte.q` | same reconnect scheme under `.rte.*`; gauge `rte_tp_fast_reconnect`; header note on the residual gap |
| `components/intraday-writedown/src/rdb-writedown.q` | fill call in `.rdb.eod` after staging cleanup, before reload signals; `.rdb.lastFlushTick`, `.rdb.i.flushDue`, rate-limited `.timer.funcs[`rdbFlush]`; header |
| `components/dual-mode/src/hdb-ext.q` | rebuild policy block before `if[BUILD_INDEX;` (`.hdb.aiu.degraded`, `.i.degrade`, `.verifiedEmpty`, `.rebuildDecision`, `.status`); guarded `indexVectors`, rewritten `loadOrBuild`, guarded `bm25.indexVectors` / `bm25.loadOrBuild`; capability `vectorIndexDegraded`; metric `hdb_vector_index_degraded`; the short-circuit fix above |
| `components/intraday-writedown/README.md` | End of day: the fill and why; flush rate limit; Testing |
| `components/dual-mode/README.md` | Mechanics "Rebuild policy"; Trade-offs (degraded is served); Testing (Phase 7) |
| `tests/unit/rdb-partition-fill-test.q` | NEW, 24 assertions |
| `tests/unit/tp-reconnect-test.q` | NEW, 22 assertions |
| `components/dual-mode/tests/unit/index-rebuild-test.q` | NEW, 22 assertions |
| `components/intraday-writedown/tests/unit/eod-fill-test.q` | NEW, 18 assertions |
| `core/tests/e2e-test.q` | Phase 5: foreign one-table partition before EOD + 4 fill checks; Phase 7c: TP restart (9 checks) |
| `components/batch-ingest/tests/e2e-test.q` | Phase 4: 4 fill checks over the batch dates |
| `components/intraday-writedown/tests/e2e-test.q` | Phase 6: foreign partition (sym enumerated without `.Q.en`) + 3 fill checks; `HDB_DIR` read from env |
| `components/dual-mode/tests/e2e-test.q` | Phase 7: EOD, every table answers, stubs on disk, search, `restart.sh HDB`/`HDB_0`, index row count unchanged, not degraded, BM25 kept, search through GW |
| `reports/2026-11-04-fix-eod-index.md` | full report, counts marked TBD where not run |

Not touched: `core/utils/timer.q`, `core/src/hdb.q`, `core/scripts/*`, `OPERATIONS.md`,
`IMPLEMENTATION.md`, `components/query-scaling/*`, `components/mcp/*`, `components/gpu/src/*`,
`components/doc-ingest/src/*`, `tests/unit/run-unit.q`, other agents' suites.

## 3. Test state

### Unit (`q tests/unit/run-unit.q -q`)

My four suites: all green at the last run (24 + 22 + 22 + 18 = 86 assertions, 0 failed).
The failures the coordinator saw were the first drafts and are fixed:
- `rdb-partition-fill-test.q` "log row" check — the stubbed logger stores the format tuple, so
  the pattern now matches the `%d` format string and the tuple's counts; `'nyi` came from q's
  `like` rejecting a pattern with more than one `*` (the helper now uses `.ut.like`) and from
  `exec distinct date from <partitioned table>` (now `exec … from select date from t`).
  `\l` of the root also parsed a stray `notes.txt` as q; the file is removed before the mount.
- `tp-reconnect-test.q` — `system"t"` returns an int, expectations are now `2000i` etc.; same
  `like`/format fixes.
- `index-rebuild-test.q` — `delete pt from `.Q` is not allowed; `.Q.pt` is set directly.
- `writedown-test.q` (another agent's, 56 assertions) failed once because `.rdb.eod` referenced
  `.rdb.fillPartitions` before `@[...]` could trap it in that stubbed environment; the call is
  now `@[{.rdb.fillPartitions x}; …]` and that suite is green again.

Whole-run figure at the last full run: 948 assertions / 27 suites, 925 passed, 5 failed,
9 errors — every failure/error is in other agents' in-progress suites, none in files I touched:
`components/dual-mode/tests/unit/search-params-test.q`, `components/gpu/tests/unit/api-ext-test.q`,
`components/query-api/tests/unit/qsql-check-test.q`, `query-build-test.q` (all "suite failed to
load: .catalog.staging" — the shared `api-stub.q` / catalog work), and
`components/query-scaling/tests/unit/routing-test.q` (`.kxgw.queryThen` work in progress).
Not re-verified after the final `hdb-ext.q` fix beyond the four suites above.

### E2E assertions added (all written; run status per suite)

| Suite | Added | Run? |
|---|---|---|
| core Phase 5 (+5) and Phase 7c (+9) | foreign partition, fill checks, TP restart within 20 s, log replay, periods restored | run: **69/69** (baseline 55) |
| batch-ingest Phase 4 (+4) | `count weather` answers, both tables on both batch dates, stubs on disk, `all` | run: **57/57** (baseline 53) |
| intraday-writedown Phase 6 (+4) | foreign partition before EOD, merge-path fill checks | run: **60/60** (baseline 56) |
| dual-mode Phase 7 (+~12) | EOD, every table answers, stubs, search, writer HDB restart keeps index/BM25 counts, not degraded, GW search | **NOT valid yet**: plain and `--strict` ran before the short-circuit fix and died at HDB start (19/23 each, "HDB_PORT is listening" FAIL); `--scaled` was interrupted |

### Regression table

| Command | Baseline | Last result |
|---|---|---|
| `q tests/unit/run-unit.q -q` | — | 925/948 pass; all failures in other agents' suites (above) |
| `python3 -m unittest discover -s tests` | 35 | 35 OK |
| `python3 core/tests/run_e2e.py` | 55/55 | 69/69 |
| `python3 components/batch-ingest/tests/run_e2e.py` | 53/53 | 57/57 |
| `python3 components/intraday-writedown/tests/run_e2e.py` | 56/56 | 60/60 |
| `python3 components/dual-mode/tests/run_e2e.py` | 73/73 | 19/23 — HDB died (bug since fixed); rerun needed |
| `python3 components/dual-mode/tests/run_e2e.py --strict` | 73/73 | 19/23 — same; rerun needed |
| `python3 components/dual-mode/tests/run_e2e.py --scaled` | 76/76 | interrupted; not run |
| `python3 components/doc-ingest/tests/run_e2e.py` | 69/69 | not run |
| `python3 components/doc-ingest/tests/run_e2e.py --scaled` | 71/71 | not run |
| `python3 components/query-scaling/tests/run_e2e.py` | 69/69 | not run |
| `python3 components/query-scaling/tests/run_routing_e2e.py` | 41/42 | not run |

No q processes of mine are left (`pgrep -fl -- '-procName'` empty after the chain was stopped
and the interrupted harness shut its stack down).

## 4. Tree state

- `core/src/rdb.q`, `core/src/rte.q`, `rdb-writedown.q` load in the harnesses that ran (core,
  batch, intraday all green after the change).
- `components/dual-mode/src/hdb-ext.q` after the short-circuit fix: smoke-loaded standalone with
  `BUILD_INDEX` off (whole file parses, Core-integration section runs) and its unit suite passes;
  the `BUILD_INDEX` block's runtime path has only been exercised up to the bug that was fixed.
  Nothing is half-done or guarded-off.

## 5. Open decisions and assumptions

- Degraded index is SERVED (capability stays on, `vectorIndexDegraded` flags it) rather than
  withheld. Easy to flip: in `.hdb.aiu.loadOrBuild` the `` `refuse `` branch sets `.hdb.aiu.ready:1b`.
- The fast reconnect lowers `\t` for the whole process while the TP is down (q has one timer);
  other entries run faster meanwhile. Judged acceptable (idempotent/cheap entries; the writedown
  flush rate-limits itself). If that is not acceptable the alternative is a timer-divider in
  `core/utils/timer.q` (not mine to edit).
- `.rdb.fillPartitions` is a new core hook (additive). `core/VERSION` is already 1.2.0 in this
  tree from another agent's bump; it should be listed under that release and the RDB row of
  `core/README.md` "Extension points" updated (recommended, not done — the file is another
  agent's).
- Assumed single HDB root under query-scaling (checked in `components/query-scaling/scripts/hooks.sh`).
- The core e2e Phase 5 creates the sym file through `.Q.en` before the first EOD (safe: the RDB
  is the only writer before EOD); the intraday e2e deliberately avoids `.Q.en` (the writedown
  RDB flushes concurrently) and enumerates against the existing sym file instead.

## 6. Next steps, in order

```bash
cd ~/Git/reference-architectures/kdbx-tick-reference-architecture
git status --short                                   # expect the files in §2 (plus other agents' edits)
q tests/unit/run-unit.q -q                           # my 4 suites green; note others' in-progress failures
python3 -m unittest discover -s tests                # 35 OK
python3 components/dual-mode/tests/run_e2e.py        # expect >= 73 + ~12; Phase 7 is the B1/B2 repro
python3 components/dual-mode/tests/run_e2e.py --strict
python3 components/dual-mode/tests/run_e2e.py --scaled   # Phase 7 restarts HDB_0 (writer) and waits up to 90 s for QP_0 to reconnect
python3 components/doc-ingest/tests/run_e2e.py
python3 components/doc-ingest/tests/run_e2e.py --scaled
python3 components/query-scaling/tests/run_e2e.py
python3 components/query-scaling/tests/run_routing_e2e.py
python3 core/tests/run_e2e.py; python3 components/batch-ingest/tests/run_e2e.py; python3 components/intraday-writedown/tests/run_e2e.py   # re-confirm 69/57/60
```

1. If dual-mode Phase 7 fails on "restarted writer HDB is back and vector-capable within 90s"
   in `--scaled`, check `comp_query_scaling_restart HDB_0` relaunched with dual-mode's
   `core_args` (`-buildIndex 1 -vectorWriter 1`) — `restart.sh` runs every component's `env`
   hook first, so it should; otherwise lengthen the wait or restart through `monitor.sh`.
2. If Phase 7 fails on "row count unchanged", read the writer HDB log for `vectors index
   DEGRADED` / `Vectors index: … rebuilding` — the decision reason says which branch fired.
3. Fill the TBDs in `reports/2026-11-04-fix-eod-index.md` §Test evidence with the counts.
4. Hand the "Recommended documentation changes" section of that report to the docs agent
   (OPERATIONS.md §5 restart text, settings row `TP_RECONNECT_MS`, Known limits, Troubleshooting
   rows, `core/README.md` RDB hook row, CONTRIBUTING §2.5 note).
5. Optional follow-ups outside this task's ownership: doc-ingest collection-catalogue overwrite
   after a failed load (`.ingest.loadCollections` → make `saveCollections` refuse); a partition
   hint in the gpu `readCorpus` failure message.
6. Commit only when Nick asks.

## 7. Recommended OPERATIONS.md / doc changes so far

Verbatim text is in `reports/2026-11-04-fix-eod-index.md` → "Recommended documentation changes".
In short: §5 restart paragraph on `restart.sh TP` (seconds, RDB replays, RTE gap);
settings row `TP_RECONNECT_MS` (2000); Known limits paragraph on the EOD fill replacing any
"partition can miss a table" wording; three Troubleshooting rows (`No such file` from hdb →
`.Q.chk` + `reload-hdb.sh`; `vectors index DEGRADED` / `vectorIndexDegraded` → fix partitions,
`reload-hdb.sh --rebuild`, delete AIUROOT to force; `searchVec` empty after restart → check
`.hdb.aiu.status[]`); `core/README.md` RDB extension-points row gains `.rdb.fillPartitions`;
CONTRIBUTING §2.5 mentions the fast-cadence helpers in the RTE pattern.
