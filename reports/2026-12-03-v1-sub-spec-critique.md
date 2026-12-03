HAND-BACK (spec critique, read-only)

Files changed: none. I created no files in the repo.

Method and limits: I read core/utils/sub.q (router, deliver, connect, replay, pc hook, timer), core/src/rdb.q (.u.rep, .rdb.i.handshake, onHandshake, connectTP, cadence, timer, pc hook, metrics) and grepped tests and components for upd, .u.end, .u.rep, TP_H and connectTP. I ran no suites and started nothing. Line numbers moved while I read: rdb.q's .u.rep is now near line 531, not the spec's 505. That shows the spec's "no diff in rdb.q:142-499" guard and its line anchors go stale and must be expressed by symbol name. The findings below are code-grounded unless marked "to verify".

Design notes:
- The spec's overall shape is sound: policy stays in rdb.q and rdb-query.q, transport comes first, and the WDB moves last.
- It still has real holes in four areas. The replay path has unbound data. The helper's upd and .u.end re-assertion can recurse. The end-of-day and reconnect interleavings are unspecified. Several equivalence claims rest on tests that cannot detect a difference.

Tests run: none. The spec's baseline numbers (unit 3105 assertions, unittest 81) are unverified by me. The spec itself says the 3 unit failures are unconfirmed path-length artefacts.

Unverified:
- rdb-query.q cut and mark semantics against G7 (I only read the shed and drop code).
- Whether the TP's .z.pc removes a registration whose handle the RDB closed after a refused handshake (query-scaling tp-ext.q not read).
- Whether anything outside rdb.q wraps .u.end or upd. My grep found only tp-ext.q:208, which wraps the TP's own .u.end, and test-only `upd::` assignments in separate processes.

Follow-ups: the findings in the structured list. Fold the S1 and S2 items into the spec before Phase 1 starts. Rewrite the Phase 2 gate to include the missing tests. Rewrite the line-number anchors as symbol anchors.

