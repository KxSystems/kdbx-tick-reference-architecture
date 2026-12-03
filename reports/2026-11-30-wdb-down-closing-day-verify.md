# Verification: closing day when the WDB is down at end of day (2026-11-30)

Regression agent (opus). Independent check of the analysis in `reports/2026-11-30-wdb-down-closing-day.md`. No
product code, tests or docs were changed. This report is the only repo file I wrote. HEAD is unchanged and nothing
was committed.

## Tested snapshot

- Branch `architecture-decomposition-by-component`, `git rev-parse HEAD` = `8621ca8558d0a33bf1ebb5e6bf45c51523f43da6`.
- `git diff | shasum -a 256` = `e3b0c442…b855`, the hash of an empty diff. The working tree was clean apart from the
  untracked first report.
- I made a private copy with `COPYFILE_DISABLE=1 tar`, excluding `app/`, `.git`, `.venv`, `*/.venv`, `site` and
  `reports`. It is at `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/hold-verify/tree`.
- I ran two stacks from the copy. Both stopped cleanly with `shutdown.sh`, and every port in 42500-42540 was free
  afterwards.
  - **Stack A** is core plus intraday-writedown, which gives a core TP. It used ports 42500-42507.
  - **Stack B** is intraday-writedown plus query-scaling at `-m 1`, which gives a fencing TP. It used ports
    42520-42532.
  - Both ran with `FLUSH_INTV_MIN=1` and `FH_TIMER=1000`, so each table got 1 row/s.
- I forced end of day with `.u.endofday[]` on the TP. Long runs were wrapped in `caffeinate -i -s`.
- Evidence files are under `.../scratchpad/hold-verify/`:
  - `A/` and `B/`: probes `p*.out`, `newday-*.out`, `logcount-*.out`, `hdbcheck-*.out` and the `proclogs/`
  - `probe.q`, `logcount.q`, `hdbcheck.q`, `inject.q`, `step*.sh`
  - `zzverify-test.q` with its output `zzverify.out`
  - `unit-full.out`

## Results

