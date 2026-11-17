# Fix: EOD partition fill, index rebuild policy, TP reconnect cadence — 2026-11-04

Bugs B1, B2 and B6 of [reports/2026-11-04-deployment-combos.md](2026-11-04-deployment-combos.md),
on branch `architecture-decomposition-by-component` (nothing committed). Line numbers in the bug
report are from HEAD 2fdb6bf; the tree has moved, so every reference below is by symbol.

## Summary

| Bug | Root cause | Change |
|---|---|---|
| B1 (high) partitions written at EOD miss tables | an HDB takes its table list from the LAST date partition; every writer (EOD `.Q.dpft`, intraday merge, batch, enrich, doc-ingest) wrote only its own tables, and the realtime EOD deliberately skips an empty table whose partition already exists; nobody reconciled the partitions afterwards | `.rdb.fillPartitions` in `core/src/rdb.q`, a catalog-aware `.Q.chk`, run by both EOD paths after their writes and before the HDB reload signals |
| B2 (high) HDB restart after B1 empties the vector index | `.hdb.aiu.loadOrBuild` read the live row count unprotected; with B1 the `vectors` table was the HDB's in-memory schema stub (0 rows) so "disk 17 vs live 0 — rebuilding" destroyed the persisted index and persisted an empty one | pure `.hdb.aiu.rebuildDecision` + `.hdb.aiu.verifiedEmpty`: a live read that fails, or reads 0 rows from a table that is not verifiably empty, keeps and serves the persisted copy flagged degraded; `indexVectors` reads the live rows BEFORE `deleteTable`; same policy for BM25 |
| B6 (medium, mitigation) after `restart.sh TP` the RDB and RTE wait up to 60 s, the RTE loses rows | reconnect lives on the 60 s housekeeping tick; the RTE is stateless and never replays | `TP_RECONNECT_MS` (default 2000): on disconnect the housekeeping period drops to it and is restored on reconnect, in `rdb.q` and `rte.q`; the writedown flush timer entry rate-limits itself so the fast ticks do not fragment staging. The RTE gap (rows published while it was disconnected are never enriched) remains and is written down for the docs sweep |

## B1 — partitions written at end of day can miss tables

### Root cause

A partitioned kdb+ database derives its table list from the latest partition directory
(`.Q.pt`). Any partition that lacks one of those tables makes every query touching that table
fail with `./<date>/<table>. OS reports: No such file`. In this repository five writers share
`HDB_DIR`:

- the realtime EOD (`.rdb.i.hdpf` → `.Q.dpft` per table), which also — deliberately, see the
  comment on `.rdb.i.eodTables` — does not write an empty table over a partition another writer
  already created, because that silently truncated the other writer's data;
- the intraday merge (`components/intraday-writedown/src/rdb-writedown.q` `.rdb.eod`), which
  writes a table only when the staged int-partitions hold rows for it;
- `batch-load.sh` (`batch.q`), `enrich.sh` (`enrich-load.q`) and the doc-ingest writer
  (`.hdbw.savePart`), which all run `.Q.chk` after their own write.

The repro `batch-load.sh -t energy -d 2022.01.01` into an empty HDB followed by `.u.endofday[]`:
`2022.01.01/` holds `energy` only (the batch `.Q.chk` had nothing to copy from), the EOD writes
`energy weather weatherHeatIndex` under today, the HDB's table list now has `weather`, and
`2022.01.01/weather` does not exist. With dual-mode the mirror image: the document dates hold
`content`/`vectors` and today's EOD partition does not, so `vectors` drops out of the HDB's
table list and the in-memory schema stub (0 rows) takes its place — which is what B2 then
rebuilt from.

### Change

`core/src/rdb.q` gains `.rdb.fillPartitions[root]` (documented in the file header as an
extension point):

- lists the date-named directories under `root`, the tables each holds, and takes
  `want := .catalog.partitioned inter (union of tables seen)`;
- for every `(partition; table)` pair missing, writes `0!select from 0#get <latest partition
  holding that table>/<table>/` — an empty splay whose enumerated columns reference the
  existing sym file, which is never rewritten;
- never touches an existing table dir (the `.rdb.i.eodTables` intent is preserved: that skip
  still protects another writer's rows, and the fill completes it by adding the stub the skip
  left out), never invents a table that no partition holds (the HDB then keeps its in-memory
  schema stub, which answers 0 rows without error), ignores and reports table dirs the catalog
  does not list, ignores non-date entries (`sym`, `ingestState/`, plain files);
