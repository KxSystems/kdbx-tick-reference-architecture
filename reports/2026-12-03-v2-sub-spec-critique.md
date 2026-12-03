Hand-back (spec critique, read-only)

Files changed: none. I wrote no file and started no process.

Verdict: the split in section 2 (helper gets mechanisms, policy stays in rdb.q, rdb-query.q and wdb.q) holds against the code. The Phase 2 and 3 design needs fixes before it is frozen for parallel agents, mainly around ordering at install time, the replay path and the equivalence proof. Phase 4 (the WDB) is under-specified and I would not freeze it. Findings are listed in the findings array.

What I checked against the working tree (HEAD 8621ca8, uncommitted):
- core/utils/sub.q:
  - `.sub.i.connect`
  - `.sub.i.handshake`
  - `.sub.i.deliver`
  - `.sub.i.router`
  - `.sub.i.installUpd` and `.sub.i.installEnd`
  - the `.hooks.pc[`sub]` hook
  - the `subReconnect` timer
- core/src/rdb.q:
  - the handshake, `.rdb.i.onHandshake`, `.rdb.connectTP` and `.rdb.connectTPWithRetry`
  - the cadence functions and `.hooks.pc[`rdbTp]`
  - `.u.rep`, `.u.end` and `.u.endAs`
- components/intraday-writedown/src/rdb-query.q: the `.u.rep` wrapper and the counting upd.
- components/intraday-writedown/src/wdb.q: connect, `.wdb.i.replay`, `.wdb.i.onDisconnect` and `.wdb.i.tick`.
- Whether any script, test or alert matches the old RDB log lines.

Confirmed spec claims:
- No test or script matches the RDB's old connect and disconnect lines. The only hits are in `fh.q`, `tick/` and `tick-x/`.
- `.sub.i.handshake` does discard the `.u.sub` schemas.
- The helper does not chain `.u.endAs`.
- `.sub.i.deliver` returns early for an uncovered table, so G7 has to count in the router.

Tests run: none. I reran nothing and rely on the spec's own figures (3105 assertions, 3095 passed, 3 failed, 7 skipped; 81 unittest OK with 1 skipped). Those failures are unconfirmed path-length artefacts, and the baseline differs from the round-2 review (3108, 4 skipped).

Unverified:
- Whether any other extension, now or in future, wraps `upd` or `.u.end` on an RDB after `.sub.add`. I found none in this tree, but F1 shows the failure mode if one does.
- The G8 cost figure.
- The WDB kill matrix. No such matrix exists in the tree today, so F9 cannot be checked against it.

Follow-ups for the delegating session:
- Fold F1 to F6 into the spec, and send the WDB phase back for a design pass (F8).
- Update AGENT.md rule 8 and CONTRIBUTING.md lines 229-232 in Phase 5, as the spec says.

## Findings (data)
[
 {
  "id": "F1",
  "severity": "S2",
  "file": "spec section 4 / core/utils/sub.q:248-258",
  "detail": "Install-order hazard. The contract puts `.sub.add[...;connect 0b]` before `.ra.extend[]`, but `.sub.add` calls installUpd and installEnd at once. The helper treats whatever sits in root `upd` or `.u.end` at the next connect as 'the process's own' and stores it in prevUpd or prevEnd. An extension loaded by `.ra.extend[]` that wraps `upd` or `.u.end` by capturing the current value, as rdb-query.q's `.u.rep` wrapper does with `.rdb.q.repCore`, captures the router. At connect, installUpd or installEnd sees a foreign value, sets prev to that wrapper, and the wrapper calls the router, which calls the wrapper: infinite recursion. Change: put `.sub.add` and `.sub.connect` after `.ra.extend[]`, where rdb.q:659 connects today, or make installUpd and installEnd detect 'cur wraps router' by a marker. Add a unit case: an extension wraps `upd` after `.sub.add`."
 },
 {
  "id": "F2",
  "severity": "S2",
  "file": "spec section 3 G7, section 5 / rdb-query.q:179-215",
  "detail": "Replay delivery shape changes in Phase 2. Today `.u.rep` calls `-11!` into root `upd`, and rdb-query's counting wrapper swaps `upd` with `set`. While the helper owns replay, `-11!` goes through `.sub.i.deliver`: `asTable` reshapes raw column lists into tables, empty-row messages are dropped, the syms filter is applied, and msgs and replayed counters tick. Under rdb-query's swap, `upd` is replaced by the counting upd, which calls `.rdb.q.i.upd`, captured as the router, so delivery gets the helper's reshaping even though the wrapper never sees it. `.rdb.upd` then sees different argument shapes than today's `t insert rawlist`. That is not 'bit-identical' and nothing in section 5 or 9 pins it. Change: state that replay goes through the helper reshape in Phase 2, or give `.rdb.i.replay` a `raw` mode that bypasses asTable and the empty-row skip. Add a test feeding atoms, column lists and tables through replay and comparing the resulting tables to the HEAD implementation."
 },
 {
  "id": "F3",
  "severity": "S2",
  "file": "spec section 3 G2 / core/utils/sub.q:259-284",
  "detail": "Refused-handshake retry storm and election side effects. A failed or refused handshake leaves state refused or failed with armed=1b, so `.sub.i.down` retries every TP_RECONNECT_MS forever. Each retry re-runs `.u.regRDB` on the TP, which registers the RDB and can affect election and `RDB_CONNECTIONS`, and `.u.sub` may have partly succeeded. Today a failed handshake is never retried (a deliberate deviation, but a larger one than stated). Change: define a backoff cap and a log-once rule for repeated refusals; say whether `.u.regRDB` is idempotent on the TP for a stale handle (`.hooks.pc[`uSubscribers]` marks alive 0b, so check a re-register of the same procName); add a test with a TP stub that fails .u.sub on the first N attempts."
 },
 {
  "id": "F4",
  "severity": "S2",
  "file": "spec section 2 / core/src/rdb.q:566-582, 639-642",
  "detail": "Hook ordering and TP_H staleness. Removing `.hooks.pc[`rdbTp]` moves the TP_H clear into the `sub` hook's onDisconnect. Hooks run in dictionary order, so any other pc hook (`uWdb`, query-scaling `rdbFailover`, component hooks) that reads TP_H sees the old value, and `.rdb.i.tpSend` between the helper's state change and the mirror write would use a dead handle. In `.rdb.i.onHandshake`, `.rdb.i.tpSend` is also used before the helper has stored the handle if the mirror is set only in onHandshake. Change: set TP_H from the helper's `onHandshake` at the first line, as the spec says, and also make `.rdb.i.tpSend` use `.sub.h`tp` as source of truth with TP_H only a mirror. Add a test that disconnects and calls tpSend in the same pc cycle."
 },
 {
  "id": "F5",
  "severity": "S2",
  "file": "spec section 9 / tests/unit/rdb-eod-test.q:181-190",
  "detail": "Equivalence is not provable by the planned tests. (a) 'Wire bit-identical' is tested only through stubs of `.sub.i.open/send`, which cannot show the order of messages the TP actually sees (regRDB, sub, rdbReady, rdbHdbs, eodAck). Change: add a recording fake-TP test that captures the byte-level or value-level message sequence from HEAD `.rdb.connectTP` and from the new path, and compare. (b) Re-pointing rdb-eod-test.q:190, which greps a source line, to a new grep is not a test of behaviour; replace it with a behavioural assertion on the handshake message. (c) The baseline '3105 assertions, 3 failed, 7 skipped' includes 3 failures dismissed as path artefacts, so 'counts do not drop' has no clean baseline; record the baseline from a short path on the exact patch hash before Phase 2."
 },
 {
  "id": "F6",
  "severity": "S2",
  "file": "spec section 8 / section 9",
  "detail": "Phase 0 and the rollback points assume an owner commit that does not exist, and the numbered rollback 'revert two files' needs git. The tree is uncommitted at core 1.5.0 and the standing rules forbid checkout, restore and stash. Change: state that rollback before the owner commits is 'apply the saved reverse patch for the phase files', require a saved per-phase patch plus sha256 and a clean-apply check, and gate Phase 1 on the owner commit of the WIP batch rather than on a 'fix round 2 lands' statement."
 },
 {
  "id": "F7",
  "severity": "S2",
  "file": "spec section 3 G4/G6 / core/utils/sub.q:262-284",
  "detail": "End-of-day and reconnect race not addressed. A TP restart that crosses midnight reconnects while `.rdb.held` holds the previous day. The helper resets tables at every connect and `.u.rep` reassigns schemas, while held days survive, which is today's behaviour. But `.sub.i.endRouter` traps the process's own `.u.end` with `@[...]` and only logs, where today an error in `.u.end` signals back to the TP. For a fencing TP that sends `.u.endAs`, which is not chained at all, nothing changes; for a plain TP, a failed save in `.u.end` is now swallowed into a log line and the TP sees no error. Also `.u.end` arriving during replay on the same handle is impossible (single thread) but `.u.end` arriving between `state live` being set and `onHandshake` finishing is impossible only if all of connect is synchronous. Change: state both in section 5 and add a test: a failing `.u.end` and a reconnect with a held day across a date change (tpDate advance) must give the same `.rdb.held`, `.rdb.tpDate` and ack as HEAD."
 },
 {
  "id": "F8",
  "severity": "S2",
  "file": "spec section 4 WDB / components/intraday-writedown/src/wdb.q:665-740, 868-890, 975",
  "detail": "The WDB mapping 'handshake holds the .u.wdb.reg conversation' does not fit. `.wdb.connect` is multi-step and returns distinct outcomes (`unreachable, `noext, `refused, `ahead, `failed, `ok): disk sweep, connect, claim, fence, migrate, recovery of every unclosed past day (long, with beats), registration, chunked replay with a root `upd::` swap, loadThen. The helper's handshake is one function with a signal-or-result contract, and recovery must run after the claim and before registration, possibly for minutes while the helper state is already live. The WDB also drives marks, beats and idb timers from its own 1000 ms tick, which also calls `.wdb.connect` itself, so a second timer (`subReconnect`) and `.wdb.i.tick` would both reconnect. Its replay swaps root `upd` with `upd::`, which removes the router while it runs. Change: either drop Phase 4 from this spec (keep the WDB on its own connect) or specify the outcome mapping, one reconnect driver (tick calls `.sub.reconnect`), the interaction with `.sub.i.replaying`, and what the helper reports in status for each outcome."
 },
 {
  "id": "F9",
  "severity": "S3",
  "file": "spec section 2 / rdb.q line references",
  "detail": "Line references are stale. The spec cites rdb.q:529-533, 540-556, 562-616 for the handshake, onHandshake and connect code; in the current tree these are at 555-559, 566-582 and 584-642. Fix agents will keep moving them. Change: cite by symbol name (`.rdb.i.handshake`, `.rdb.i.onHandshake`, `.rdb.connectTP`), and replace 'no diff allowed in rdb.q:142-499' with 'no diff outside the named symbols', checked by a diff-of-diff script."
 },
 {
  "id": "F10",
  "severity": "S3",
  "file": "spec section 5 item 5 / alerts",
  "detail": "The log-line grep covered .q, .py and .sh only. It did not cover helm and observability YAML, Loki or alert rules, or docs. Change: grep yaml, md and json for 'Lost connection to TP', 'Connected to TP', and the retry text before declaring the log change safe, and keep `rdb_tp_connected` plus the existing text of the 'Lost connection' line if any alert matches. I found no hit outside fh/tick/tick-x in .q, but yaml was not in the spec's scope."
 },
 {
  "id": "F11",
  "severity": "S3",
  "file": "spec section 3 G8 / sub.q:135-167",
  "detail": "The hot path adds per-message work beyond the router: `.z.p`, two nested dictionary amends (`msgs`, `lastMsg`), a trapping lambda per message and the handle comparison via `.sub.i.from[]`. A 10% budget measured against a direct `upd` that already formats a `.log.debug` string per message may be too loose to catch a real regression, and the test should vary batch size. Change: define the benchmark: N messages of 1 row and of 1000 rows, the ratio per size, run on both hosts, and fail the gate at 10% on the 1-row case."
 },
 {
  "id": "F12",
  "severity": "S3",
  "file": "spec section 5 deviations",
  "detail": "Start-up retry deviation understated. The helper sleeps about 51 s over 10 attempts before the schema fallback where rdb.q sleeps about 102 s, and the `.sub.connect` loop uses 2^(i-1) rather than 2^i. A start-up race with a TP that takes 60 to 90 s to come up (cold start of the intraday stack, which the compose and hooks scripts allow) would now start schema-fallback mode, which holds an empty RDB with `g#` and no replay until the timer reconnects. Change: set maxRetries to reproduce the old delay budget, or document that the reconnect timer covers it and add a test for a TP that comes up late."
 },
 {
  "id": "F13",
  "severity": "S3",
  "file": "spec section 7 ownership",
  "detail": "Ownership gaps. `tests/unit/wdb-rdb-query-test.q` is owned by B only in Phase 3, but Phase 2 changes root `upd` to the router and renames the handler, and that test loads `upd` from rdb.q at line 36, so it breaks in Phase 2. Components' e2e tests and launch hooks that define `upd` on an RDB (composition-test.q:68 and intraday e2e:69 set `upd::` on a stack process) need an owner. Change: assign the wdb-rdb-query-test.q re-point to Phase 2 and have the regression agent own e2e re-runs; list the e2e scripts that set `upd` as read-only checks."
 },
 {
  "id": "F14",
  "severity": "S3",
  "file": "spec section 3 G3 / sub.q:249",
  "detail": "`replayDone` for `custom` maps any non-signal to `done`, and G3 relies on the return value of `.rdb.i.replay`. A custom replayFn that returns a bare symbol by accident (for example a wrapper that returns `` `done `` or `1b`) silently reads as done or failed. Change: define the replayFn return contract strictly (only `` `done ``, `(`failed;txt)`, `(`skipped;txt)`, anything else is logged and treated as done) and test it, including the rdb-query wrapper, which today returns the result of `.log.info`."
 }
]