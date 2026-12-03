# The closing day when the WDB is down at end of day

Date: 2026-11-30. Branch `architecture-decomposition-by-component`, HEAD `8621ca8`, core 1.4.0. Analysis only:
no product code, test or doc was changed; this report is the only file created in the repository.

## Answer in short

- **The TP holds no rows, so "the TP holding the day" is not where the memory risk is.** The TP keeps a date and
  a saver handle (`.u.qs.eod`); the rows of a held day sit in the RDBs (`.rdb.held`). Measured: 0 rows in the
  TP's tables and a flat heap before, during and after a leaderless end of day.
- **Yes, the TP log suffices for durability while the WDB is down**, together with the staged int-partitions.
  This already works: with query-scaling attached the returning writedown RDB wrote the closed day complete
  (88 of 88 rows) from one staged int-partition plus 261 rows replayed from that day's log, with no operator.
- **With intraday-writedown attached, the hold in the shedding RDBs buys nothing today.** They can never save
  (`rdb-chained.q:66-68`), and held rows are not queryable. It is a second in-memory copy of rows the TP log
  already has.
- **The real OOM exposures are elsewhere:** (1) while the WDB is down nothing flushes, so nothing sheds, and
  every query RDB grows at the full message rate, before and after end of day; (2) the WDB's restart replay
  loads the whole day before shedding; (3) the end-of-day merge sorts each table of the whole day in memory.
- **A core TP (no query-scaling) needs no hold. It needs a recovery trigger.** Measured: with a core TP the
  closed day is stranded in `<IDB_DIR>/stale-<date>` and the log until an operator runs `.u.endAs[date;1b]` on
  the WDB (which then writes it complete, 147 of 147 rows).

Recommendation (detail in section 6): make recovery of a missed day the WDB's own job on start-up, from durable
marks, so neither TP flavour holds or remembers anything; keep the RDB hold only as a bounded buffer; when the
bound is exceeded, release the hold loudly only after checking that day's TP log is present and valid.

## 1. What is in memory, what is on disk

| Item | Where | Evidence |
|---|---|---|
| TP rows | none. `tick.q` runs the publish-on-`upd` variant (no timer preset): `upd` publishes and logs, never inserts | `core/src/tick.q:105-111`; measured `system"t"`=1000, 0 rows in every TP table, `.Q.w` used 0.78-0.84 MB throughout |
| TP log | `<TPLOG_DIR>/<TPLOG_NAME><date>`, one message per `upd`, opened by `.u.ld` | `core/src/tick.q:47-51,84,110` |
| TP end-of-day state (query-scaling) | `.u.qs.eod`: one date, saver handle, start time, expired flag. In memory only | `components/query-scaling/src/tp-ext.q:74,202` |
| TP end-of-day state (core) | nothing. `.u.end` is a plain broadcast, `.u.eodAck` is a no-op | `core/src/u.q:70,107` |
| A held day | `.rdb.held[date]`: table name to rows, on each RDB that is not the saver, under a fencing TP only | `core/src/rdb.q:251,258-269,353` |
| Release | `.u.eodConfirmed` relayed by the TP after the saver's `.u.eodAck`; never by timeout | `rdb.q:273-279`, `tp-ext.q:212-226,253-259` |
| Operator remedies | `.u.qs.resolveEod[d]` on the TP (release everywhere), `.u.endAs[d;1b]` on an RDB (save there) | `tp-ext.q:245-249`, `rdb.q:369` |
| A day the saver never held | `.rdb.eodPast`: core default refuses; the writedown RDB overrides it to merge staging plus the log tail | `rdb.q:331-335`, `rdb-writedown.q:301-331` |

A core TP never fences: an RDB that is not the leader clears at `.u.end` (`rdb.q:351-354`, the `fenced` flag is
`0b` at `rdb.q:365`). With `-noPersist` nothing is held either way (`rdb.q:353`).

## 2. Durability: is the TP log enough?

**Rotation and naming.** `.u.endofday` sends the end of day, advances the date, closes the log and opens
`<prefix><d+1>` (`tick.q:88`). The closed day's file stays in place. Measured after a forced end of day:
`tpLog2026.11.30(32568b) tpLog2026.12.01(8b)`.

**Retention.** Nothing in the q processes deletes a log. `core/scripts/rotate-logs.sh:45-57` deletes logs whose
name date is more than `--tp-keep-days` (default 7) old. It does not check that the day reached the HDB.

**Recovery path that exists.** `.rdb.i.tplogOf` locates the closed day's file from `-tplogDir` and `TPLOG_NAME`
(`rdb-writedown.q:254-258`); `.rdb.i.logTail` replays it through a filtering `upd` that keeps only rows with
`time >= watermark` (all rows when nothing was flushed), so only the tail is in memory (`:266-291`);
`.rdb.eodPast` merges that with the staged int-partitions (`:301-331`).

