Hand-back (spec critique, read-only)

Files changed: none. I wrote no file and started no process.

Method: I read these in the working tree and compared them with the spec's claims. Line numbers are approximate because fix agents are still editing.
- `core/utils/sub.q`
- `core/src/rdb.q`: the connect and handshake section, the start-up block, and `.u.rep`
- `components/intraday-writedown/src/rdb-query.q`: the `.u.rep` wrapper and the counting `upd`
- repo-wide greps for `TP_H`, `.rdb.connectTP`, `rdbReconnectTP` and `rdbTp`

The spec is mostly sound. Putting policy in `rdb.q` and mechanism in `sub.q`, and the phase split, are right. The gaps below are in what the spec says stays "unchanged" or "bit-identical" but does not.

Design notes and deviations: none. This is a critique only.

Tests run: none. I did not run the unit suite, the e2e suites or the Linux host. Every finding below comes from reading the code. No finding was reproduced.

Unverified:
- Finding S1-1 depends on what `.rdb.replayOk` holds at the moment a wrapper signal escapes. I read the code path but did not run it.
- Finding S1-2 needs a run to confirm.
- G8 (the 10% hot-path budget) is still not measured.
- I did not review the WDB side in depth (see S3-3).

Follow-ups: the owner questions in the spec, plus the findings listed in the structured output.

