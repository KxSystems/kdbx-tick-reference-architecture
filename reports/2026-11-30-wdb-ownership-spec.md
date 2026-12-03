# WDB role and per-table storage ownership: design spec (2026-11-30)

**Status: for owner review. Nothing is implemented and no repo file was changed.** I did not write `reports/2026-11-30-wdb-ownership-spec.md`: my standing instructions say a subagent hands the report back in its final message and the delegating session saves it. This hand-back is the whole spec.

- Branch `architecture-decomposition-by-component`, HEAD `8621ca8`, core 1.4.0, launcher-based. `git diff` is empty at the end; the only untracked files are the two `reports/2026-11-30-wdb-down-closing-day*.md` from other agents.
- The launcher-coexistence report named in the brief is not in `reports/` yet, so I did not use it.
- Three scratch prototypes back the new mechanisms (section 12). They are prototypes of the protocol, not product code, and ran on macOS/APFS only.

## 1. What changes, in short

| Today (HEAD) | Proposed |
|---|---|
| Core `RDB` slot runs `-role writedown` and is elected leader at priority 0 (`rdb-writedown.q:59-60`) | New process `WDB`, outside the RDB election, registered as the stack's only saver |
| `CHAINED_RDB` serves the `rdb` tier; `GW_RDB_PORT` is redirected to it (`hooks.sh:18-19`) | The core `RDB` on `RDB_PORT` is the query RDB (`-role query`). `CHAINED_RDB` and the redirect are removed |
| Flush and shed by time of day (`rdb-writedown.q:145-150,170,187-193`) | Flush and shed by message index, cut in-stream by the TP |
| Watermark file, stamp file, final-flush mark, `stale-<date>` | The int-partition directory name carries its index range; one rename commits data and watermark together; staging is per date |
| Recovery of a missed day depends on the TP's in-memory `.u.qs.eod` (`tp-ext.q:74,200-202`) | The WDB finds unclosed days from disk at start-up; the TP keeps no durable end-of-day state |
| Writers write table directories in place; `.Q.chk` and `.rdb.fillPartitions` check then write | Every table directory is built aside and renamed in, with an `.owner` marker; stubs use the same rename and never touch an existing directory |
| Ownership is implicit | `.catalog.owners` (table to owner role), refused at start-up when two roles claim one table, and checked again at each write |

## 2. Process model (Shape A)

With `-c intraday-writedown`:

- **TP**: core `tick.q` plus the component's `tp-ext.q` (saver registry, cut relay, confirmation relay).
- **RDB**: core `rdb.q -role query -idbDir $IDB_DIR` with `rdb-query.q` (renamed from `rdb-chained.q`). Serves the `rdb` tier, holds only un-flushed rows, never saves.
- **WDB**: new `components/intraday-writedown/src/wdb.q` on `WDB_PORT`. Subscribes to the catalog's persisted tables, flushes, merges at end of day, recovers missed days. Serves no queries; the port is for health, metrics and launcher discovery.
- **IDB**: unchanged role; reads the new staging layout.
- **With query-scaling**: each `RDB_i` keeps `-role follower` with `rdb-query.q` (as `hooks.sh:38` does today with `rdb-chained.q`).

**No RDB ever saves when the component is attached.** Three things enforce it:
- `rdb-query.q` keeps the refusing `.rdb.eod` (today `rdb-chained.q:66-68`) and makes a pinned end-of-day priority fatal (today it only warns, `:30-31`).
- The component's `tp-ext.q` sets a new core flag `.u.eodOwner:`saver`. Query-scaling's `tp-ext.q` reads it: `.u.qs.settle` returns at once and `.u.end` delegates to `.u.qs.endCore`. So nothing is elected or promoted, and `MAIN_FLAG` is never set remotely.
- The catalog says the RDB owns no table (section 7), so its write path refuses.

**CHAINED_RDB: remove.** It exists only because the writedown role occupied the core RDB slot. `CHAINED_RDB_PORT` is accepted for one release with a warning and otherwise ignored.