- one `key` per partition plus one write per stub, so the cost is a directory listing per
  partition at any partition count; `par.txt` roots are delegated to `.Q.chk`;
- returns the pairs written and logs them.

Both EOD paths call it, trapped, after their own writes and before any HDB is told to reload:
`.rdb.i.hdpf` (core) and the writedown `.rdb.eod` (after the merge and the staging cleanup).
A fill failure is logged and the reload still happens.

Design points considered:

- *Catalog-driven vs `.Q.chk`*: `.Q.chk` propagates every table dir it sees and knows nothing
  about the catalog; the fill restricts itself to `.catalog.partitioned` and reports strays.
  Otherwise the algorithm is `.Q.chk`'s (union across partitions, schema from the latest copy).
- *All partitions vs only the dates written*: the newly written tables may be missing from any
  older date, and the older dates' tables from today, so the whole root is scanned; the scan
  is one `key` per partition.
- *Sym file*: untouched. A stub's symbol columns are already enumerated (they come from a disk
  copy); `.Q.en` is not involved.
- *HDB reload*: the fill runs before the `\l .` signals so the reloaded view is consistent on
  the first reload; the HDB-side afterLoad hooks do not run on the EOD `\l .` (unchanged).
- *query-scaling*: every `HDB_i` and the core HDB mount the same `HDB_DIR`
  (`components/query-scaling/scripts/hooks.sh` passes `-hdbDir "$HDB_DIR"` to each), and
  dual-mode's per-process `AIUROOT` directories hold index files, not partitions — so there is
  one root to fill. Only the leader writes; followers clear memory (the promoted-follower case
  is B3, another agent's).
- *Batch loads that create dates the RDB never writes*: covered — the fill runs over the whole
  root at the next EOD, and `batch.q` / `enrich-load.q` / `.hdbw.savePart` already `.Q.chk`
  after their own writes, so between loads the only gap is a load into an HDB with no other
  partitions, which the next EOD closes.
- *Intraday int-partitions*: the IDB reads each `today/<i>/<table>/` splay individually
  (`.idb.get`, `()` when absent), so int-partitions need no fill.

### Evidence

- Unit: `tests/unit/rdb-partition-fill-test.q` (24 assertions): three writers' partitions,
  stray table dir, non-partition dir and file at the root, stubs' schema and enumeration,
  existing dirs untouched, no invention, idempotent, string/empty/missing roots; the filled
  root mounted with `\l` and every table queried on every date.
  `components/intraday-writedown/tests/unit/eod-fill-test.q` (18): the merge-path EOD against a
  foreign one-table date, stubs both ways, the fill logged before the reload signal, a later
  day back-filling, `-noPersist` untouched, mounted root; plus the flush rate limit.
- E2E: core `Phase 5` writes a one-table foreign partition before `.u.endofday[]` and asserts
  `count weather` on `hdb` answers, the foreign date answers 0 for the tables it never held,
  stubs on disk, today's partition complete. `components/batch-ingest` Phase 4 asserts the
  same over the two batch dates (`count weather`, both tables on both dates, `all` target).
  `components/intraday-writedown` Phase 6 does it through the merge path. `components/dual-mode`
  Phase 7 asserts `count content/vectors/energy/weather` all answer after EOD, today carries
  content/vectors stubs and the document dates carry energy/weather.

## B2 — restarting the HDB after B1 empties the vector index

### Root cause

`components/dual-mode/src/hdb-ext.q` `.hdb.aiu.loadOrBuild` (writer startup):
`lens:select vectorID, n:count each denseVector from .dm.vectors` ran unprotected, then
`if[not match; "stale (disk N vs live M); rebuilding"; .hdb.aiu.indexVectors[]]`. In the B1
state `vectors` is the HDB's in-memory schema stub (hdb.q loads the schemas before `\l`, and the
latest partition had no `vectors`), so the live read returned 0 rows, the index was declared
stale, and `indexVectors` ran `.aiu.deleteTable` (which removes the persisted copy) and then
"No vectors rows yet — index empty but ready": `searchVec` succeeded with no results. Had the
read errored instead of reading 0, the same function would have thrown after `deleteTable`,
leaving no index at all. `.hdb.bm25.loadOrBuild` had the same shape; the afterLoad `full`
hook (`reload-hdb.sh --rebuild`) reached `indexVectors` directly with the same exposure.