| Suite / experiment | Expected (from the analysis) | Observed | Verdict |
|---|---|---|---|
| TP holds no rows; only `.u.qs.eod` under query-scaling | TP tables empty, heap flat | Both stacks: TP tables 0/0/0/0 in every probe. Heap stayed at 0.78-0.84 MB through 5 forced ends of day and one TP restart. Timer 1000 ms, so the publish-on-`upd` variant runs (`tick.q:105-111`); `launch.sh:293` passes no `-t`. | CONFIRMED |
| Closing-day TP log on disk and replayable after rotation | Old file left, new file opened | A: `tpLog2026.11.30` 103978 B, `-11!(-2;f)`=1124, equal to `.u.i` before end of day. Full replay gives 281 rows/table, which is 182 flushed plus a 99-row tail. B: 1268 messages = `.u.i`, 317 rows/table. New log `tpLog2026.12.01` is 8 B. `tick.q:88`. | CONFIRMED |
| Tail size with the WDB healthy | One to two flush intervals | Sawtooth at F=60 s and 1 row/s: 60 rows right after a flush, 115 rows 55 s later, back to 60 at the next flush. The WDB and the chained RDB were identical (`A/tail-sample.out`). | CONFIRMED |
| Core TP, WDB down at end of day | No hold; day stranded until an operator acts | The chained RDB cleared its 99-row tail at `.u.end`. The WDB returned at 14:22:42 and moved staging to `stale-2026.11.30` with its watermark. HDB had no partition. Manual `.u.endAs[2026.11.30;1b]` then wrote 281/281/281 rows, all distinct, equal to the log, with 297 rows recovered from the log. | CONFIRMED |
| Fencing TP, WDB down at end of day | Automatic save on return | No leader at end of day. CHAINED_RDB and RDB_0 each held 405 rows (135 x 3). On return the TP promoted and re-issued; the WDB saved from 4 staged int-partitions plus 405 recovered rows. HDB got 317/317/317, all distinct, equal to the log. Holds were released and `.u.qs.eod` cleared. | CONFIRMED |
| GW query for the closing day while the WDB is down | Tail invisible; idb serves the closed day undated | **A:** `all count energy` was rdb 0, hdb 0, idb 182 after end of day, then rdb 33 / hdb 0 / idb 182 once the new day flowed. The rdb rows include the new day's 00:00:01 rows; the idb rows are the closed day's 14:15-14:18. After the WDB returned: rdb 43, hdb 0, idb 5, so the closed day was in no tier. **B:** rdb 0 then 92, idb 182, hdb 0; the 405 held rows are not queryable. After the save: hdb 317, idb 0. | CONFIRMED (A extends it: see F5) |
| Day N staging and watermark when day N+1 starts without the merge | Not applied to the new day | New-day rows stamped 00:00:01-05, below W_N (14:18:59 in A, 14:19:06 in B), were kept for more than 80 s (A) and more than 130 s (B) on every query RDB. The stamp file still said N and the watermark file still held W_N, but `readWatermark[]` returned null (`rdb-chained.q:39-43`). On return the WDB moved the N staging aside before flushing (`rdb-writedown.q:155,184`) and staged N+1 correctly. | CONFIRMED |
| Outage spanning two ends of day | (analysis: unverified, from code) | `.u.qs.eod` kept only 12.02. On return 12.02 was saved (20/20). 12.01 was **not saved**: `stale-2026.12.01` was left, and the holders kept 252 rows of 12.01 indefinitely. Manual `.u.endAs[2026.12.01;1b]` gave 178/178 and released them. | CONFIRMED live (F2) |
| TP restart while a day is pending | (analysis: unverified, from code) | After the restart `.u.qs.eod` was null. The WDB returned and 12.03 was **not saved**. Holders kept 204 rows. The log was intact (272 messages, 68 rows/table). | CONFIRMED live (F3) |
| Closing-day log missing when the WDB returns | (not covered by the analysis) | 12.04 had 1 int-partition staged (25 energy rows), and its log was moved aside (109 energy rows). The WDB logged "Saving 2026.12.04 from its 1 staged int-partition(s) ... and 0 recovered row(s)" and acked OK. The TP relayed the confirmation and **both holders released 252 rows**. HDB got 25/26/25 against 109/110/109 in the log. | NEW DEFECT (F1) |
| Interrupted flush (real `rdb-writedown.q`, scratch suite E1) | Duplicates | A 3-row day merged to `1 1 2 2 3` | CONFIRMED |
| Out-of-order rows (scratch suite E2: one row stamped 23:59:59.9 logged after the roll) | Analysis says TP-stamped feeds are unaffected | A 5-row day, in arrival order and from one feed, reached the partition as 4 rows (`0 2 3 4`): a1 was shed without ever being written | REFUTES the carve-out (F4) |
| `-noPersist` writedown | No flush today; window up to 2 intervals | No flush, confirmed by code (`rdb-writedown.q:181,215`) and by `writedown-test.q:131`, which passes. The window also includes the whole WDB downtime (derived, not run) | PARTLY REFUTED (see the noPersist section) |
| Unit layer on the copy | 2229 assertions | 2229 assertions, 37 suites, 2221 passed, 0 failed, 8 skipped. The 3-assertion and 3-skip gap against README (2232) is `components/mcp/tests/unit/errors-test.q:46` and `gating-test.q:81,92`: "server venv not built". It comes from the excluded MCP venv, not from leaving out `reports/`, `tick/` or `tick-x/`; my copy includes `tick/` and `tick-x/` and gives the same 2229. | Analysis's assumption REFUTED (cause) |
| `eod-live.sh` location | On `origin/core-fixes` | `git cat-file` fails on `origin/stack-resolver`; `git ls-tree origin/core-fixes` lists the file. No fetch. | CONFIRMED |

I checked every file:line in the analysis against the snapshot. All of them point at the code described:
`tick.q:88,105-111`, `u.q:70,107`, `rdb.q:251,258-269,264-267,303-312,353,385-390`, `tp-ext.q:74,200-202,230-240`,
`rdb-chained.q:39-43,55,66-68,71-77`, `rdb-writedown.q:104-119,145-150,155,170,181,184,186-198,215,224-225,236,244-245,254-291,301-331,345`,
and `idb.q:39-55`.

## Memory bound under writedown, re-derived

Let F be the flush interval. The WDB timer is `F*60000` ms (`rdb-writedown.q:354`), and the flush is rate-limited
to one every F minus 1 s (`:352`). Call the period between flushes P, which is about F. A flush at time t writes
rows with time below t - F (`:170`). Memory just after it holds the window [t - F, t), and memory just before the
next one holds [t - F, t + P).