**Launcher (stays).** `hooks.sh`: `comp_intraday_writedown_env` exports `RDB_ROLE=query` and drops `GW_RDB_PORT`; `pre_core` starts IDB; `start` starts WDB; `processes` returns `IDB WDB`. `component.q`: `.comp.processes:`IDB`WDB`, `.comp.overrides` empty, `.comp.extends:`TP`RDB`GW`.

**WDB implementation choice (needs your go, D1).**
- **W1, recommended:** a standalone `wdb.q` on the subscriber helper (`core/utils/sub.q`, `.sub.add` with `replay:`custom`). `rdb.q` carries about 200 lines of election and hold logic the WDB must not have, and its handshake hard-codes `.u.regRDB` (`rdb.q:408-411`).
- **W2:** `rdb.q -role wdb` plus an extension.
- AGENT.md rule 8 holds "migrating the writedown RDB onto the subscriber helper". W1 is a new process, not a migration, but it is close enough that I am asking.

## 3. Flush by message index

The research showed the time-based flush loses or duplicates rows:
- an interrupted flush duplicates (3-row day merged to 5);
- out-of-order feed times lose rows (5 in, 4 written);
- the un-flushed tail is 1 to 2 intervals;
- a restart replays the whole day before shedding.

Index cuts remove all four.

**Protocol** (TP side in `components/intraday-writedown/src/tp-ext.q`, namespace `.u.wdb`):

1. On its flush timer the WDB sends async `(.u.wdb.mark; epoch)`.
2. The TP, single-threaded, records the pending cut `(date; .u.i)`, sends `(.rdb.cut; date; i)` to every registered query RDB and `(.wdb.cut; date; i)` to the saver. These ride the same ordered connection as `upd`, so each receiver has every message below `i` and none at or above it.
3. `.wdb.cut` writes **everything in memory** as one int-partition and clears memory. No time comparison is involved.
4. The WDB sends `(.u.wdb.flushed; epoch; date; i)`. The TP records it and relays `(.rdb.shedTo; date; i)`.
5. A query RDB recorded its per-table row counts when `.rdb.cut` arrived. On `.rdb.shedTo` it drops exactly that many rows from the head of each table.

**Staging layout.** `<IDB_DIR>/stage/<date>/<seq>_<lo>_<hi>/<table>/`, built under `<IDB_DIR>/wip/` and renamed in with q's `\r`.
- The watermark is the largest `hi` among committed directories. There is no separate watermark file, so there is no window between writing data and moving the watermark.
- The end-of-day tail is committed as `<seq>_<lo>_end`. That replaces `.final-flushed` and removes the "death between the mark and the tail's write loses that tail" case documented at `rdb-writedown.q:46-49`.
- Staging is per date, so `.today-date`, `.i.checkStaging` and `stale-<date>` (`rdb-writedown.q:104-119`) go away.

**Replay by index.** On connect the WDB reads `W` from the directory names and replays the day's log with a counting `upd` that inserts only from message `W` on. A restart no longer loads the whole day.

**Query RDB handshake.** Registration as a cut target must happen in the same synchronous call as the subscribe, returning `(flushed; pending)`. My first prototype registered separately and saw 1 to 7 unknown cuts per trial; with the atomic handshake it saw 0 in 35 trials. This needs a small core seam:
- `rdb.q` handshake lambda (`:408-411`) also returns `.u.subInfo[pn;spec]` when the TP defines it, stored as `.rdb.tpInfo` before `.u.rep` runs.
- `rdb-query.q` wraps `.u.rep` to skip messages below `W` and record the pending cut during replay. It also reads `W` from the staging directory names, so a TP restart (which forgets `flushed` until the WDB re-registers) does not cause a double count.
- `.u.regShed` and `.u.broadcastWatermark` (`tp-ext.q:11,16`) stay as deprecated aliases for one release.