## Findings (data)
[
 {
  "id": "S1-1",
  "severity": "S1",
  "file": "core/src/rdb.q, core/utils/sub.q",
  "detail": "Readiness can be announced after a failed replay. Spec section 4 gates `.u.rdbReady` on `.rdb.replayOk`. That flag is set to 1b at the start of `.u.rep` (rdb.q:~506). The rdb-query wrapper (`.u.rep` in rdb-query.q:~192) can signal before or after `repCore` runs, for example from `.rdb.q.info[]`, or from `'r` after the replay. Today a signal aborts `.rdb.i.onHandshake`, so no readiness is announced. With the helper, `.sub.i.replay` traps the signal and marks the replay `failed`. The `onConnect` callback (`.rdb.i.afterReplay`) then runs anyway. It sees `.rdb.replayOk` left over from the previous connection, which is 1b on any reconnect. A RDB with a half-replayed day would announce itself ready and could be elected to save a partial day. Change to the spec: (a) `.rdb.i.applyHandshake` sets `.rdb.replayOk:0b` before the replay; (b) `afterReplay` gates on `.sub.subs[`tp;`replayStatus]` being `done` AND `.rdb.replayOk`, not on `replayOk` alone; (c) add a `rdb-connect-test.q` case where the wrapper signals on a reconnect after a successful first connect."
 },
 {
  "id": "S1-2",
  "severity": "S1",
  "file": "core/utils/sub.q:.sub.i.deliver, core/src/rdb.q:upd",
  "detail": "The replay path does not hand `.rdb.upd` the same input as today, and the spec's equivalence claim in section 5.3 does not hold. During a replay `.sub.i.deliver` reshapes rows with `asTable`, filters them by `sym in f`, drops messages with zero rows, increments `msgs`, and traps handler errors. Today `-11!` calls the root `upd` directly. The reshape and filter are likely harmless for an insert. But `.sub.i.rows x` of 0 now drops a message that the old path inserted as a no-op. `.sub.i.covers` is checked per message on the replay path. Per-message cost goes up on the largest replay in the system. Change to the spec: add a Phase 2 test that replays the same fixture log through the old `upd` and through `.sub.i.router` and compares the resulting tables and `.u.i` counts. The existing `rdb-eod-test` and `wdb-rdb-query-test` stub `upd` and cannot prove this. Also state in section 5 that Phase 2 accepts the shape change."
 },
 {
  "id": "S2-1",
  "severity": "S2",
  "file": "components/intraday-writedown/src/rdb-query.q:~176-215",
  "detail": "The Phase 2 claim that the wrapper stays unchanged ignores that the wrapper swaps the root `upd` itself. It saves `upd` as `.rdb.q.i.upd`, runs `upd set .rdb.q.i.count`, then restores it. With the helper, root `upd` is `.sub.i.router`. During the replay the router is displaced by the counter, and `.rdb.q.i.upd` then calls the router, which relies on `.sub.i.replaying`. This works only by accident. Any re-assert of `installUpd` during the replay (for example from `.sub.add` or `.sub.connect` called by an extension) logs the warning 'process defined its own root upd' and sets `prevUpd` to the counter. That leaves the counter as the 'unclaimed' sink permanently. Change to the spec: require the wrapper to restore the pre-replay `upd` in the error path (`if[not r~1b; 'r]` already runs after the restore, which is fine), and add an explicit test that root `upd` is `.sub.i.router` after a replay, after a failed replay, and after a second replay. Phase 3 should not wait for this."
 },
 {
  "id": "S2-2",
  "severity": "S2",
  "file": "core/utils/sub.q:.sub.i.connect, spec G1/G2",
  "detail": "The ordering of effects on connect (spec section 5.2) cannot hold with the helper's `connect`. The helper records `state` `live`, `tplog` and `tpDate` and installs `upd` and `.u.end` before it calls `onHandshake`/replay, and sets `handle` from a raw handshake. If `onHandshake` signals (G2 'refused'), the spec closes the handle, but `msgs`, `connectedAt` and the `reconnects` counter were already set. Worse, between `.sub.i.set` live and the TP_H mirror, `.rdb.i.tpSend` returns 0b because TP_H is still null. Anything that runs in that window and sends to the TP (a pending `.u.eodAck` from the timer) is lost silently. Change to the spec: state that `onHandshake` runs before the record goes `live`, or that `TP_H` is set first. Specify which fields a refused handshake leaves behind and test them."
 },
 {
  "id": "S2-3",
  "severity": "S2",
  "file": "core/src/rdb.q:~562-616 versus spec section 4",
  "detail": "A failed handshake is listed as a deliberate deviation, 'closed and retried'. It is also a behaviour change at the worst place. Today a handshake failure after a successful `hopen` leaves the process running with `TP_H` set and no retry, which is a stuck RDB. With the helper it retries every `TP_RECONNECT_MS`. `.u.regRDB` runs on the TP before any later failure, so every retry registers the same RDB again. The query-scaling TP registry supersedes a stale row of the same name, so a retry loop is probably fine. A refused handshake that fails persistently also keeps the process in fast-timer mode forever. Change to the spec: add a retry limit or a back-off (use G5 `retryMs` with growth) for refused handshakes, and a test that a TP which always errors does not make the RDB loop at 250 ms."
 },
 {
  "id": "S2-4",
  "severity": "S2",
  "file": "spec section 5.6 and 8",
  "detail": "The end-of-day versus reconnect race is not specified. The spec only guarantees that a mid-day reconnect leaves `.rdb.held` alone. Missing cases: (1) the TP sends `.u.endAs` and the RDB connection drops before `.rdb.i.ack` is delivered: `.rdb.i.resendAck` on the next connect covers this only if `onConnect` runs after the handshake, which is the Phase 2 order, but the spec has no test; (2) a reconnect that lands after the TP rolled its log: the replay runs `reset` (no-op), then `.u.rep` assigns empty schemas over the live day tables while a held day is still waiting for confirmation, so the test must prove the held day, `.rdb.tpDate`, and the `eodPast` flags survive; (3) the TP sends `.u.end` while `.sub.i.replaying` is set (end-of-day during a long replay on an SP-less connect): `endRouter` and `.rdb.i.endOfDay` would run in the middle of `-11!`. Change to the spec: add these three scenarios to the rdb-connect test and to the live kill matrix (RDB killed during EOD, TP restarted between `.u.endAs` and the ack)."
 },
 {
  "id": "S2-5",
  "severity": "S2",
  "file": "core/src/rdb.q:~655-670 (start-up block)",
  "detail": "The start-up sequence in the spec's interface snippet drops three things that the old block does: (1) `.ra.extend[]` currently runs before the first connect, so extensions such as `rdb-query.q` have wrapped `.u.rep` before the first replay. The spec's `.sub.add ... connect 0b` then `.ra.extend[]` is only right if `.sub.connect` follows; the snippet shows `if[not .sub.connect`tp; ...]` after `.ra.extend[]`, but the `.sub.add` line in it has `connect` 0b, so say so. (2) `.sub.fastOn` is a no-op when `system\"t\"` is 0 at that time, so the explicit `if[null TP_H; .rdb.i.tpFastOn[]]` after `system\"t 60000\"` must stay (the spec does not list it under 'stays'). (3) The sleep difference (51 s versus 102 s) interacts with k8s liveness probes; check the helm values before calling it a harmless deviation."
 },
 {
  "id": "S2-6",
  "severity": "S2",
  "file": "spec section 5.5 and 7; tests/system-test.q:56-62, core/tests/e2e-test.q:217, CONTRIBUTING.md:229-232, IMPLEMENTATION.md:77",
  "detail": "Existing callers of `.rdb.connectTP[]` expect it to dial and subscribe. `tests/system-test.q:56` calls it on a leader and on a second RDB, and the e2e waits on `TP_H` on every process. Making it a no-op on a live handle (G4) is safe only if the helper has already cleared the handle. The pc hook is async: right after a TP restart `.rdb.connectTP[]` may be called while the dead handle is still recorded as live, and it would return 1b with a dead handle. Also `IMPLEMENTATION.md:77` and the `.rdb.hooks.afterReplay` docs describe it as running 'at the end of `.rdb.connectTP`'. Change to the spec: have `.rdb.connectTP[]` check the handle with a cheap probe (or call `.sub.drop` first when `TP_H` is non-null but dead), and add the documents above to the Phase 5 list."
 },
 {
  "id": "S2-7",
  "severity": "S2",
  "file": "spec section 7 (ownership) and 8",
  "detail": "Ownership gaps. (1) Agent A owns `sub.q` and Agent B owns `rdb.q`, but the three-way contract (handshake result shape, `onHandshake` return keys, `replayFn` outcome) is 'frozen' only in prose; a mismatch shows up late. Add a contract test file owned by A that B's code must pass, run at both gates. (2) `core/utils/main.q` loads `sub.q` in every process, so Phase 1 touches every component's load path; no agent owns the e2e of the other components (doc-ingest, gpu, mcp) and the regression agent owns no files. (3) `.rdb.i.tpSend` body and the two unit suites that stub it belong to B, but `tests/unit/rdb-eod-test.q` is also touched by the fix agents for S2-3/S2-5 now: Phase 2 must wait for those hand-backs (the spec says so for rdb.q only; say it for the test file as well). (4) `tests/system-test.q` and `tests/unit/README.md` have no owner."
 },
 {
  "id": "S2-8",
  "severity": "S2",
  "file": "spec section 8 (rollback) and 9",
  "detail": "Rollback is weaker than stated. R2 says 'revert rdb.q and three test files', but Phase 2 also relies on Phase 1 `sub.q` changes (G1-G8). Reverting only `rdb.q` leaves the new `sub.q` in every process, which is fine in itself, but there is no gate showing that the old `rdb.q` runs unchanged against the new `sub.q` (the router is installed in the RTE and any process that adds a subscription; the RDB did not install it before). Also a TP-side stack mixing a Phase 2 RDB with an old RDB (rolling upgrade of query-scaling RDBs) is never tested: leader and follower with different connect code. Change to the spec: add an R1-to-R0 gate (old `rdb.q` plus new `sub.q` green) and a mixed-version query-scaling e2e. State that an operator cannot roll back by env var."
 },
 {
  "id": "S3-1",
  "severity": "S3",
  "file": "spec section 5.7 and 9",
  "detail": "'Suite counts do not drop' is a poor equivalence proof. The unit suite stubs the seams (`.rdb.i.tpSend`, `.rdb.i.handshake`) and cannot detect the wire or ordering changes. The baseline is also unstable: the spec's own run has 3 failures from path length, and the round-2 review had 3108 assertions with 4 skipped against 3105 here. Record a baseline per suite file, not a total, and compare file by file. Add a wire-capture test: run the old and the new connect against a recording fake TP and diff the message sequence."
 },
 {
  "id": "S3-2",
  "severity": "S3",
  "file": "spec G8",
  "detail": "The 10% hot-path budget has no method. Specify the measurement (message size, batch versus single-row, rows per second, number of runs, which host) and note that with the router every message does `.sub.i.targets` (a dict lookup, a `.z.w` read, `names where`) and `.sub.subs[n;`msgs]+:1` plus `lastMsg:.z.p`. Consider a fast path in the router for exactly one subscription. Without it the budget will likely fail on a feed handler burst and the fallback is unplanned."
 },
 {
  "id": "S3-3",
  "severity": "S3",
  "file": "spec Phase 4 (WDB)",
  "detail": "The WDB phase relies on G5 and G6 but its handshake carries `.u.wdb.reg` with state that S2-1 is changing, so the 'frozen' `handshake {[name;send]}` contract cannot be fixed yet. `.sub.drop` must also keep the WDB's own `.hooks.pc[`wdbTp]` (wdb.q:1004) from double-running onDisconnect: the pc hook and the helper's `.hooks.pc[`sub]` both fire on a lost handle. Specify which one is removed. Also the `-noPersist` loss window (decision D3) needs a test with the helper's retry timing, not the WDB's."
 },
 {
  "id": "S3-4",
  "severity": "S3",
  "file": "spec section 5.5, observability",
  "detail": "`rdb_tp_connected` and `rdb_tp_fast_reconnect` read `TP_H` and `.rdb.tpFastReconnect[]`. After the move the helper also emits `sub_connected` and `sub_fast_reconnect` for the same fact, with different timing (the helper sets live before `TP_H`). Two metrics that can disagree for the length of a replay will confuse alert rules. Say which is authoritative, and check the helm dashboards and alerts for `sub_*` name clashes (the spec left this unverified)."
 },
 {
  "id": "S3-5",
  "severity": "S3",
  "file": "spec section 3 G7",
  "detail": "G7 (marks counted in the router) changes the helper's behaviour for every subscription with `from`/`marks` set. The router today returns early for uncovered tables (`.sub.i.deliver`, `covers`), so the count in the router must happen before `covers`, and also before `.sub.i.targets` returns an empty list when no subscription claims the table. Add a sub-test with a log in which the first, middle and last messages are for tables no subscription covers, and one where a mark falls on a message whose rows filter to zero."
 },
 {
  "id": "S3-6",
  "severity": "S3",
  "file": "spec section 5 deviations",
  "detail": "The log lines are said to be unmatched by 'any script or test', based on a grep of `.q`, `.py` and `.sh`. Also grep `.yaml`, `.md`, helm and dashboards, and any log-based alert, for 'Lost connection to TP', 'Connected to TP' and 'TP connect attempt'. My grep of the same patterns over `.q/.py/.sh/.yaml/.md` found only rdb.q itself, which supports the claim for the repo but not for deployed alert rules."
 },
 {
  "id": "S3-7",
  "severity": "S3",
  "file": "spec section 8 Phase 0",
  "detail": "Phase 0 requires Linux green, but Linux has never run this batch (the host was unreachable without VPN). The first Linux run will then also be the first run of a large uncommitted change. Add a Phase 0 gate that records the Linux unit and e2e counts on the committed baseline before Phase 1 starts, otherwise a Linux-only failure cannot be attributed."
 }
]