- **WDB healthy.** Every query RDB (CHAINED_RDB and each replica RDB_i) and the WDB itself hold between rate x F and
  rate x (F + P), so about 2F. I measured 60 to 115 rows at F = 60 s. At end of day under a fencing TP, each query
  RDB holds that tail as a fixed snapshot until the confirmation arrives. Under a core TP the tail is cleared, so
  there is no hold.
- **WDB down since its last flush at t_f.** The tail at end of day is rate x (F + (EOD - t_f)), which grows with the
  outage. In B it was 138 s of rows (135) at F = 60 s. After end of day the live tables grow at the full rate with no
  shed. A second missed end of day adds a second snapshot (`rdb.q:261-263`).
- **The cost multiplies.** Every query RDB holds the same rows: CHAINED_RDB and RDB_0 held identical 405-row
  snapshots. Stack-wide memory is therefore (1 + scale) times the per-RDB figure.
- **Holds can become permanent.** Under F2 and F3 no code path ever releases a hold, so it lasts until an operator
  acts.
- **Peaks besides the hold, from code, not measured:**
  - A restart of any writedown-role RDB replays the whole current day before the shed hook runs (`rdb.q:385-390`,
    then `rdb-writedown.q:345`, `rdb-chained.q:71-74`).
  - The end-of-day merge razes each table's whole day in memory and sorts it (`rdb-writedown.q:244-245,320-321`).

## Findings (new or upgraded), most severe first

**F1 (high). A recovery with no TP log reports success, and the holders then drop the only remaining copy of the
tail.**
- **Code:** `rdb-writedown.q:283-284` logs an error and returns an empty tail. `:314-316` refuses only when there
  are no int-partitions **and** no tail, so `:330` returns 1b. That flows through `rdb.q:336-339` and `:359`
  (ack OK), `tp-ext.q:215-219` (relay) and `rdb.q:273-277` (release).
- **Reproduction:** in stack B, stage one 12.04 flush, kill the WDB, force end of day, move `tpLog2026.12.04` aside
  and restart the WDB.
- **Evidence:**
  - `B/p9-nolog.out`
  - The WDB log line "Saving 2026.12.04 from its 1 staged int-partition(s) ... and 0 recovered row(s)"
  - The holder logs, "252 held row(s) released"
  - HDB 25/26/25 against the log's 109/110/109 (`B/logcount-1204.out`)
- **Effect:** 84 rows per table were lost even though two processes still held them.
- **Same path, from code:** a partly corrupt log takes the same route, because `:286` "keeping what was read" still
  reports success.

**F2 (high). An outage across two ends of day strands the earlier day, and its hold on every query RDB never
clears.**
- **Code:** `tp-ext.q:200-202` overwrites `.u.qs.eod`. `rdb-writedown.q:104-119` moves the 12.01 staging aside, and
  nothing re-issues that day.
- **Evidence:** `B/p6-two-eods.out` and `B/p7-back-after-two.out`. HDB has 2026.11.30 and 2026.12.02 but no 12.01
  directory at all, so queries for 12.01 return nothing silently.
- **Recoverable by hand** with `.u.endAs[2026.12.01;1b]`, which gave 178/178.

**F3 (high). A TP restart while a day is pending loses that day the same way.**
- **Code:** `tp-ext.q:74` keeps `.u.qs.eod` in memory only.
- **Evidence:** `B/p8-tprestart.out`. After the restart `.u.qs.eod` was null, 12.03 was not saved, and the holders
  kept 204 rows.

**F4 (medium). Time-ordering losses also hit the tree's own in-order feeds at every real midnight.**
- **Why the analysis's carve-out does not apply:** the analysis says rows stamped by the TP are unaffected. The TP
  re-stamps only when the first column is not a timespan (`tick.q:109`). Every feed here supplies its own `.z.N`
  time (`samples/data/fh-analytics/publish-synthetic.q:12,19`), and the RTE republishes `energy` with the feed's
  time (`rte.q:124`).
- **How a row straddles midnight:** the TP rolls the day before it logs a message (`tick.q:107`). A row stamped
  23:59:59.x that arrives after the roll lands at the head of day N+1.