**Cut token.** With a log it is `.u.i`. Under `-noPersist` the TP never advances `.u.i` (`tick.q:110`, inside `if[l;...]`), so `tp-ext.q` keeps its own counter, raised to the WDB's committed `hi` at registration.

## 4. TP saver handshake

| Message | Direction | Effect |
|---|---|---|
| `.u.wdb.reg[`procName`instance`lastEpoch`date`flushed!...]` (sync) | WDB to TP | Exclusive. Returns `` `epoch`date`unacked ``. Signals `'saver` when another saver's handle is open and it was heard from within `WDB_SAVER_TIMEOUT_MS` (default 30000). A silent saver is evicted (`hclose`) and the new one accepted. Epoch is `1+max(TP counter; lastEpoch)`, so it stays monotonic across a TP restart. The reported `flushed` is relayed as a shed, which covers a flush committed but not reported before a crash. |
| `.u.wdb.mark[epoch]` | WDB to TP | Ignored unless from the saver's handle at the current epoch. Otherwise step 2 above. |
| `.u.wdb.flushed[epoch;date;i]` | WDB to TP | Step 4 above. |
| `.u.end[date]` | TP to WDB | The plain subscriber message, in-stream. The WDB is not in `.u.RDB_CONNECTIONS`, so both the core `.u.end` (`u.q:107`) and query-scaling's (`tp-ext.q:198`) already send it. |
| `.u.wdb.eodAck[epoch;date;ok;info]` | WDB to TP | `ok=1b`: relay `(.u.eodConfirmed; date)` to the query RDBs and drop the date from `.u.wdb.unacked`. `ok=0b`: error and metric; the date stays. |
| `.u.wdb.evict[]` | operator | Closes the saver's handle. |

- **End-of-day chain.** The component wraps `.u.end` to add the date to `.u.wdb.unacked` (a list, so two missed days are both tracked) and reset the pending cut. It chains through the previous `.u.end`, and query-scaling's delegates when `.u.eodOwner=`saver`, so load order does not matter.
- **Re-issue when the saver is down.** The TP has nobody to send to and re-issues nothing. The WDB finds the work itself at start-up (section 6, row 4). `.u.wdb.unacked` only feeds the metric and the overdue error; the confirmation relay is stateless. This fixes the three live counterexamples in the verification: missed day on a core TP, two missed days, and a TP restart while a day is pending.
- **On-disk fence.** The WDB writes `<IDB_DIR>/.saver` (epoch, procName, instance, host, pid) atomically after registering and re-reads it before every commit. A higher epoch on disk means it has been replaced: it stops.

**Metrics on the TP** (they survive the WDB): `tp_wdb_saver_present`, `tp_wdb_epoch`, `tp_wdb_flush_age_seconds`, `tp_wdb_eod_unacked_days`.

## 5. What the query RDBs hold, and for how long

**Verified answers to your question 5.**
- The TP holds no rows. Its tables had 0 rows and its heap stayed at 0.78 to 0.84 MB through five forced ends of day.
- The closed day's TP log plus the staged int-partitions rebuild the day exactly: 281/281 on a core TP and 317/317 on a fencing TP.
- So the log is enough, on two conditions: the log file exists and replays, and the WDB recovers on its own evidence. The second is new work here.

**Intraday.**
- Healthy WDB: a query RDB holds the rows since the last confirmed cut, at most one flush interval plus the flush duration. Today it is 1 to 2 intervals (measured 60 to 115 rows at 60 s and 1 row/s).
- WDB down: every query RDB grows at the full message rate, with no bound. No hold policy fixes this. The spec adds `tp_wdb_flush_age_seconds` so an alert can fire from a process that outlives the WDB.