**Replay cost** (measured on this laptop, 4-column table, scratch benchmark):

| Log | Full replay | Filtered replay (keep last 1%) | Validity scan `-11!(-2;f)` |
|---|---|---|---|
| 2,000,000 messages of 1 row, 152 MB | 997 ms | 1368 ms | 401 ms |
| 100,000 messages of 100 rows (10M rows), 285 MB | 985 ms | 168 ms | 116 ms |

Cost follows message count more than row count. Replaying a closed day is seconds, not minutes, at these sizes.

**`-noPersist`.** The TP opens no log (`tick.q:121`). Today the writedown RDB then does not flush at all
(`rdb-writedown.q:181`) and discards at end of day (`:215`). Measured: after 190 s on a `REALTIME_PERSIST=0`
stack there was no staging, no watermark, and the writedown RDB held every row since start (193). So the
accepted decision (writedown with `-noPersist`) is a code change, not current behaviour. Once made, a missed
day has staging but no log: `.rdb.eodPast` writes the staged rows and reports the tail lost (`:284`).

**The loss window is up to two flush intervals, not one.** The cutoff is `now - FLUSH_INTV_MIN`
(`rdb-writedown.q:170`) and a flush runs every `FLUSH_INTV_MIN`, so memory holds between one and two
intervals. Measured with `FLUSH_INTV_MIN=1` at 1 row/s: 62 rows just after a flush, 87 rows 25 s later.

**Verdict.** With persistence on, staging plus the TP log rebuilds the closing day without any in-memory hold.
The limits are in section 7 (out-of-order times, an interrupted flush, volatile pending state).

## 3. Visibility in the window after end of day

Held rows are invisible: `.rdb.eodHold` moves them into `.rdb.held` and empties the live tables
(`rdb.q:264-267`). Queries read the live tables.

**Measured, intraday-writedown + query-scaling (`-m 1`), WDB killed before end of day, feed 1 row/s:**

| Moment | GW `all` `count energy` | Note |
|---|---|---|
| Before end of day | rdb 87, hdb 0, idb 1 | whole day visible once (88) |
| Just after end of day | rdb 0, hdb 0, idb 1 | 87 of 88 rows invisible; chained RDB and replica each hold 261 rows (3 tables) |
| New day flowing | rdb 9, hdb 0, idb 1 | rdb is the new day, idb is still the closed day's flushed row, with no date on either |
| WDB back, 20 s | rdb 9, hdb 88, idb 0 | closed day complete in the HDB, holds released, staging and marks gone |

**Measured, intraday-writedown on a core TP:** the same, except the chained RDB clears instead of holding
(0 held), nothing is pending on the TP, and when the WDB returns it moves the staging aside and the IDB reloads
empty: rdb 9, hdb 0, idb 0. The closed day is then visible nowhere until the operator's `.u.endAs`
(afterwards hdb 147).

**The known issue in the open work** (queries during end of day return 0 rows). The reproduction is
`tests/resolver/eod-live.sh`; it is on `origin/core-fixes`, not on `origin/stack-resolver` as the brief said
(`git show origin/stack-resolver:tests/resolver/eod-live.sh` fails; `origin/core-fixes` has it). It queries the
GW every 20 ms across a forced end of day and counts short, over and error answers. The cause is visible in
this tree: followers empty their live tables at once (`rdb.q:267`); the leader clears each table as it writes
it (`rdb.q:186`) and reloads the HDB only after all of them (`rdb.q:188,240`). I did not run that script.

With writedown attached and the WDB healthy, the code implies two short windows (not run live): the tail is
invisible from `.u.end` until the HDB reload, and the flushed rows can be counted twice between the HDB reload
(`rdb-writedown.q:224`) and the IDB reload signal that follows it (`:225`).

## 4. Memory cost

**Confirmed: with intraday-writedown attached, a held closing day is only the un-flushed tail.** The query RDBs
shed on the watermark push and on a timer backstop (`rdb-chained.q:55,71-77`). The IDB keeps the flushed rows
in memory until it is told to reload (`idb.q:39-55`). Measured: held 87 energy rows, flushed 1, day 88.

**Bound.** Rows held per query RDB = message rate x (end of day - last watermark).

- WDB healthy up to end of day: between 1 and 2 x `FLUSH_INTV_MIN` of rows. At 10,000 rows/s and 5 minutes
  that is 3 to 6 million rows per table set; at the 43-67 bytes per row measured for a 4-column table, roughly
  130-400 MB per RDB.