- **What goes wrong:**
  - `n#v` (`rdb-writedown.q:189-192`) writes that row in place of the oldest real row.
  - The next `shedBelow` (`:145-150`) drops the real row without writing it.
  - On the query RDBs the same row is shed from view (`rdb-chained.q:46-52`).
- **Reproduced** on the real file in scratch suite E2: 5 rows in, 4 written. This was a unit-level experiment, not
  a live midnight.

**F5 (medium). On a core TP the closed day disappears from every tier once the WDB returns, and only one log line
says so.**
- **Code:** `rdb-writedown.q:117` signals the IDB after the move, so the IDB reloads without the closed day.
- **Evidence:** `A/p5-wdbback.out`, where GW `all` gives rdb 43, hdb 0, idb 5. Before the return, idb still served
  182 closed-day rows.
- **No alert:** there is no metric for a stale directory (`rdb-writedown.q:358-364`). The only signal is the error
  logged at `:109`.
- **Expiry risk:** `rotate-logs.sh` deletes logs by name date only (the `cleanup_tplogs` function), so the tail
  expires after `--tp-keep-days` (default 7).

**F6 (low, docs). The loss window is understated by a factor of two.**
- **Where:** `components/intraday-writedown/component.env:7` says FLUSH_INTV_MIN is "the maximum data-loss window",
  and `rdb-writedown.q:49,279,284` say "at most FLUSH_INTV_MIN".
- **What I measured:** the un-flushed tail reaches about 2F (115 rows at F = 60 s).

**F7 (low, unverified, code read only). Under `-noPersist` with a fencing TP, a re-issued past day clears the
receiving RDB's new-day live tables.**
- **Code:** `rdb.q:350-354`. With NO_PERSIST, neither the save branch nor the hold branch is taken, so the call goes
  to `.rdb.eodClear[]`.
- **Exposure:** the window is only the rows received between reconnect and the re-issue. I did not run this.

## `-noPersist` loss window

My derivation comes from code and was not run. The analysis's figure of "up to two flush intervals" covers only the
rows in memory at the crash, [W, c), which is at most F + P. Under `-noPersist` there is no log, so there is nothing
to replay:
1. A restarted WDB gets rows only from its restart time r onward (`rdb.q:388`).
2. Its first flush that writes rows moves the watermark past r (`rdb-writedown.q:196-200`).
3. The TP relays that watermark, and every query RDB sheds [W, r) without it ever being written (`rdb-chained.q:55`).

The loss is therefore [W, r): up to F + P plus the whole WDB outage, and the rows are lost from queries as well as
from disk.

The owner accepted a one-interval window. That needs a cutoff of `now`. With that cutoff, a late row with a time
below W is shed without being written (`:145-150`), and the risk grows with F4.

## Comments on the recommendation

- The default fits the evidence: the WDB recovers at start-up, the TP holds nothing, and the hold is capped. F1-F3
  show that today the hold protects nothing even under a fencing TP, because recovery depends on the TP's
  in-memory marker.
- Item 1, the durable "last day closed" mark, should be explicit and per table, not inferred from HDB directories.
  `.Q.chk` in `batch-ingest/src/batch.q:534` and `dual-mode/src/enrich-load.q:67,99` creates empty stubs for the
  WDB's tables in other writers' dates.
- Item 4, keeping the hold when the log is missing, is not current behaviour. F1 is the reason it is needed.

## BLOCKED and unverified

- **Not run because of the port rule:** `python3 -m unittest discover -s tests`, `core/tests/run_e2e.py` and
  `components/intraday-writedown/tests/run_e2e.py`. The harness takes its ports from `bind(0)`, which puts them in
  the ephemeral range outside 42500-42999 (`core/tests/run_e2e.py:60-63`). I drove `startup.sh`, `restart.sh` and
  `shutdown.sh` directly with my own env files instead.
- **No real local midnight:** I did not observe one. End of day was forced, and the new day was simulated by
  injecting rows stamped 00:00:01-05. F4 is unit-level only.
- **From code only:**
  - the `-noPersist` window (and F7)
  - the restart-replay and merge memory peaks
  - the healthy-EOD double count between the HDB reload and the IDB reload
  - a core-only stack with the leader RDB down at end of day
- **Not re-measured:** bytes per row and log replay timings. My live counts come from a few minutes at 1 row/s per
  table, so they show mechanism, not volume.
- **Linux host:** not used. No step required it.
