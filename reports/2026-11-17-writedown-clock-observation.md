# Live clock-wrap observation, intraday-writedown, 2026-11-17

Hand-back of the `opus` test agent, saved by the delegating session. Claims are the agent's. Snapshot taken 13:06 EST into `/private/tmp/tz-midnight` (state before the day's later edits); no commit, no change to the checkout, ports 42001-42010 and 42100-42109.

## Verdict

- Local-midnight wrap observed live: **PASS, 47 of 47 checks**. Nothing lost, nothing duplicated, no row under the wrong date.
- UTC-midnight script `tests/live/utc-midnight-observe.sh`: written and dry-run, last dry run **PASS 33 of 33** (after three script fixes found by earlier dry runs). **The real run (18:50 to 19:10 EST) has not been done.**
- Sweep: no remaining UTC/local clock bug in `components/intraday-writedown` or `samples`.

## 1. Local-midnight wrap

`TZ=XXX-5:46` (POSIX fixed offset, UTC+05:46) so local midnight fell at 13:14:00 EST; q's `.z.P` was verified offset +5:46 from `.z.p`, and the TP, FH, writedown RDB and IDB all reported the local clock. Stack: core + intraday-writedown on 42001-42008, `FLUSH_INTV_MIN=1`, sample feed at one row per second into energy, weather and weatherHeatIndex, started at local 23:54:22. An observer sampled every tier every 5 seconds; ground truth is the two TP logs replayed.

Timeline (local): flushes at 23:55:24 to 23:59:24 with cutoffs 23:54:24.45 to 23:58:24.45. TP `.u.end 2026.11.17` at 00:00:00.4507; the writedown RDB ran its leader end of day and finished at 00:00:00.592. For the first interval after midnight the sampled cutoff was exactly `0D00:00:00.000000000` (floored at zero; never negative, never 23:5x) and the flush at 00:00:24 wrote nothing. By 00:01:02 the cutoff was positive again. Flushes continued at 00:01:24 onward with the int-partition counter back at 0 and staging stamped 2026.11.18.

| Source | Rows per table |
|---|---|
| TP log 2026.11.17 | 337 |
| HDB partition 2026.11.17 | 337, identical rows |
| TP log 2026.11.18 | 359 |
| New day: IDB 325 + writedown memory 34 | identical to the 2026.11.18 log |
| GW `all` | rdb 34 + hdb 337 + idb 325 = 696 = 337 + 359 |

The last row before midnight (23:59:59.452) is in the HDB; the first after (00:00:00.452) is in the new day's IDB. No HDB row at 24:00 or later; no new-day row stamped 23:00 or later; weather `dateTime` (`.z.Z`) has no row on the wrong date; one HDB partition and one end-of-day line. Assertions included: chained RDB equals writedown memory, IDB below the watermark and memory at or above it, IDB and memory disjoint, no duplicate (time, sym), cutoff never wraps and drops exactly once at the roll.

## 2. UTC-midnight script

Placed in the checkout at `tests/live/utc-midnight-observe.sh` (macOS only: BSD `date -r`). It starts core + intraday-writedown under the machine's own TZ from `--start` (default 18:50), publishes across the local time of the next UTC midnight (19:00 EST), pauses the feed at `--end` (default 19:10) and asserts: no end of day and a single TP log; flush cadence and cutoff continuity; IDB plus writedown memory equal the TP log exactly; rows within a minute either side of the event reached the IDB; GW `all` equals the log. In real mode it also asserts the UTC date changed during the window. It refuses to run if a port is busy, the event is outside the window or the window is too tight or crosses local midnight. `--window 7` is the dry-run mode with a synthetic event.

Dry runs: run 1 FAIL (right-to-left evaluation in the assert), run 2 32 of 33 (a boolean index instead of `where` made one check vacuous; fixed and re-verified offline), run 3 PASS 33 of 33.

## 3. UTC/local sweep

UTC `.z.p` remains only for elapsed-time rate limiting and timeouts (`rdb-writedown.q:353`, tests `eod-fill-test.q`, the e2e `waitFor` deadline) and in comments: intended. `.z.D`, `.z.P`, `.z.N` and `.z.Z` are used everywhere the data clock matters, including the feeds and `samples/analytics` date defaults.

Outside the brief, not edited:
1. Proclog timestamps are UTC (`.z.p`) while the data is local, which confuses reading logs around a roll (cosmetic, in the core logger).
2. The writedown RDB logs "RDB end-of-day priority [ineligible]" at startup before the extension sets priority 0; it still acted as leader. The log line is wrong.
3. Unverified latent edge: a row stamped just before midnight that reaches the TP after the roll would sit in the new day with a time of 23:59:59.x, and the flush/shed logic assumes arrival-ordered times (`rdb-writedown.q:136` and around `:186`). The live feed's phase (about 0.45 s past the second) never hit it; it would need a feed ticking within milliseconds of midnight.

## Not verified

The real UTC-midnight run; any `FLUSH_INTV_MIN` other than 1; Linux; DST rules (the TZ was a fixed offset); a writedown RDB restart across midnight; unit or e2e suites (live observation only).