### Change

In `hdb-ext.q`, outside the `BUILD_INDEX` block so they are pure and loadable alone:

- `.hdb.aiu.verifiedEmpty[]`: `vectors` is in `.Q.pt` (mounted from disk, present in the last
  partition) AND counts zero rows under protection. The in-memory stub and a root with no
  partitions are not verifiable.
- `.hdb.aiu.rebuildDecision[persisted; loaded; live; empty]` → `` (`keep|`rebuild|`refuse|`unavailable; reason) ``:
  live read failed → `refuse` if a persisted copy is resident (serve it, degraded) else
  `unavailable`; persisted = live → `keep`; live 0 rows, persisted non-empty, not verifiably
  empty → `refuse`; otherwise `rebuild` (including a legitimate empty first build).
- `.hdb.aiu.degraded` (reason string, `""` when healthy), `.hdb.aiu.i.degrade[m]` (sets it and
  logs an error pointing at the partitions and at deleting `AIUROOT` to force a rebuild),
  `.hdb.aiu.status[]` (`ready`degraded`indexed`writer`), capability
  `vectorIndexDegraded`, metric `hdb_vector_index_degraded`.

Inside the block:

- `.hdb.aiu.loadOrBuild` reads the live rows under protection, loads the persisted copy if any,
  then acts on `rebuildDecision`. `refuse` keeps the loaded index resident and
  `vectorCapable` (so search keeps answering from the persisted copy) with the degraded flag on;
  `unavailable` withholds capability.
- `.hdb.aiu.indexVectors` reads the live rows BEFORE `deleteTable` (protected) and refuses when
  the read fails or reads 0 rows while a non-empty index is resident and the table is not
  verifiably empty. Only then does it destroy and rebuild. Success clears `degraded`.
- `.hdb.bm25.loadOrBuild` / `.hdb.bm25.indexVectors`: the same two guards (protected read; no
  empty rebuild over a non-empty copy unless verifiably empty).

Audit of the same pattern elsewhere:

- `components/gpu/src/hdb-gpu-ext.q` (CAGRA): safe by construction, left unchanged. The writer
  builds only when the artifact is ABSENT (`ensureBuilt`, afterLoad hook), `build` returns
  before writing when the corpus is empty, persistence happens only after a successful build,
  and a failing `readCorpus` propagates to callers that trap it (`"build/load FAILED"`), so an
  existing artifact is never overwritten by an empty or failed rebuild. A torn `.cagra`/`.maps`
  pair refuses to load. The one residual is that a B1-state HDB logs the raw select error
  rather than the partition hint; the dual-mode degrade message covers the same HDB.
- `components/doc-ingest/src/ingest.q`: partitions are written through `.hdbw.savePart`, which
  runs `.Q.chk` — no partition gap. The collection catalogue has the pattern in a different
  form, NOT fixed here (file not in this task's ownership): `.ingest.loadCollections` traps a
  load failure with a warning and leaves `.ingest.collections` EMPTY, and the next
  `.ingest.saveCollections` (first `createCollection`) overwrites `ingestState/collections` with
  that near-empty table — the persisted catalogue is lost. Recommended fix: on a load failure
  set a `.ingest.collectionsReadOnly` flag (or keep the raw file aside) and make
  `saveCollections` refuse while it is set, logging an error.

### Evidence

- Unit: `components/dual-mode/tests/unit/index-rebuild-test.q` (22 assertions): every branch of
  `rebuildDecision` with its reason text, `verifiedEmpty` under no mount / stub / mounted empty /
  mounted with rows / failing count, `degrade` + `status`.
- E2E: `components/dual-mode` Phase 7: index row count before EOD, `.u.endofday[]`, every table
  answers, search still finds the probe chunk, `restart.sh HDB` (`HDB_0` when scaled), writer
  back and vector-capable, `count .hdb.aiu.indexedIDs` and `count .hdb.bm25.vectorIDs` equal to
  the pre-EOD count, `.hdb.aiu.degraded` empty, search through the GW finds the probe chunk
  first. Before the fix this phase reproduced the report (index 17 → 0).

## B6 — TP restart: RDB and RTE wait up to 60 s, the RTE loses rows (mitigation)

### Root cause

`core/src/rdb.q` and `core/src/rte.q` reconnect from a `.timer.funcs` entry on the shared
`.z.ts`, whose period is the 60 s housekeeping tick (`system"t 60000"`, or the writedown's
`FLUSH_INTV_MIN` minutes). q has one timer, so a faster reconnect means a faster tick. The RTE
is stateless: it discards the `.u.sub` snapshot and never replays the TP log, so raw rows the
feed published while it was disconnected are never enriched.

### Change (mitigation only; the real fix is the subscriber helper, not built)

- `TP_RECONNECT_MS` (env, default 2000, floor 250) in `rdb.q` and `rte.q`. On disconnect
  (`.hooks.pc` entry) and on every reconnect-timer tick while the handle is null,
  `.rdb.i.tpFastOn` / `.rte.i.tpFastOn` save the current period and lower it to the cadence; the
  first successful reconnect restores the saved period. A period of 0 (timer off) or one already
  at or below the cadence is left alone. If the TP is unreachable at startup the fast cadence is
  armed straight after the default period is set. Predicates `.rdb.tpFastReconnect[]` /
  `.rte.tpFastReconnect[]` and gauges `rdb_tp_fast_reconnect` / `rte_tp_fast_reconnect`.
- The general period is not changed as configured: the 60 s default line is untouched and the
  writedown still sets `FLUSH_INTV_MIN`; the lowering is temporary and restored. The other timer
  entries do run at the fast cadence during an outage: the log roller is a date check (idempotent),
  the chained RDB's shed backstop re-reads one file, the HDB-side entries are not involved, the
  RTE's `gc` is cheap on a process that holds no data. The one cadence-sensitive entry, the
  writedown flush, now rate-limits itself (`.rdb.i.flushDue`: one flush per `FLUSH_INTV_MIN`
  with 1 s of tick jitter allowed) so a fast tick cannot stage one tiny int-partition per tick.
  `core/utils/timer.q` is unchanged.
- The RDB's reconnect path already replays the day's log (`.u.rep` resets the tables first), so
  the RDB comes back complete without duplicates; the writedown role sheds below the watermark
  after the replay as before.

### Residual gap — for the docs sweep

The RTE does not replay. Every raw row the TP received between the RTE losing its handle and
resubscribing (now a few seconds instead of up to 60 s) is never enriched, so the final tables
(`energy` from `energyRaw`, `weatherHeatIndex` from `weather`) permanently miss those rows
while the raw tables in the TP log are complete. The fix is the subscriber helper's replay
mode for the RTE (`reports/2026-11-04-subscriber-helper-spec.md`, R7–R9). Until then: after a
TP restart compare `count energyRaw` in the TP log with `count energy` on the RDB and re-enrich
from the log if the difference matters.

### Evidence

- Unit: `tests/unit/tp-reconnect-test.q` (22 assertions): env parsing (default, floor, garbage),
  arm/restore/idempotence, 0 and already-fast periods left alone, a 5-minute extension period
  lowered and restored, the reconnect entry's arm-while-down / restore-on-connect / live-handle
  behaviour, the RTE message naming the residual gap, independence of the two namespaces.
- E2E: core `Phase 7c`: `restart.sh TP`, RDB and RTE both reconnected within 20 s (measured;
  fails at the old 60 s), TP has both back on `energy` / `energyRaw`, RDB re-registered as
  leader, RDB replayed the log (count unchanged), both housekeeping periods back to 60000,
  `.rdb.tpFastReconnect[]` off.

## Files changed

- `core/src/rdb.q` — `.rdb.fillPartitions`, fill call in `.rdb.i.hdpf`, `TP_RECONNECT_MS`
  fast reconnect (`.rdb.tpReconnectMs`, `.rdb.i.tpFastOn/Off`, `.rdb.tpFastReconnect`), timer
  entry and `.hooks.pc[`rdbTp]` updated, startup arming, metric; header documents both.
  The `.rdb.hdbPeers` / `.rdb.addHdb` section is untouched.
- `core/src/rte.q` — the same reconnect scheme under `.rte.*`, metric, header note on the
  residual gap.
- `components/intraday-writedown/src/rdb-writedown.q` — fill call in `.rdb.eod` before the
  reload signals; `.rdb.lastFlushTick` / `.rdb.i.flushDue` and the rate-limited
  `.timer.funcs[`rdbFlush]` entry; header.
- `components/dual-mode/src/hdb-ext.q` — rebuild policy (`.hdb.aiu.degraded`, `.hdb.aiu.i.degrade`,
  `.hdb.aiu.verifiedEmpty`, `.hdb.aiu.rebuildDecision`, `.hdb.aiu.status`), guarded
  `.hdb.aiu.indexVectors` / `.hdb.aiu.loadOrBuild` / `.hdb.bm25.indexVectors` /
  `.hdb.bm25.loadOrBuild`, capability `vectorIndexDegraded`, metric `hdb_vector_index_degraded`.
- `components/intraday-writedown/README.md`, `components/dual-mode/README.md` — Mechanics,
  Trade-offs and Testing updated.
- New unit suites: `tests/unit/rdb-partition-fill-test.q`, `tests/unit/tp-reconnect-test.q`,
  `components/dual-mode/tests/unit/index-rebuild-test.q`,
  `components/intraday-writedown/tests/unit/eod-fill-test.q`.
- E2E suites extended: `core/tests/e2e-test.q` (Phase 5 foreign partition + fill checks,
  Phase 7c TP restart), `components/batch-ingest/tests/e2e-test.q` (Phase 4),
  `components/intraday-writedown/tests/e2e-test.q` (Phase 6),
  `components/dual-mode/tests/e2e-test.q` (Phase 7).

Not touched: `core/utils/timer.q`, `core/src/hdb.q`, `core/scripts/*`, `OPERATIONS.md`,
`IMPLEMENTATION.md`, `components/query-scaling/*`, `components/mcp/*`, `components/gpu/src/*`,
`components/doc-ingest/src/*`, `tests/unit/run-unit.q`, any suite another agent is adding.

## Test evidence

Run on macOS from this checkout with other agents' harnesses running concurrently.

| Suite | Baseline | Result |
|---|---|---|
| `q tests/unit/run-unit.q -q` | — | 925/948 at the last whole run (my 4 suites 86/86: 24+22+22+18); every failure is in other agents' in-progress suites, see notes |
| `python3 -m unittest discover -s tests` | 35 | 35 OK |
| `python3 core/tests/run_e2e.py` | 55/55 | 69/69 |
| `python3 components/intraday-writedown/tests/run_e2e.py` | 56/56 | 60/60 |
| `python3 components/batch-ingest/tests/run_e2e.py` | 53/53 | 57/57 |
| `python3 components/dual-mode/tests/run_e2e.py` | 73/73 | 19/23 before the hdb-ext.q short-circuit fix (HDB died at start); not rerun here. **Filled 2026-11-16 from `reports/2026-11-05-final-regression.md`: 84/84 (Linux, real model; macOS 84 in `reports/2026-11-05-e2e-verification.md`)** |
| `python3 components/dual-mode/tests/run_e2e.py --strict` | 73/73 | 19/23 before the fix; not rerun here. **Filled 2026-11-16: 84/84 (Linux, final regression)** |
| `python3 components/dual-mode/tests/run_e2e.py --scaled` | 76/76 | not run here (interrupted). **Filled 2026-11-16: 87/87 (Linux, final regression; macOS sweep pass)** |
| `python3 components/doc-ingest/tests/run_e2e.py` | 69/69 | not run here. **Filled 2026-11-16: 69/69 (macOS and Linux, final regression)** |
| `python3 components/doc-ingest/tests/run_e2e.py --scaled` | 71/71 | not run here. **Filled 2026-11-16: 71/71 (macOS and Linux, final regression)** |
| `python3 components/query-scaling/tests/run_e2e.py` | 69/69 | not run here. **Filled 2026-11-16: 79/79 (final regression, Linux; 79/79 again in `reports/2026-11-16-round-report.md` after the pid-based kills)** |
| `python3 components/query-scaling/tests/run_routing_e2e.py` | 41/42 | not run here. **Filled 2026-11-16: core 55/55, scaled 62/62 (final regression, Linux and macOS)** |

Work was checkpointed before the regression finished: the remaining runs are listed with commands in [reports/2026-11-04-checkpoint-eod-index.md](2026-11-04-checkpoint-eod-index.md). The dual-mode harness failure was a real defect in the first draft of the BM25 guard (`and` is not short-circuit; an undefined `.hdb.bm25.vectorIDs` killed the HDB at start), fixed with a nested `$[...]` and smoke-loaded. The three dual-mode runs and the other "not run" rows were completed by the 2026-11-05 final regression (`reports/2026-11-05-final-regression.md`, steps 3 and 4) and confirmed by the 2026-11-16 round (`reports/2026-11-16-round-report.md`): the counts in bold above are those runs' results (the suites gained assertions between 11-04 and 11-05, hence the higher totals). Unit layer on 2026-11-16: 1448 assertions / 31 suites / 12 skipped / 0 failed (round report); contract tests 36 OK.

## Recommended documentation changes (for the docs agent; not applied here)

**OPERATIONS.md §5 "Restart one process, stop everything"** — after the GW paragraph add:

> After `restart.sh TP` the RDB, RTE and FH reconnect on their own. The RDB and RTE lower their
> housekeeping timer to `TP_RECONNECT_MS` (default 2000 ms) while the tickerplant is unreachable
> and restore it on reconnect, so they are resubscribed within a few seconds; the RDB replays the
> day's log on reconnect and comes back complete. The RTE does not replay: raw rows the TP
> received while the RTE was disconnected are never enriched, so the final tables miss them for
> good (the raw tables in the TP log are complete). Keep TP restarts to quiet periods; the
> subscriber helper (`reports/2026-11-04-subscriber-helper-spec.md`) is the fix.

**OPERATIONS.md, settings table (core)** — add a row:

> | `TP_RECONNECT_MS` | 2000 | RDB/RTE reconnect cadence while the TP is down; the housekeeping period is lowered to it and restored on reconnect (floor 250) |

**OPERATIONS.md §Known limits** — replace any mention that a partition can miss tables with:

> Every end of day (core and intraday-writedown) runs `.rdb.fillPartitions` before the HDBs
> reload: each date partition under `HDB_DIR` gets an empty splay for every catalog-partitioned
> table it lacks, so a one-table batch load, a document-ingest date or an EOD that skipped an
> empty table can no longer make `hdb` queries fail with `./<date>/<table>. OS reports: No such
> file`. The loaders (`batch-load.sh`, `enrich.sh`, doc-ingest) run `.Q.chk` after their own
> writes. If a query does fail that way (a partition written by hand), run `.Q.chk[`:$HDB_DIR]`
> once and `reload-hdb.sh`.

**OPERATIONS.md §Troubleshooting** — add rows:

> | `./<date>/<table>. OS reports: No such file` from the hdb tier | a partition lacks a table: `q -q <<< '.Q.chk[`:'$HDB_DIR']'` then `reload-hdb.sh -e <env>`; the next EOD does this itself |
> | dual-mode: log says `vectors index DEGRADED`, `.hdb.capability[`vectorIndexDegraded]` is 1b | the live `vectors` rows could not be read or verified (usually the row above); the persisted index is still served. Fix the partitions, then `reload-hdb.sh --rebuild -e <env>`; `rm -r <parent of HDB_DIR>/aiu/<HDB procName>` forces a rebuild |
> | dual-mode: `searchVec` succeeds with no results after a restart | before this fix, an empty rebuild over the good index (B2). Now impossible without `vectorIndexDegraded`; check `.hdb.aiu.status[]` on the writer HDB |

**core/README.md "Extension points" table, RDB row** — add `.rdb.fillPartitions` to the hook
list ("every partition gets every partitioned table; call after a replacement EOD's writes, before
the reload signals"), and in the restart paragraph (line ~157) add the TP-restart sentence from
the OPERATIONS.md text above. `core/VERSION` is already 1.2.0 in this tree (another agent's
bump); `.rdb.fillPartitions` is an additive hook and belongs in that release's notes.

**CONTRIBUTING.md §2.5** — the RTE pattern it points to now includes the `TP_RECONNECT_MS`
fast-cadence helpers (`.rte.i.tpFastOn/Off`); a component copying the pattern should copy
those too, or wait for the helper.

**ARCHITECTURE.md / IMPLEMENTATION.md** — D-list entry for the two defects fixed here, if the
known-defects table is kept: "EOD partitions complete (`.rdb.fillPartitions`)", "index rebuild
never over an unreadable/unverified live table".

## Unresolved

- B6 is mitigated, not fixed: the RTE still loses rows published during its disconnect window.
- doc-ingest's collection catalogue can be overwritten by a near-empty table after a failed
  load (see the B2 audit); outside this task's ownership.
- Pre-existing unit failures in other agents' in-progress suites were observed in the whole
  run and are not caused by these changes (`search-params-test.q`, gpu `api-ext-test.q`, query-api `qsql-check-test.q` / `query-build-test.q` fail to load on `.catalog.staging`; query-scaling `routing-test.q` has `.kxgw.queryThen` failures).