- WDB down for T before end of day: T plus up to 2 intervals. There is no upper bound short of the whole day.
- A held snapshot does not grow after it is taken. What grows is the new day, which also cannot shed while
  the WDB is down.

**Without writedown** every RDB holds the whole day in its live tables already. The hold re-labels those
vectors (`rdb.q:265`, no copy), so its cost is the new day accumulating beside it until the save confirms. In
that stack the hold is the failover save source (`rdb.q:303-312`), so it earns its memory.

**Staging and watermark when the WDB is down at end of day.** Nothing touches them: `today/`, `.today-date`
and `.watermark` stay as the closed day's (measured). The next day is protected twice:

- query RDBs ignore a watermark whose stamp is older than the TP's day (`rdb-chained.q:39-43`), so the new
  day is not shed by yesterday's watermark (measured: 9 new rows kept);
- the returning WDB moves `today/`, the watermark and the final mark to `stale-<date>/` before its first
  flush or shed (`rdb-writedown.q:104-119,155,184`), so nothing is merged into the wrong date.

No wrong shed or wrong merge was observed. The side effect is the mixed-day `idb` tier in section 3.

**Other memory peaks found while reading (code-derived, not measured):**

- Restart replay: `.u.rep` inserts the whole day (`rdb.q:385-390`), and only then the hook sheds
  (`rdb-writedown.q:345`). A WDB or query RDB restarted late in the day peaks at the whole day.
- Merge: `raze` of every int-partition then `sym xasc` per table in memory (`rdb-writedown.q:244-245,320-321`).
  The WDB peaks at the largest whole-day table, about twice over during the sort.

## 5. Options

| Option | Memory | Visibility of the closing day | Durability | Complexity | Ownership and volumes |
|---|---|---|---|---|---|
| A. Hold in RDB memory until confirmed (today) | tail per RDB, unbounded if the WDB was down before end of day; a second day stacks (`rdb.q:261-263`) | none: held rows are not served | redundant with the log when a WDB exists; essential without one | exists | no disk; fits any ownership model |
| B. Clear the RDBs, rely on the log, signal partial results at the GW | lowest | none for the tail, but stated: the GW can say so | log plus staging; nothing under `-noPersist` | small: a "day pending" flag the GW reads, in the same error-slot style as a down tier (`core/src/gw.q:13-15,175`) | none |
| C. Recovery process loads the closed day from the log and serves the rdb tier | one process holds the tail (or the day) | full | same as B | new process, new routing rule for "yesterday on the rdb tier" | read-only mount of `TPLOG_DIR` |
| D. Spill the held day to disk as a staging partition | low | full if the HDB side maps it | adds a copy the log already is | high: a second writer of staging, plus `.Q.en` against the shared sym file | breaks "no RDB ever saves"; needs a writable volume on every query RDB |
| E. Bounded hybrid: hold up to N, then release loudly | capped | none | as B beyond the cap | small on top of A | none |

D duplicates the TP log, which is already the on-disk copy of the held rows, and it is the only option that
makes a non-owner write data. C is the only one that restores visibility and is the natural later step; it
would also fix the mixed-day `idb` tier if it served the closed day by date.

## 6. Recommendation

**Default: the WDB recovers its own missed days; the RDB hold becomes a bounded buffer (E on top of B).**

1. On start-up and before its first flush, the WDB saves any closed day it finds evidence of: staging stamped
   earlier than the TP's day (the case `.rdb.i.checkStaging` only moves aside today) and, for a day with no
   staging, a TP log dated after its last closed day. `.rdb.eodPast` already does the merge. This needs one new
   durable mark (the last day closed) and removes the dependency on the TP remembering the day.
2. The TP holds nothing. The fencing TP keeps its pending marker only to tell the holders when to release.
3. The query RDBs keep holding the tail, capped.

**Bound: `RDB_EOD_HOLD_MAX_MB`, checked once when the snapshot is taken**, default sized to two flush intervals
of the deployment's peak rate. A snapshot is fixed in size, so one check suffices. A second unconfirmed day
counts against the same cap.

**Failure behaviour: over the cap, do not hold; verify that day's TP log exists and passes `-11!(-2;f)`; log an
error and raise a metric; clear.** If the log is missing or invalid and persistence is on, keep holding and
keep erroring: that snapshot is then the only copy. Under `-noPersist` clear and log the accepted loss.

**Does the core TP need the hold?** No. It has no fence and holds nothing now. What it lacks is the re-issue,
and item 1 supplies that from the WDB side, so the core TP stays unchanged.

Separately, the growth while the WDB is down is not an end-of-day problem and no hold policy fixes it. It
needs an alert on watermark age visible from a process that survives the WDB (the query RDBs or the TP).

## 7. WDB restart: which durability scenarios are covered

