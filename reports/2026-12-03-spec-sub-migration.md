# Spec: RDB roles and the WDB subscription onto `core/utils/sub.q`

Read-only task: no repository file was changed. Line numbers are from the working tree at `git diff HEAD` sha256 `8c3b7ac0ba922b97…`. That is not the saved snapshot (`9bb90500…`), so fix agents have already moved the tree and line numbers will shift again.

## 1. Recommendation in short

- **The helper gains mechanisms; the policy stays where it is.** Election, hold, cut/shed and the end-of-day save remain in `rdb.q`, `rdb-query.q` and `wdb.q`. `sub.q` is loaded in every process (`core/utils/main.q:79`), so it must not carry RDB end-of-day rules.
- **All three RDB roles move together.** Leader, follower and query run the same connect code (`core/src/rdb.q:562-616`); the query role is `rdb.q` plus `rdb-query.q` through `-ext` (`components/intraday-writedown/scripts/hooks.sh:22-25,43`).
- **Transport first, replay second.** Phase 2 moves dial, handshake transport, disconnect, reconnect and status to the helper and keeps `.u.rep` as a custom replay. Phase 3 moves the replay itself and removes the `.u.rep` wrapper in `rdb-query.q`.
- **The WDB moves last and only its transport.** Its registration, recovery and chunked replay stay in `wdb.q`.
- **No TP-side file changes.** `core/src/u.q`, `core/src/tick.q` and both `tp-ext.q` files must show a zero diff from this work.

## 2. What moves, what stays

