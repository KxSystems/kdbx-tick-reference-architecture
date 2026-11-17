# 2026-11-16: priority election with a fenced end of day (F2, F4–F7)

Branch `architecture-decomposition-by-component`, uncommitted. Built as designed in the read-only
analysis, plus the two owner additions (a leader that dies mid-save; the writedown composition
fix that survives an RDB return). Developed in the checkout, stacks run from a private copy
(`/private/tmp/tkxL1`, deleted at the end), kills by pid only.

## 1. Reproductions (before any code change)

| Finding | Unit (stubbed TP, pre-fix tree) | Live stack (pre-fix tree) |
| --- | --- | --- |
| F5 unready follower promoted | reproduced: leader closes with a registered-but-unreplayed follower -> `RDB_0` promoted | by reasoning only (no readiness in the protocol) |
| F6 chained RDB promoted when the writedown dies | reproduced: `CHAINED_RDB` promoted | **reproduced** on `-c intraday-writedown,query-scaling -m 1`: registry after the kill `CHAINED_RDB` leader 1b |
| F4 no leader after a TP restart with the core RDB down | reproduced: two followers register, no leader | by reasoning (same rule) |
| F7 returning writedown RDB + replica double save | reproduced: `.u.end` on a writedown RDB the TP recorded as follower wrote the date partition | **reproduced** on the same stack: the returned writedown had `MAIN_FLAG 0b` and still saved the day (HDB = closing count) while the "leader" (the chained RDB) saved nothing — the saver and the leader were different processes |
| F2 leader dies mid-save | reproduced: a follower's `.u.end` leaves no copy of the day anywhere (count 0, no hold) | partial: on `-c query-scaling -m 2` the followers were empty right after `.u.end` (so a leader death mid-save loses the day); the kill itself landed after the save because the busy leader could not answer `.z.i` (fixed in the new Phase 7e by resolving the pid first). The post-fix Phase 7e kills the leader mid-save for real and the day is saved by `RDB_0` from its held rows |

Repro suite (scratch, not in the tree): 5 assertions, 5 failed pre-fix; all behaviours now pass in the
suites below.

## 2. Design as built