| Scenario | Status | Evidence |
|---|---|---|
| Crash mid-day, restart same day | covered: full replay, shed below the watermark, next flush writes only new rows | `rdb.q:385-390`, `rdb-writedown.q:155,345`; unit suite `writedown-test.q` passes |
| Down at end of day, fencing TP | covered: day pending, re-issued, staging plus log tail merged | `tp-ext.q:230-240`, `rdb-writedown.q:301-331`; measured live, 88/88 |
| Down at end of day, core TP | not automatic: stranded in `stale-<date>/` until `.u.endAs[date;1b]` by hand | measured live: hdb 0 after return, 147/147 after the manual call |
| Stale staging never merged into another date | covered | `rdb-writedown.q:104-119`; measured live |
| Death mid-merge after the tail was staged | covered by `.final-flushed`: the tail is not replayed again | `rdb-writedown.q:236,310-312`; unit `writedown-test.q:174-181` |
| Death between the mark and the tail's write | not covered: that tail is lost (stated in the header, `:46-49`); up to 2 intervals | code |
| Flush interrupted after an int-partition is written, before the watermark moves (`:186-198`) | not covered: the rows are flushed again and the merge keeps both copies | reproduced on the real file in a scratch suite: a 3-row day merged to 5 rows (prices 1 1 2 2 3) |
| Time-based flush and replay | not covered for feed-supplied times out of order: the flush takes the first n rows, the shed drops the first n rows | reproduced: a 3-row day merged to 2 rows, one row never written. Rows stamped by the TP are in order and unaffected |
| Outage spanning two ends of day | not covered: `.u.qs.eod` holds one date and is overwritten | `tp-ext.q:200-202` (code-derived) |
| TP restart while a day is pending | not covered: the pending marker is in memory only | `tp-ext.q:74` (code-derived) |
| Log deleted before the day is saved | not guarded | `rotate-logs.sh:45-57` |

Item 1 of the recommendation closes the core TP, two-day and TP-restart rows. The interrupted flush and the
out-of-order rows need a message-index watermark (the TP's `.u.i` at the flush) in place of a time.

## 8. What was run

- Three stacks from a private copy under the scratch directory, ports 42400-42499, started with
  `core/scripts/startup.sh` and stopped with `shutdown.sh` (all exit 0, ports confirmed free afterwards). The
  only kill was the writedown RDB of my own stack, by the pid it reported on the port I chose.
- A scratch unit suite on the real `rdb-writedown.q` in the private copy: 8 assertions, 7 passed. The one
  failure was my own expectation (the stamp is written before the watermark, `:197`), not a product defect.
- Unit layer on the private copy with the scratch suite removed: 2229 assertions in 37 suites, 2221 passed,
  0 failed, 8 skipped. `tests/unit/README.md:242` records 2232 assertions for 2026-11-17; the copy excluded
  `reports/`, `tick/`, `tick-x/` and `e2e-results/`, which I take to be the difference but did not confirm.
- Not run: `python3 -m unittest discover -s tests` (no code changed, and it starts stacks on ports outside my
  range); `tests/resolver/eod-live.sh` (other branch); the composition e2e harness.

Raw output: `<scratch>/wdb-eod/run-iwqs.out`, `run-iw.out`, `run-np.final.out`, `zzscratch-test.q`, `exp.sh`,
`bench/replay.q`, where `<scratch>` is
`/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad`.

## 9. Unverified

- The two short windows in a healthy writedown end of day (tail invisible, then flushed rows counted twice):
  from the order of lines 224-225, not observed.
- Restart-replay and merge memory peaks: from the code, not measured.
- Two-day outage and TP restart while a day is pending: from the code, not reproduced.
- Core stack without writedown, leader down at end of day (the day is in the log only, nobody replays it):
  from `u.q:70,107` and `rdb.q:410,418`, not run.
- Bytes per row and replay times are from a synthetic 4-column table on a laptop.
- All live counts are from a 2-3 minute day at 1 row/s per table; they show the mechanism, not scale.

## 10. Follow-ups

1. WDB-driven recovery of missed days with a durable last-closed mark (section 6, item 1).
2. Cap on the RDB hold with the log check before release.
3. Watermark-age alert from a process other than the WDB.
4. Message-index watermark; atomic int-partition write (write to a temp name, rename, then move the watermark).
5. Filter the restart replay by the watermark as it is read, as `.rdb.i.logTail` already does.
6. On-disk merge at end of day so the WDB does not hold a whole-day table.
7. Decide the `-noPersist` cutoff: either flush to `now`, or document the window as two intervals.
8. `rotate-logs.sh`: refuse to delete a log whose date has no HDB partition.
9. Date the `idb` tier, or empty it at end of day, so it cannot serve yesterday beside today.