| Today | After | Where |
|---|---|---|
| `hopen`, `TP_H::h` (`rdb.q:563-565`) | helper dial; `TP_H` kept as a mirror, set in `onHandshake`, cleared in `onDisconnect` | `sub.q` + `rdb.q` |
| `.rdb.connectTPWithRetry` (`rdb.q:573-586`) | `.sub.connect[`tp]` | `sub.q` |
| `.timer.funcs[`rdbReconnectTP]` (`rdb.q:613`) | removed; `.timer.funcs[`subReconnect]` (`sub.q:414`) | `sub.q` |
| `.hooks.pc[`rdbTp]` (`rdb.q:616`) | removed; `.hooks.pc[`sub]` (`sub.q:400`) calls `onDisconnect` | `sub.q` |
| `.rdb.i.tpFastOn/Off`, `.rdb.tpFastReconnect` (`rdb.q:593-610`) | kept, plugged into `.sub.fastOn/.fastOff/.fastReconnect` as `rte.q:197-199` does | `rdb.q` |
| `.rdb.i.handshake` (`rdb.q:529-533`) | unchanged, sent through the helper's `handshake` option | `rdb.q` |
| `.rdb.i.onHandshake` (`rdb.q:540-556`) | split: lines 541-548 become `onHandshake`, lines 550-555 become `onConnect` | `rdb.q` |
| `.u.rep` (`rdb.q:505-511`) | Phase 2: unchanged, called as the custom `replayFn`. Phase 3: replaced by the helper's log replay | `rdb.q` |
| `.u.rep` wrapper (`rdb-query.q:139-165`) | Phase 2: unchanged. Phase 3: replaced by a replay plan (`from`, `marks`, `onMark`) | `rdb-query.q` |
| Root `upd` (`rdb.q:136-140`) | renamed `.rdb.upd`, given as `handler`; root `upd` becomes the helper's router | `rdb.q` |
| `.rdb.i.tpSend` (`rdb.q:295`) | name kept (two unit suites stub it); body calls `.sub.send` | `rdb.q` |
| `.rdb.connectTP[]` | kept as the operator entry, calls `.sub.reconnect[`tp]` | `rdb.q` |

Stays in `rdb.q` untouched (no diff allowed in `rdb.q:142-499` from this work): role and priority, the save, `.rdb.eod`, hold, ack, `.rdb.eodPast`, `.rdb.i.endOfDay`, `.u.end`, `.u.endAs`, `.u.eodConfirmed`, the start-up schema fallback (`rdb.q:633-639`), the `rdb` metrics collector, `.z.ps`.

Stays in `rdb-query.q`: `.rdb.cut`, `.rdb.shedTo`, the capped hold, the IDB calls, both hooks. Cut and shed messages arrive on the TP handle through `.z.ps`, so the helper is not involved outside replay.

## 3. What the helper must gain

Each capability the brief names, and the mechanism that serves it:

| Capability | Helper mechanism | Policy owner |
|---|---|---|
| Election | G1 custom handshake carries `.u.regRDB`; `onConnect` announces `.u.rdbReady` | `rdb.q`, query-scaling `tp-ext.q` |
| Hold | none needed; the helper chains `.u.end` (`sub.q:190-199`) and must not touch `.rdb.held` on reconnect | `rdb.q` |
| Handshake via `.u.subInfo` | G1: the raw result reaches `onHandshake` before the replay | `rdb.q` (`.rdb.tpInfo`) |
| Cut/shed | G7 replay marks | `rdb-query.q` |
| Replay by index | G7 `from` and `marks` | `rdb-query.q`, `wdb.q` |
| afterReplay hook | existing `onConnect` already runs after the replay (`sub.q:278-282`); `rdb.q` runs `.rdb.hooks.afterReplay` from it | `rdb.q` |

Additions, all optional keys of `.sub.add` or new functions, so the RTE and the fixture are unaffected:

- **G1 `handshake`**: `{[name;send] ...}`. `send` is the synchronous send on the new handle. The function drives the whole conversation and returns the raw result. It replaces `.sub.i.handshake` (`sub.q:259`), which discards the `.u.sub` schemas the RDB needs and cannot register.
- **G2 `onHandshake`**: `{[name;r] ...}`, run before reset and replay. It returns `` `i`L`d`t`` and optionally `` `from`marks``. A signal from `handshake` or `onHandshake` closes the handle and sets state `refused` with the text in `replayReason`.
- **G3 replay outcome**: a custom `replayFn` that returns `(`failed;"reason")` or `(`skipped;"reason")` sets that status. Today the return is ignored (`sub.q:249`), so `.u.rep`, which traps its own failure, would read as `done`.
- **G4 `.sub.reconnect` when live**: return `1b` without dialling. Today `.sub.i.connect` opens a second handle and leaves the first subscribed (`sub.q:262-284`), which would double every row.
- **G5 `retryMs`**: minimum gap between timer attempts for one subscription. The WDB needs it because its timer runs at 1000 ms (`wdb.q:798`) and it rate-limits to `TP_RECONNECT_MS` itself (`wdb.q:731`).
- **G6 `.sub.send[name;msg]`** (async, flushed, `0b` when down) and **`.sub.drop[name]`** (close, mark disconnected, run `onDisconnect`, keep the subscription). q does not run `.z.pc` for a handle the process closes itself.
- **G7 replay by index**: with `from` and `marks` set, every logged message is counted whatever its table. Messages below `from` are not delivered. `onMark[i]` runs when the count reaches a mark, before message `i`; marks at or past the end run after the replay. Today a message for an uncovered table returns early (`sub.q:161`), so the count has to be taken in the router.
- **G8 hot-path budget**: with one subscription, the live path through the router may add at most 10% to the per-message cost of a direct `upd`. Today each message does a registry lookup and two nested amends (`sub.q:135-167`).

## 4. Interface contract (frozen for parallel agents)

```q
/ rdb.q, replacing rdb.q:562-616
.sub.add[`tp; `tables`handler`replay`replayFn`reset`handshake`onHandshake`onConnect`onDisconnect`connect!(
    `; .rdb.upd; `custom; .rdb.i.replay; {[]};
    {[n;send] send (.rdb.i.handshake; .ra.procName; `role`priority`leader!(.rdb.role; .rdb.eodPriority; MAIN_FLAG))};
    .rdb.i.applyHandshake;      / TP_H mirror, MAIN_FLAG, tpDate, tpCaps, tpInfo, migrate; returns `i`L`d`t
    .rdb.i.afterReplay;         / rdbReady if replayOk, announceHdbs, resendAck, .rdb.hooks.afterReplay
    {[h] TP_H::0N};
    0b)];
.ra.extend[];
if[not .sub.connect`tp; / schema fallback, rdb.q:633-639, unchanged /];
```

- `.rdb.i.replay:{[i;L] .u.rep[schemas;(i;L)]; $[.rdb.replayOk; `done; (`failed;"tplog replay skipped")]}` in Phase 2.
- `reset` is a no-op because `.u.rep` re-assigns the schemas (`rdb.q:506`); that is today's reset.
- `tables` is `` ` `` so replayed messages pass the cover check; `.rdb.upd` still filters on `.catalog.streaming`.
- Phase 3 adds one extension point in `rdb.q`: `.rdb.replayPlan:{[i;L] `from`marks`onMark!...}`. `rdb-query.q` sets it and drops its wrapper.
- WDB: `handshake` holds the `.u.wdb.reg` conversation, `replay` is `custom` over `.wdb.i.replay`, `retryMs` is `.wdb.reconnectMs`, `.wdb.i.drop` calls `.sub.drop`.

## 5. Behaviour that must stay bit-identical

1. **Wire to the TP.** The same sync message as `rdb.q:566`, then `.u.rdbReady` only when the replay was ok and the TP has it, then `.u.rdbHdbs`, then a pending `.u.eodAck`, in that order (`rdb.q:550-554`).
2. **Order of effects on connect**: leader flag, `.rdb.tpDate`, caps, `.rdb.tpInfo`, migrate, replay, readiness, hooks (`rdb.q:541-555`). `.rdb.tpInfo` is set before the replay.
3. **Replay semantics** (`rdb.q:505-511`): exactly `.u.i` messages; no log is ok; a failed `-11!` warns "tplog replay skipped", leaves the process alive and not ready; `cd` to the HDB only after a replay with a log.
4. **Start-up without a TP**: schemas from `-schemaDir`, `g#`, `cd`, 60 s timer, fast cadence armed (`rdb.q:633-644`).
5. **Names tests and operators read**: `TP_H` (`core/tests/e2e-test.q:217`), `.rdb.tpFastReconnect[]` and the restored 60000 ms period (`e2e-test.q:227-229`), the cadence functions and log lines (`tests/unit/tp-reconnect-test.q:15-39`), `.rdb.i.tpSend`, `.rdb.i.handshake` (`tests/unit/rdb-eod-test.q:181-183`), `rdb_tp_connected` (helm alert, `observability.yaml:239`).
6. **A mid-day reconnect never touches `.rdb.held`.**
7. **Suite counts do not drop.** Baseline today, in a private copy: unit 3105 assertions in 46 suites (see section 9), unittest 81 OK with 1 skipped.

Deliberate deviations, each small and to be stated in the build report:

- **Start-up retries**: the helper sleeps about 51 s over 10 attempts before the schema fallback; `rdb.q` sleeps about 102 s (`sub.q:296` against `rdb.q:579`).
- **Log text** of connect, disconnect and retry lines changes to the `sub[tp]:` form. No script or test matches the old RDB lines; I grepped `.q`, `.py` and `.sh`.
- **A failed handshake** is closed and retried. Today it leaves `TP_H` set on an open handle and is never retried (`rdb.q:565-566`).
- **`.rdb.connectTP[]` on a live RDB** is a no-op instead of a second subscription.
- **New `sub_*` metric series** appear on the RDB (additive).

## 6. Dependencies on the fix agents' work in flight

| Finding | File | What this spec needs |
|---|---|---|
| S2-3, S2-5 | `rdb.q` (`.rdb.eod`, `:175`) | No semantic dependency. Same file, so Phase 2 starts after their hand-back and leaves `rdb.q:142-499` alone. |
| S2-8 | `rdb-query.q:95-107` | Phase 3 ports whatever cut-recording rule the fix lands. Phase 2 is unaffected as long as the wrapper keeps the `.u.rep[x;y]` signature. |
| S2-1 | `wdb.q:649-707`, intraday `tp-ext.q` | Phase 4 ports the post-fix connect sequence. Both proposed fixes fit the `handshake {[name;send]}` contract. `.u.subInfo` must keep its six keys (`tp-ext.q:257-260`) for Phase 3. |
| S2-7, S3-8 | `wdb.q` | Same file as Phase 4; sequencing only. |
| S2-2, S3-9 | `part.q` | Only the signatures of `.part.migrate` (`rdb.q:355`, `wdb.q:667`) and `.part.ensureSym`. |

## 7. File ownership for parallel agents

| Agent | Phase | Owns |
|---|---|---|
| A (`fable`) | 1 | `core/utils/sub.q`, `tests/unit/sub-test.q`, `core/tests/fixtures/sub-fixture*.q` |
| B (`fable`) | 2, then 3 | `core/src/rdb.q`, `tests/unit/rdb-eod-test.q`, `tests/unit/tp-reconnect-test.q`, new `tests/unit/rdb-connect-test.q`; in Phase 3 also `rdb-query.q` and `tests/unit/wdb-rdb-query-test.q` |
| D (`fable`) | 4 | `components/intraday-writedown/src/wdb.q`, `tests/unit/wdb-test.q` |
| Regression (`opus`) | after each phase | no source files |
| Delegating session | 5 | `ARCHITECTURE.md`, `CONTRIBUTING.md` (lines 229-232 say the RDB and WDB do not use the helper), `core/README.md`, `IMPLEMENTATION.md`, `tests/unit/README.md`, `core/VERSION`, `AGENT.md` rule 8 |

`sub.q` is frozen after Phase 1, so Phases 3 and 4 can run in parallel. Two existing tests need re-pointing, not weakening: `wdb-rdb-query-test.q:36` loads `upd` from `rdb.q` (becomes `.rdb.upd`), and `rdb-eod-test.q:190` greps the source line `r:h (.rdb.i.handshake; ...`.

## 8. Phases and rollback points

| Phase | Work | Gate | Rollback point |
|---|---|---|---|
| 0 | Fix round 2 lands; regression green on macOS and Linux; record e2e counts and an RDB ingest-rate baseline | owner commit | R0: that commit |
| 1 | G1-G8 in `sub.q`, additive | `sub-test` 103 plus new cases; `run_sub_e2e.py`; core e2e; RTE unchanged | R1: revert two files |
| 2 | RDB transport on the helper, all roles | unit; core e2e in both persist modes; query-scaling e2e, composition, lifecycle, routing; intraday e2e; oracle; ingest rate within 10% | R2: revert `rdb.q` and three test files |
| 3 | Replay by index; `rdb-query.q` drops its wrapper | `wdb-rdb-query-test` 80 or more with the same assertions; intraday and composition e2e; WDB kill matrix | R3: revert `rdb.q`, `rdb-query.q`, one test |
| 4 | WDB transport on the helper | `wdb-test` 154 or more; intraday e2e incl. `-noPersist`; kill matrix | R4: revert `wdb.q`, one test |
| 5 | Docs, `core/VERSION` 1.6.0, intraday-writedown `.comp.core` 1.6.0, Linux pass | full regression both hosts | final commit |

A rollback point is an owner commit after a green phase. Until the owner commits, the delegating session saves a `git diff` patch per phase, as it does now.

## 9. Test plan

- **New unit cases in `sub-test.q`**: custom handshake and refusal, `retryMs`, replay outcome from `replayFn`, `.sub.send`, `.sub.drop`, reconnect when live, `from`/`marks` over a fixture log including a mark at the end and messages for uncovered tables.
- **New `rdb-connect-test.q`**, on the helper's seams (`.sub.i.open/send/from/close`): the wire message, the order of effects, a five-element handshake result, a handshake signal, disconnect and cadence, replay failure withholding readiness, `.rdb.held` intact across a reconnect, the schema fallback.
- **Live**: the existing core phase 7c (TP restart, exact replay) covers the leader. Add an RDB kill and restart mid-stream under query-scaling, and a TP restart with a day held.
- **Ingest rate**: N messages through a stack before and after, recorded in the regression report.

## 10. Risks

| Risk | Mitigation |
|---|---|
| Hot-path cost of the router on every RDB | G8 budget, measured at the Phase 2 gate |
| Phase 3 rewrites how 80 assertions drive the replay | Same assertions, driven through the seams; separate rollback point |
| WDB connect is still being changed by S2-1 | Phase 4 last, after that fix is verified |
| `cd` quirk and `replayOk` rules lost in Phase 3 | Listed in section 5 and pinned in `rdb-connect-test.q` before Phase 3 starts |
| `tick/` and `tick-x/` frozen stacks call `.rdb.connectTP` (`tests/system-test.q:56`) | They have their own `rdb.q`; untouched |

---

# Hand-back

**Files changed:** none. I created a private copy under the scratchpad for the test runs: `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/specsub-copy`. It is safe to delete.

**Design notes and deviations from the brief:**
- The brief lists election, hold and cut/shed as things the helper must gain. I recommend it gains the mechanisms that carry them and that the policy stays in `rdb.q` and `rdb-query.q`; section 3 maps each one.
- The existing `onConnect` already serves as the afterReplay hook, so no new hook is proposed.
- `AGENT.md` rule 8 still lists this migration as held (as of 2026-11-17). I relied on the brief and the resume note for the release; the rule needs updating.

**Tests run (private copy, nothing started on any port):**
- `q tests/unit/run-unit.q -q`: 3105 assertions in 46 suites, 3095 passed, 3 failed, 7 skipped. The 3 failures are in `hdbwrite-test.q` (2) and `part-test.q` (1). Each compares a signal text that q cut short because my copy's path is very long. I did not rerun from a short path to confirm that.
- `python3 -m unittest discover -s tests`: 81 tests, OK, 1 skipped.
- No e2e, oracle or Linux run: I touched no file.

**Unverified:**
- The 3 unit failures above as path-length artefacts.
- That no dashboard or chart test pins the exact metric series of an RDB (new `sub_*` series are additive).
- The hot-path cost figure; G8 is a budget, not a measurement.
- e2e counts after this batch; Phase 0 records them.
- The unit count differs from the round-2 review (3108, 4 skipped); the tree has changed since and my copy excludes the virtualenvs.

**Follow-ups:** the owner questions returned with this spec; update `AGENT.md` rule 8; `CONTRIBUTING.md:229-232` and `ARCHITECTURE.md` 5.2 text in Phase 5.

## Open questions
[
 "Rollback: owner commit after each green phase (recommended), or a runtime switch (e.g. RDB_SUB_HELPER=0) that keeps the old connect path for one release? The switch doubles the test matrix.",
 "Phase 3 (replay by index in the helper; rdb-query.q drops its .u.rep wrapper): in this batch after Phase 2 is green on both hosts (recommended), or deferred?",
 "WDB: transport-only migration as the last phase (recommended), or leave wdb.q on its own connect for now?",
 "Accept the five deliberate deviations in section 5 (start-up retry about 51 s instead of 102 s, new log text, a failed handshake is retried, .rdb.connectTP[] is a no-op when live, new sub_* metrics on the RDB)?",
 "Version: core 1.6.0 and intraday-writedown .comp.core raised to 1.6.0 (recommended)?"
]