**At end of day.** Three options (D2):
- **(a) No hold.** Query RDBs clear at end of day. Memory is bounded and nothing multiplies across replicas. If the day's log is missing, the tail is gone.
- **(b) Capped hold plus tail donor, recommended, in two phases.**
  - Phase 1: keep the existing hold (`rdb.q:258-269`), holding only the tail, released by the WDB's ack. Add `RDB_EOD_HOLD_MAX_MB`, checked once when the snapshot is taken. Over the cap, or for a second held day: if that day's log exists and `-11!(-2;f)` returns a count, drop the hold with an error and a metric; otherwise keep it, because it is the only copy. Under `-noPersist`, clear.
  - Phase 2: the WDB may pull a held tail from a query RDB (`.rdb.heldTail[date;W]`) when the log is missing. With index cuts the held snapshot is exactly the rows from `W` on, so the pull is exact. The same mechanism closes the `-noPersist` outage window.
- **(c) Capped hold without the donor.** A held tail is then only recoverable by hand.

The cost of holding: every query RDB holds the same rows (two RDBs held identical 405-row snapshots in the verification), so stack memory is (1 + scale) times the per-RDB figure.

## 6. Durability matrix

"Exists" is code at HEAD. "New" is this spec.

| WDB failure | Recovery | Exists | New |
|---|---|---|---|
| **1. Crash mid-day** | Restart, read `W` from staging names, replay today's log from message `W`, register, carry on | Replay and post-replay shed by time (`rdb.q:385-390`, `rdb-writedown.q:345`) | Index watermark, counting replay |
| **2. Crash mid-flush** | Before the rename: `wip/` is discarded at start and the rows come back from the log. After the rename, before the report: `W` already includes them; registration reports `W` and the TP relays the shed | Nothing. Today this duplicates rows (verified) | Atomic int-partition, registration re-reports `W` |
| **3. Crash mid-merge** | Each owned table is merged into `<HDB_DIR>/.stage/` and renamed into `<date>/<table>` with `.owner`. Staging is deleted only when every owned table of the date has `.owner`. On restart, tables with the marker are skipped and the rest are redone | `.final-flushed` (`rdb-writedown.q:236,310-312`); merge writes in place (`:245,321`) | `_end` partition, rename commit, idempotent redo |
| **4. Down at end of day** | At start-up, for each unclosed date in order: replay that date's log from its `W` to the end, commit `_end`, merge, ack. An unclosed date is one with a `stage/<date>` directory, or a TP log dated before the TP's date whose owned tables lack `.owner` | `.rdb.eodPast`, `.rdb.i.logTail` (`rdb-writedown.q:254-331`), triggered only by a fencing TP | Self-discovery, so it works on a core TP, across several days and after a TP restart |
| **4a. Log missing or replay fails** | Merge what is staged, mark `.owner` with `complete:0b`, ack `ok=0b`, raise `wdb_incomplete_days`. Never report success. Keep `stage/<date>` so `.wdb.closeDay[date]` can be re-run once the log is restored | Today it reports success and the holders drop the only copy (verified, 84 rows per table lost) | All of it |
| **5. Double WDB** | Second registration refused while the first is alive. A replaced WDB stops at the `.saver` epoch check. The merge refuses a staging set whose ranges are not contiguous | None | All three layers |
| **6. Long outage** | As row 4, one date at a time. The recovery replay writes an int-partition every `WDB_REPLAY_CHUNK_ROWS`, so a day with nothing flushed is not held whole. `rotate-logs.sh` refuses to delete a log whose date is not closed | `rotate-logs.sh` deletes by name date only | Chunked replay, rotation guard, alert |
| **7. `-noPersist`** | Flush and merge run (today both are skipped, `rdb-writedown.q:181,215`). A WDB crash loses the rows since the last committed cut: at most one flush interval. Rows that arrive while the WDB is down are also lost, from disk and from the `rdb` tier, at the first flush after it returns, until phase 2's donor exists | None | Enable flush and merge; document the window; D3 |