## Findings (data)
[
 {
  "id": "C1",
  "severity": "S1",
  "file": "spec section 4 (.rdb.i.replay)",
  "detail": "`.u.rep[schemas;(i;L)]` uses `schemas` that nothing binds. The helper calls replayFn[i;L] only, and the raw handshake result (r 0 = .u.sub schemas) reaches onHandshake, not the replayFn. Change: say how the schemas travel, for example onHandshake stores `.rdb.i.pendingSchemas::r 0` and `.rdb.i.replay` reads and clears it. Then add a unit case that a replay without a prior handshake fails loudly instead of replaying against stale schemas."
 },
 {
  "id": "C2",
  "severity": "S1",
  "file": "core/utils/sub.q installUpd/installEnd vs spec section 3",
  "detail": "Recursion and lost-hook risk. installUpd and installEnd re-run at every connect and treat any `cur` that is not the router as the process's own function, storing it in prevUpd/prevEnd. If an extension wraps the router (calls `upd` or `.u.end` as captured from the router), the next reconnect sets prevUpd to the wrapper, and wrapper -> router -> prevUpd -> wrapper recurses forever. The RDB loads extensions (-ext, rdb-query.q) after rdb.q, and rdb.q's header says an extension may wrap .u.rep. Change: in Phase 1 add a guard (a re-entrancy flag, or compare against a captured wrapped-original) and a unit test that wraps the router, reconnects and asserts no recursion. Also forbid in the spec any extension wrapping root `upd` or `.u.end` after the migration."
 },
 {
  "id": "C3",
  "severity": "S1",
  "file": "spec section 5 item 3 / G7 vs sub.q deliver",
  "detail": "The helper's replay delivery is not count-equivalent to .u.rep. In deliver, when replaying, it drops uncovered tables, converts shapes through asTable, filters rows by sym, and returns early on 0 rows. The spec only addresses the uncovered-table case. Live messages are not filtered or reshaped (live rows skip asTable), so the handler sees a different shape in replay than live. Today .u.rep passes raw messages to upd. Change: for the RDB subscription (tables ` and no sym filter) require that replay deliver the raw (t;x) to the handler with no reshaping and no empty-row skip, or prove .rdb.upd is shape-insensitive. Specify that G7 counts messages in the router before any early return, and that the count persists across chunked -11! calls for the WDB. Add a test with an empty-row message and a list-of-columns message in the log."
 },
 {
  "id": "C4",
  "severity": "S2",
  "file": "spec G3, sections 5 item 3 and 9",
  "detail": "Status and log severity change. The spec maps replay failure to (`failed;...), but replayDone logs `.log.error`, and sub_replay_ok drops to 0, where today it is a warn ('tplog replay skipped'). That is a behaviour and alerting change not listed under deviations. The 'skipped' status (log missing) and 'failed' differ in sub_replay_ok semantics: replayOk-false-on-no-log is 'complete:0b' territory (owner D5). Change: list it as a deviation and keep the exact warn text 'tplog replay skipped' somewhere greppable. Check that nothing greps the old line (e2e tests may match the text; to verify)."
 },
 {
  "id": "C5",
  "severity": "S2",
  "file": "spec G2 (refusal) vs TP registration",
  "detail": "A handshake that signals after .u.regRDB and .u.sub have run on the TP leaves the RDB registered and subscribed. The helper then closes the handle client-side and retries every cadence tick. If the TP elects the leader at that point, or counts RDBs for fenced end of day (.u.endAs fan-out, RDB_CONNECTIONS), a ghost leader or double registration is possible until the TP's .z.pc runs. Change: specify the TP-side cleanup on close, and make onHandshake failures that happen after registration unregister (or rely on the .z.pc, with a test in query-scaling that a refused-then-retried RDB does not leave two entries). Also state the order: .sub.drop closes, then onDisconnect runs and clears TP_H."
 },
 {
  "id": "C6",
  "severity": "S2",
  "file": "core/utils/sub.q endRouter vs rdb.q .u.end/.u.endAs",
  "detail": "End-of-day routing differs. endRouter traps the process's own .u.end with @[...] and only logs on error, so a failing .rdb.i.endOfDay no longer signals back to the TP (today the error propagates to the sender). It also matches by handle (.sub.i.from[] w=handle) and only chains .u.end, not .u.endAs, so the fenced path is unrouted (fine) but the two entries can run in different contexts. Also the hold (.rdb.held) and eodPast logic use TP_H/tpSend; if .u.end arrives on a handle that the mirror already cleared (disconnect racing the end-of-day message), the ack is dropped. Change: add to section 5 that end-of-day failures still propagate (or are explicitly logged at error with an ack of failure), and add a unit/e2e test: .u.end arrives, then the TP drops before the ack, then reconnect resends the pending ack (rdb.i.resendAck ordering after onConnect)."
 },
 {
  "id": "C7",
  "severity": "S2",
  "file": "spec section 5 item 2 and G2 ordering",
  "detail": "Order of effects. Today applyHandshake sets MAIN_FLAG, tpDate, caps, tpInfo, migrate before .u.rep and the handle is stored in TP_H before the handshake call. In the helper, state goes live and handle is set before replay, and onConnect runs after replay. A live upd cannot interleave (single thread), but a message arriving after the sync reply and before onHandshake is impossible only because the sync call returns first. The spec must state that no async TP message (upd, cut, shed, .u.endAs) can be processed between the handshake reply and onConnect, which relies on there being no .z.ps yield. Add: rdb-query cut/shed messages that arrive during replay go through .z.ps only after it finishes; assert this with a test. Also .rdb.tpDate is set in onHandshake while tpInfo's S2-1 shape may differ; pin it by test."
 },
 {
  "id": "C8",
  "severity": "S2",
  "file": "spec G4 and .rdb.connectTP / TP_H users",
  "detail": "G4 makes .sub.reconnect a no-op when live. Today connectTP on a live RDB re-handshakes, which core and query-scaling e2e may rely on to force a resync after a TP restart that the RDB did not notice (hung handle, no .z.pc). Also e2e uses `TP_H \"::\"` as a sync barrier, so the mirror must be exactly the helper handle at all times, including during replay (today set before replay). Change: set the TP_H mirror in onHandshake before replay as the spec says, and add a forced-resync operator path (`.sub.drop` then reconnect) rather than silent no-op. Name that in the spec."
 },
 {
  "id": "C9",
  "severity": "S2",
  "file": "spec section 9 test plan",
  "detail": "Tests cannot prove equivalence. rdb-connect-test.q drives the helper's seams (.sub.i.open/send/from/close), so it stubs exactly the parts being changed, and wdb-rdb-query-test.q and rdb-eod-test.q:190 grep a source line (r:h (.rdb.i.handshake ...) which is re-pointed rather than behaviour-tested. Nothing compares wire traffic old vs new. Change: add a golden-trace test: run the old connect code (from git HEAD, in a private copy) and the new one against a fake TP that records every message in order; assert identical bytes and order for the sync handshake, rdbReady, rdbHdbs, eodAck. Replace the source-grep assertion with a behavioural one."
 },
 {
  "id": "C10",
  "severity": "S2",
  "file": "spec G8 hot path",
  "detail": "The 10% budget is a number without a method. router -> targets (registry lookup, .sub.i.from[], names where w=handle, covers each) -> deliver (two amends msgs and lastMsg, .z.p call per message) is per-message work that today is zero for the RDB. At batched rates the per-message cost is dominated by the amends on a keyed dictionary table. Change: define the benchmark (message size, rate, table count, with and without -noPersist), run it in Phase 0 on the pre-migration RDB, and add a fast path in Phase 1 (cache the single-subscription case, skip lastMsg stamping, or batch counters) before any RDB moves. Make the gate fail the phase, not just record."
 },
 {
  "id": "C11",
  "severity": "S2",
  "file": "spec sections 7 and 8 (ownership and rollback)",
  "detail": "Ownership gaps. (1) rdb.q is owned by agent B, but S2-3/S2-5 fix agents edit it now; Phase 2 starts after hand-back but the spec's guard 'no diff in rdb.q:142-499' is by line number and already stale (.u.rep moved from 505 to ~531). Use symbol anchors and a diff check that the named functions are byte-identical. (2) Nobody owns query-scaling tp-ext.q/intraday tp-ext.q checks ('zero diff') besides a promise; add a git diff --stat gate. (3) Helm/observability.yaml (rdb_tp_connected) and components/*/tests that read TP_H are unowned. (4) Rollback R2 'revert rdb.q and three test files' is wrong if sub.q Phase 1 is not reverted too and the RDB then runs with an unused G-feature, which is fine, but R3 reverts rdb-query.q whose Phase 2 behaviour depends on the .u.rep wrapper surviving; state the dependency order. All rollbacks are 'revert' on an uncommitted tree, so the real rollback is the saved patch: record the sha256 per phase and verify it restores byte-identical files."
 },
 {
  "id": "C12",
  "severity": "S2",
  "file": "spec section 5 deviations (start-up retries)",
  "detail": "Start-up behaviour change is larger than 'sleeps about 51 s instead of 102 s'. The helper's connect loop reuses the same open code but its failure path with required=0 logs and arms the fast cadence; rdb.q's fallback runs schemas from -schemaDir only after connect fails. If the helper returns 0b earlier, an RDB in a compose start-order race (TP not yet up) falls back to schema-only mode half as long, and then relies on the timer to subscribe later with an empty reset. Test the cold start order TP-after-RDB by 60 s in the oracle/e2e; make maxRetries and delays configurable to reproduce 102 s (set maxRetries so the sum matches) instead of accepting the shorter window."
 },
 {
  "id": "C13",
  "severity": "S3",
  "file": "spec G5/G6 and cadence",
  "detail": "Two cadence owners. rdb.q keeps tpFastOn/Off plugged into .sub.fastOn/.fastOff, but .sub.i.cadence and the subReconnect timer also call fastOff when nothing is down, while rdb.q line ~670 arms fast on start-up when TP_H is null. Pin with test: with the TP down, the 60 s housekeeping period is lowered once, restored once, and `.rdb.tpFastReconnect[]` agrees (tests/unit/tp-reconnect-test.q lines 15-39 stub the old functions and will pass vacuously). Also confirm the timer entry rdbReconnectTP is removed from .timer.funcs by name (operators or tests may reference it)."
 },
 {
  "id": "C14",
  "severity": "S3",
  "file": "spec section 3 G6 .sub.send",
  "detail": ".rdb.i.tpSend today returns 0b when TP_H is null and 1b after neg[TP_H] msg; neg[TP_H][] flush. .sub.send must keep the same return and must not signal on a closed handle (neg[h] on a dead handle signals 'hop/'domain). Also the helper's handle can differ from TP_H during the window after .sub.drop; use only one source of truth, and add the unit case 'send after the TP closes the handle mid-call'."
 },
 {
  "id": "C15",
  "severity": "S3",
  "file": "spec section 6 / S2-1 dependency",
  "detail": "Phase 4 (WDB) depends on S2-1's final connect sequence, but the spec says both proposed fixes 'fit the handshake contract' without a test. Defer the WDB design (handshake, chunked replay with retained position, .wdb.reconnectMs) to a separate spec after S2-1 is verified, and do not freeze G5/G7 shapes in Phase 1 for it. Otherwise sub.q gets a second change after it is declared frozen."
 },
 {
  "id": "C16",
  "severity": "S3",
  "file": "spec section 5 item 7 and risks",
  "detail": "Baselines are not reproducible: the spec's own unit run shows 3 failures it attributes to path length without confirming, and a count (3105, 7 skipped) differing from the round-2 review (3108, 4 skipped). 'Suite counts do not drop' cannot be a gate until a clean baseline is recorded. Change Phase 0 to run from a short private path and record the exact per-suite counts in the report; compare per suite."
 },
 {
  "id": "C17",
  "severity": "S3",
  "file": "spec section 5 'Log text' deviation",
  "detail": "The claim that no script or test matches the old RDB log lines was made by grep over .q/.py/.sh only. Include helm/observability.yaml, dashboards, docs and runbooks (log-based alerts on 'Lost connection to TP' or 'Connected to TP' are common). Also e2e greps process logs (query-scaling e2e:212 greps 'Running .u.end for ... as leader'), so check every grep -h in tests, not only q files."
 }
]