**Registry (core `core/src/u.q`).** `.u.RDB_CONNECTIONS` gains `role`, `priority` (long, null = never
elected), `ready` (u.q:37). `.u.regRDB[pn;spec]` accepts the legacy boolean (1b -> leader/0, 0b ->
follower/100) or a `role`priority(`leader) dictionary through `.u.regSpec` (u.q:47-63); a core TP records
the flag asked for. New async `.u.rdbReady[pn]` (u.q:65) and `.u.eodAck[pn;d;ok]` (u.q:70, a no-op on a
core TP).

**RDB (`core/src/rdb.q`).** `-eodPriority n` / `RDB_EOD_PRIORITY_<procName>` / `RDB_EOD_PRIORITY` / role
default (leader 0, follower 100, other null) in `.rdb.eodPriority`, `.rdb.i.priorityPinned` (77-88).
`.rdb.tpDate` (89, from the handshake, advanced at EOD), `.rdb.replayOk` set by `.u.rep` (94, 384-390),
`RDB_EOD_ACK_TIMEOUT_MS` (99). One TP seam `.rdb.i.tpSend` (210), the TP's capabilities from the handshake
`.rdb.i.tpCaps` (214), `.rdb.i.announceHdbs` sent only when the TP defines `.u.rdbHdbs` (219-224).
`.rdb.eod` is the leader action only (234-240); `.rdb.eodClear` the follower action (243).
`.rdb.held` / `.rdb.heldSince` (250-251), `.rdb.eodHold` (257), `.rdb.eodConfirmed` + `.u.eodConfirmed`
(272-278), `.rdb.i.runEod` (289), `.rdb.i.saveHeld` (302: install the snapshot, run `.rdb.eod`, put the new
day back, drop the hold on success), `.rdb.i.ack` / `.rdb.i.pendingAck` / `.rdb.i.resendAck` (315-320:
re-sent on the next connect when the TP was unreachable), `.rdb.eodPast` / `.rdb.i.runPast` (330-340: a
day that closed before this RDB connected; default refuses), `.rdb.i.endOfDay[x;fenced]` (347-361),
`.u.end` (364, core TP: own flag decides), `.u.endAs[x;ldr]` (368, fencing TP), the overdue-hold report
on the housekeeping timer (373-378), handshake (400-430: sends role/priority/MAIN_FLAG, reads back the
flag, `.u.d`, the capabilities, announces readiness only when the replay succeeded), metrics
`rdb_eod_priority rdb_replay_ok rdb_eod_held_days rdb_eod_held_rows rdb_eod_unconfirmed` (512-516).
A fenced leader whose live-table save fails holds the leftovers under the date (so the next day's rows
never mix with them) and acks 0b.

**Election (`components/query-scaling/src/tp-ext.q`, rewritten).** `.u.qs.elect[]` (115) is pure:
alive, ready, non-null priority, ordered by (priority, shortlex procName, handle). `.u.qs.settle[reason]`
(150) runs after every registration, readiness and close: demote before promote (both async through
`.u.qs.rdbCall`, 63), preempt only on a strictly lower priority, HDB-list union handed to the new leader,
`.u.qs.epoch` bumped, one line `Leader RDB: old -> new (priority p) epoch n reason r`, error when nobody is
eligible. `.u.regRDB` wrapper (87) records nobody as leader; `.u.rdbReady` wrapper (102) settles.
`.u.failoverRDB` (172) keeps its name on the close chain. Seams: `.u.qs.rdbCall`, `.u.qs.subCall`,
`.u.qs.caller`. State under `.u.qs.*` only (tp-state-names suite still guards the reserved names).

**Fenced EOD (same file).** `.u.end` (187) sends `(.u.endAs;d;h=leader)` to every alive RDB and the
plain `.u.end` to other subscribers, every send trapped (an un-trapped failure would have aborted
`.u.endofday` before the date advanced). `.u.eodAck` (207): ok -> relay `(.u.eodConfirmed;d)` to every
other alive RDB and close the wait; failed -> the saver is demoted and marked not ready (out until it
reconnects), the next leader is promoted and told `(.u.endAs;d;1b)` (`.u.qs.reissueEod`, 225, also from
the close hook and when a leaderless day gets its first eligible RDB). A slow save is never reissued:
after `RDB_EOD_ACK_TIMEOUT_MS` the wait is an error once + `tp_eod_unconfirmed`, followers keep holding.
Operator remedies: `.u.qs.resolveEod[d]` on the TP (240), `.rdb.eodConfirmed[d]` / `.u.endAs[d;1b]` on a
holder. Metrics `tp_leader_epoch tp_leader_present tp_eod_pending tp_eod_unconfirmed` (256).

**Intraday-writedown.** `rdb-writedown.q`: priority 0 unless pinned (43-44); flush only while
`MAIN_FLAG` (133-135); staging stamped with the TP's day at `<IDB_DIR>/.today-date` (61-69);
`.rdb.i.checkStaging[cur]` moves a staging dir of an earlier day (and its watermark) to
`<IDB_DIR>/stale-<date>` loudly instead of merging it into today (76-91), called before every flush,
after replay and at EOD; `.rdb.eod` (166) merges only staging of day `x` (`.rdb.i.eodMerge`, 185) or
writes a held day straight from memory when the staging is the newer day's (`.rdb.i.eodDirect`, 236);
`.rdb.eodPast` (209) merges a closed day's int-partitions from `today/` or `stale-<date>/` without
touching the new day in memory. `rdb-chained.q`: `.rdb.eod` -> `.rdb.eodClear` (50), `.rdb.readWatermark`
ignores a watermark whose stamp is older than the TP's day (26-30); priority stays null.

**Without query-scaling** nothing changes for the operator: the core TP sends plain `.u.end`, the leader
saves, followers clear at once, no ack, no hold (verified by the core harness x3 and the intraday e2e).

## 3. Files changed (all under the checkout)

Code: `core/src/u.q`, `core/src/rdb.q`, `components/query-scaling/src/tp-ext.q`,
`components/intraday-writedown/src/rdb-writedown.q`, `components/intraday-writedown/src/rdb-chained.q`,
`core/VERSION` (1.2.0 -> 1.3.0: additive hooks), `components/query-scaling/component.q` and
`components/intraday-writedown/component.q` (`.comp.version` 0.1.0 -> 0.2.0).

Tests: `components/query-scaling/tests/unit/failover-test.q` (rewritten, 98 assertions),
`tests/unit/rdb-eod-test.q` (new, 47), `components/intraday-writedown/tests/unit/writedown-test.q`
(56 -> 72), `components/query-scaling/tests/unit/tp-state-names-test.q` (51 -> 53; scanner expectation
now derived from the file, stubbed registration in the new shape), `components/query-scaling/tests/e2e-test.q`
Phase 7 rewritten (7a exactly `RDB_0`; 7b `restart.sh RDB` reclaims; 7c `restart.sh TP` re-derives; 7d the
second EOD saved once, confirmed, holds released; 7e the leader killed mid-save, `RDB_0` saves the held
day, every HDB complete), new `components/query-scaling/tests/composition-test.q` +
`run_composition_e2e.py` (`-c intraday-writedown,query-scaling -m 1`: kill writedown then return it; kill
it and let the replica save, stale staging moved aside on return; chained alone never promoted, leaderless
day held and saved by the returning writedown; two kills; TP restart in the middle),
`components/intraday-writedown/tests/e2e-test.q` (stamp written/removed, roles and priorities, nothing held
under a core TP). Also fixed a latent vacuous check: `system "grep ...; true"` never captures the output of a
compound command, so the old "no RDB log has END OF DAY SAVE FAILED" check always passed; both e2e suites
now use a trapped `grep -l`.

Docs: `components/query-scaling/README.md`, `OPERATIONS.md` (§5 restart text, settings row, Known limits,
Troubleshooting rows), `core/README.md` (settings rows, End of day, hooks table), `ARCHITECTURE.md`,
`CONTRIBUTING.md` (hooks table, reserved names, §7 version table), `components/intraday-writedown/README.md`
(how it attaches, Leadership and the staging stamp, trade-offs, testing), `components/_template/README.md`,
`components/README.md` (version note), `tests/unit/README.md` (prose rows + the new suite's row; the totals
line was left for the owner), headers of `tp-ext.q`, `rdb.q`, `u.q`. Not edited: `IMPLEMENTATION.md`
(lines 526 and 542 still describe the old first-alive rule).

## 4. Verification (macOS, this host)

| Run | Result |
| --- | --- |
| `q tests/unit/run-unit.q -q` | 1799 assertions / 34 suites, 0 failed, 9 skipped (start of task: 1450 / 31; my suites add 123 assertions, other agents added three suites meanwhile) |
| `python3 -m unittest discover -s tests` | 36 OK |
| core harness x3 (`core/tests/run_e2e.py`) | 83/83, 83/83, 83/83 |
| `components/query-scaling/tests/run_e2e.py` | 98/98 (suite 75/75) |
| `components/query-scaling/tests/run_composition_e2e.py` (new) | 72/72 (suite 49/49), 5.4 min |
| `components/intraday-writedown/tests/run_e2e.py` | 65/65 |
| `components/query-api/tests/run_e2e.py --scaled` | 86/86 |
| `components/dual-mode/tests/run_e2e.py --scaled` | 88/88 |

Observation while running from the private copy: on macOS `/tmp` is a symlink, so a harness started with
`cwd=/tmp/tkxL1` while the scripts resolve `RA_HOME=/private/tmp/tkxL1` makes `restart.sh` / `scale.sh` /
`monitor.sh` (invoked from the suite through `.ra.home`) miss the stack's processes and launch new ones
the harness's `shutdown.sh` cannot see (orphans, killed by pid). Running from `/private/tmp/tkxL1` is
clean. Not a product change; worth a note in the launcher docs.

## 5. Remaining limits

- Within one priority class the leader is whoever replayed first (a later-ready equal-priority RDB never
  displaces a sitting leader, by design); across classes the order is fixed.
- A TP restart during a fenced end of day loses the pending state: the leader's ack is re-sent on
  reconnect (`.rdb.i.pendingAck`) and relayed; a holder whose confirmation never arrives reports it after
  `RDB_EOD_ACK_TIMEOUT_MS` and the operator resolves it.
- A day that no eligible RDB held (writedown RDB and every replica down at its end of day) is saved by the
  returning writedown RDB from its staged int-partitions; the un-flushed tail (at most `FLUSH_INTV_MIN`)
  was only on the chained RDB, which is never a saver, and is lost — the component's documented loss
  window. The chained RDB cannot be made the last-resort saver without giving it a write path.
- A leader whose save fails is demoted and marked not ready until it reconnects (deliberate: it stops a
  re-elect loop); under intraday-writedown that also stops flushing until the operator restarts it.
- The composition's `all` double count (`rdb` + `idb` on a replica) is unchanged.
- Linux not run from here (VPN host not attempted in this task): the election and the fenced EOD have no
  OS-specific code, but the composition e2e and the Phase 7e timing (`sleep 4` in the slowed save,
  `sleep 0.7` before the kill) should be confirmed on the Linux host.