Related cases:
- **TP restart mid-day.** `.u.i` comes back from the log (`tick.q:48`). The WDB and query RDBs reconnect and replay from `W`.
- **Midnight row.** A row stamped before midnight but logged after the roll lands in the new day's staging and is written. Today it costs a real row.
- **Disk full.** The `wip/` write or `.Q.en` fails before the rename; rows stay in memory and the flush retries next interval.
- **IDB down.** The reload signal fails with a warning (as now); the IDB loads on start.

## 7. Ownership at run time

**Declaration.** `core/utils/catalog.q` gains:
- `.catalog.owners`: table to owner role. Defaults: persisted tables to `` `rdb ``, other partitioned tables to `` `batch ``.
- `.catalog.claim[tables;owner;by;replaces]`: called from a component's early `catalog-ext.q`. A claim names the owner it expects to replace.
- `.catalog.validate` resolves the claims and fails (fatal, in every process, as the catalog already does) when the current owner is neither the claimant nor the one it said it replaces: `table X has two owners: A (from ...) and B (from ...)`.
- `.catalog.owner[t]`, `.catalog.owned[role]`.

`component.q` gains a data line `.comp.writers` naming the writer roles a component brings, checked by `manifests-test.q`. Table names stay in the catalog because they are deployment-specific.

**Owners by composition.**

| Writer | Role | Owns | Write site today |
|---|---|---|---|
| Core RDB, no writedown | `rdb` | `.catalog.persisted[]` (sample: `energy`, `weather`, `weatherHeatIndex`) | `.Q.dpft`, `rdb.q:186` |
| Core RDB, writedown attached | none | nothing | refuses |
| WDB | `wdb` | `.catalog.persisted[]`, claimed from `rdb` | `rdb-writedown.q:191,238,245,321,339` |
| INGEST | `ingest` | `.catalog.roles` content and vectors, claimed from `batch` | `ingest.q:257,261` |
| Batch loader, `enrich-load.q` | `batch` | partitioned tables nobody else claims | `batch.q:270,529`, `enrich-load.q:59-60` |

**Three refusals.**
1. Start-up: `.catalog.validate`.
2. Each write: the shared primitives take the process's role and refuse a table it does not own.
3. On disk: every committed table directory carries `<date>/<table>/.owner`. A commit refuses to replace a directory another role marked.

**Shared primitives** move into core as `core/utils/part.q`, because the RDB and WDB need them and core cannot depend on batch-ingest:
- `.part.ensureSym[root]`
- `.part.commit[root;date;table;stagedDir;role;meta]`
- `.part.stub[root;date;table;schema;role]`
- `.part.fill[root;role]`
- `.part.owner[root;date;table]`

`.rdb.fillPartitions` stays as an alias. `.Q.chk` is removed from `hdbwrite.q:53`, `batch.q:534` and `enrich-load.q:67,99`.

**Empty table where missing.** A non-owner builds the complete empty table under `<HDB_DIR>/.stage/<unique>` with a `.stub` marker and renames it in.
- The rename fails when the target is a non-empty directory, so an existing table is never touched.
- The owner commits the same way. If a stub is in the way, the owner renames the stub aside and retries.
- Nobody writes under a live path, so a visible table directory always has its `.d`.
- A legacy directory with no marker counts as a stub when it has zero rows, and as the catalog owner's when it has rows.

**Batch loader guard (D4).** The shipped tests already have two writers of one table: the oracle loads `energy` for two past dates through `batch-load.sh` into a stack with writedown attached, and loads `content` by batch beside doc-ingest (`tests/oracle/README.md:118-126`). A strict rule would refuse both. Recommended rule: the batch loader may write a table it does not own only as a delegate for a closed date, meaning `DATE < .z.D`, and only over the owner's marked data with `-mode overwrite`. It always refuses the owner's open date.

**Not changed:** INGEST still appends in place to today's partition of its own tables (`hdbwrite.q:28-32`). That is single-writer, but a reader can still see it mid-write. Follow-up.

## 8. Sym file policy

From the verified research:

1. **One shared `<HDB_DIR>/sym`, plain `.Q.en`.** q takes `lockf` on every extend and re-reads under the lock. No owner process, no extra lock, no per-writer domains (group-by across domains silently split groups).
2. **Create it atomically before any writer runs.** Write the 8 bytes `ff 01 0b 00 00 00 00 00` to a unique temp file, `ln` it to `sym` (already exists is a no-op), remove the temp.
   - Never `mv -n` (2 of 353 trials silently corrupted), q `set` (8 of 100), or a zero-byte file (`'parse`).
   - Home: `ra_ensure_dirs` (`launch.sh:103`), which runs on every launch path including each container, so the primitive must be no-clobber.
   - The same primitive in q as `.part.ensureSym`, for processes started without the launcher.
   - The k8s init path was not examined; that goes to the deployment PR.
3. **Enumerate before the rename; signal reloads after it.** A reader that loaded `sym` before a writer's append and queries after its commit decodes nulls until it reloads. Every writer must signal a reload after each commit (they do today).
4. **IDB must not swallow a failed sym read** (`idb.q:40`). On failure it keeps its previous tables and raises an error and a metric.
5. **Operations.** Monitor free space on the HDB volume; document the repair for a torn tail (truncate to the last NUL); require a filesystem with POSIX locks and hard links.
6. `.Q.en` costs O(sym size) per call (about 141 ms at 3M symbols). Add `wdb_enum_ms`.
7. `.aiu.i.enSafe` (`ai_utilities.q:2883`) is another sym writer. It is on the hold list and was not examined.

## 9. Work breakdown

The interfaces in sections 3, 4 and 7 are the contract, so agents A to C can work in parallel. The delegating session owns `ARCHITECTURE.md`, `IMPLEMENTATION.md`, `OPERATIONS.md`, `CONTRIBUTING.md`, the `tests/unit/README.md` counts and `core/VERSION`.

| Agent | Model | Files it alone may edit | Work |
|---|---|---|---|
| **A core** | fable | `core/utils/part.q` (new), `core/utils/catalog.q`, `core/utils/main.q`, `core/src/rdb.q`, `core/src/u.q`, `core/scripts/lib/launch.sh`, `core/scripts/rotate-logs.sh`, `tests/unit/{catalog,rdb-eod,rdb-partition-fill}-test.q`, `tests/unit/part-test.q` (new), `tests/test_launcher.py` | Primitives; owners and claims; `.u.eodOwner`; `.u.subInfo` / `.rdb.tpInfo` seam; RDB save limited to owned tables and writing `.owner`; hold cap; sym creation in `ra_ensure_dirs`; rotation guard |
| **B writedown** | fable | everything under `components/intraday-writedown/` | `wdb.q` (new); delete `rdb-writedown.q`; `rdb-chained.q` to `rdb-query.q`; `tp-ext.q`; `idb.q`; `catalog-ext.q` claim; `hooks.sh`; `component.q`, `component.env`; README; unit and e2e |
| **C1 query-scaling** | fable | `components/query-scaling/src/tp-ext.q`, `components/query-scaling/tests/**`, its README | `.u.eodOwner` handling; composition tests |
| **C2 writers** | fable | `components/batch-ingest/**`, `components/doc-ingest/src/ingest.q` and its catalog claim, `components/dual-mode/src/{enrich-load,catalog-ext}.q` | `hdbwrite.q` onto `.part`; batch guard; claims; remove `.Q.chk` |
| **D mechanical** | sonnet | `components/deploy/**`, `samples/sample_env`, `tests/oracle/{run_oracle.py,README.md}`, `tests/live/utc-midnight-observe.sh`, `tests/unit/manifests-test.q` | `CHAINED_RDB` to `WDB` renames; manifest expectations |
| **E regression** | opus | `tests/live/wdb-kill.sh` (new), reports | Sections 10 and 11, after A to D hand back |

`tick/` and `tick-x/` also mention `CHAINED_RDB`; they are legacy trees and stay untouched.

## 10. Tests

**Unit.**
- `part-test.q`: commit onto missing, stub, and another owner's directory; stub never touches an existing directory; sym header bytes; idempotence.
- `catalog-test.q`: defaults, claim, two owners refused.
- `wdb-test.q` (replaces `writedown-test.q`): out-of-order times lose nothing; an interrupted flush before and after the rename gives no duplicate; replay skips by index; `_end`; idempotent merge; two missed days; missing log gives `complete:0b` and no success ack; `-noPersist` flush writes; `.saver` fence; non-contiguous ranges refused.
- `tp-wdb-test.q` (new): exclusive registration, epoch, stale eviction, cut to readers and saver at the same index, shed relay, ack relay, `.u.end` chain in both load orders.
- `rdb-query-test.q`: shed by row count; unknown cut sheds nothing and counts a metric; handshake replay; hold cap; pinned priority fatal.
- `failover-test.q`: with `.u.eodOwner=`saver` nothing is elected or promoted.
- IDB: dated staging, ignores `wip/` and malformed names, failed sym read keeps tables.
- Batch guard: refuses the open date; delegate on a closed date.
- `test_launcher.py`: eight concurrent `ra_ensure_dirs` leave one valid sym; `WDB` is in the expected set.

**E2E.** Writedown `run_e2e.py`, `run_composition_e2e.py`, batch, doc-ingest and dual-mode harnesses, core e2e, and the oracle with `--with-mcp`.

**Live kill tests** (`tests/live/wdb-kill.sh`, run by E). Each row of section 6 against a real stack, with fault points selected by `WDB_FAULT=beforeRename|afterRename|midMerge:<table>`:
- kill -9 mid-day, mid-flush, mid-merge;
- down at a forced end of day on a core TP and a fencing TP;
- two ends of day missed;
- TP restart while a day is unacked;
- a second WDB started;
- the log removed;
- each again under `-noPersist`;
- a fresh-HDB start with WDB, INGEST and two batch loads together.

**Oracle for these tests:** HDB rows per table equal the rows in that day's TP log, and gateway `all` counts every row once throughout.

## 11. Regression plan

- **macOS first:** unit layer, `python3 -m unittest discover -s tests`, each e2e harness, the combination sweep, the oracle, then the live kill matrix. Baseline: `tests/unit/README.md:242` records 2232 assertions; the research copies gave 2229 (2221 passed, 8 skipped, the gap being MCP suites without their venv).
- **Linux/GPU host** (`~/tick-ref-test`, ports 47000-47999; unreachable twice today): the same, plus:
  - `\r` semantics on ext4/xfs;
  - `ln` sym creation;
  - an `strace` confirmation of `lockf`;
  - a dual-mode plus gpu composition with the WDB.

## 12. Evidence from the prototypes

All under `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/wdb-spec/`, ports 42010-42012, every process stopped.

| Prototype | Expected | Observed |
|---|---|---|
| **Index-cut flush** (`proto/`, `matrix.log`): toy TP with a log and random out-of-order times, a WDB committing by rename with injected delays, a query reader; 35 trials with 220 kill -9 of the WDB and 100 of the reader | Staged rows equal the log, in order | 35/35 exact over 541,630 messages, 1,354,616 rows and 1,946 int-partitions; ranges contiguous; 0 duplicates; reader invariant violations 0; unknown cuts 0 |
| Same, reader registered in a separate call | Unknown cuts 0 | 1 to 7 per trial in 11 trials, which is why the handshake must be atomic |
| **`\r` and HDB layout** (`ren/t.q`) | Rename semantics | Onto a non-empty directory: error, target untouched, nothing nested. Onto a missing path or an empty directory: succeeds. `\l` ignores a root `.wdb` directory and a `.owner` file inside a splay |
| **Owner commit against a stub creator** (`fill/`, `fill.log`, `fill2.log`): 70 trials of 100 dates | 0 owner rows lost | 0 lost in 7,000 date-writes; 7,000 `.owner` markers; 0 nested; `.d` always present. In the 40 trials where the stub creator went first, it landed first 44 times and the owner replaced it on its second attempt. The research measured 10 lost in 3,000 with `.Q.chk` |

## 13. Core version, PR #2, risks

**Core 1.4.0 to 1.5.0** (additive): `part.q`, `.catalog.owners`, `.u.eodOwner`, the `.u.subInfo` seam, sym creation in the launcher. `intraday-writedown` 0.3.0 to 0.4.0 with `.comp.core:"1.5.0"`. The launcher compares only the major version (`launch.sh:169`), so a 1.4.0 core would accept it; a minor check is a small follow-up.

**PR #2 note.** Its contract declares `writes` and `reads` per directory in `.comp.roles` and `.comp.extend`, and its RESOLVER.md lists two known gaps that are both "two roles write `HDB_DIR` with different code": INGEST with the RDB, and writedown with query-scaling. A per-table `owns` column would sit beside `writes`:
- `writes` keeps meaning "needs the mount read-write";
- `owns` lists table selectors (`persisted`, a catalog role, or names);
- the refusal becomes "two roles own one table";
- an `owns` value in an extension row replaces the role's set, which answers that file's open question of how a role says it no longer writes.

**Restarted leader** ("a restarted leader RDB stays a leader", IMPLEMENTATION.md:773 on that branch). On this branch:
- nobody is leader at registration; the flag follows readiness; a same-name re-registration supersedes the stale row (`query-scaling/src/tp-ext.q:87-98,152-173`);
- with writedown attached there is no RDB leader at all, and a restarted WDB re-registers at a new epoch.

I read the gap note but did not reproduce it.

**Risks.**
- All three prototypes ran on macOS/APFS only. `\r` on Linux, NFS and segmented roots (`par.txt`) is untested.
- A long end-of-day merge blocks the WDB, so the TP buffers the new day's messages for it. This is today's behaviour too. The merge still holds a whole table in memory (from code, not measured); an on-disk merge is a follow-up.
- Staging layout and process names change, so the deployment files must move in the same change.
- While the WDB is down, query RDB memory is unbounded.
- Existing HDBs have no `.owner` markers; the legacy rule in section 7 covers them but needs a migration test.

## 14. Decisions needed

- **D1.** WDB as a standalone process on the subscriber helper (W1, recommended), or `rdb.q -role wdb` (W2). W1 touches a hold-list item.
- **D2.** End-of-day hold on query RDBs: none; capped hold with the tail donor in phase 2 (recommended); or capped hold only.
- **D3.** `-noPersist`: you accepted one flush interval. That holds for a WDB crash. Rows arriving while the WDB is down are also lost until the donor exists. Accept that for phase 1, or pull the donor into phase 1.
- **D4.** Batch loader on a table it does not own: refuse always, or allow closed dates as a delegate (recommended; the oracle depends on it).
- **D5.** A closed day whose log is missing: write the partial day marked `complete:0b` (recommended), or write nothing.
- **D6.** IDB serves only the current day (recommended), or also closed-but-unmerged days with a date column. Today it serves the closed day's rows undated beside the new day's.
- **D7.** Default for `RDB_EOD_HOLD_MAX_MB` and `WDB_SAVER_TIMEOUT_MS`, and whether `CHAINED_RDB_PORT` gets a deprecation release or is dropped at once.

## Hand-back (AGENT.md section 6)

- **Files changed:** none.
- **Deviations from the brief:**
  - the spec file was not written (see the top);
  - I added three scratch prototypes;
  - the launcher-coexistence report did not exist.
- **Tests run:** the prototype counts in section 12. I did not run the unit layer, `python3 -m unittest` or any e2e harness, because no file changed.
- **Follow-ups:**
  - INGEST's in-place append;
  - on-disk merge;
  - launcher minor-version check;
  - k8s init path for the sym file.