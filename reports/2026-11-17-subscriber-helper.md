# Shared TP subscriber helper (core 1.4.0), 2026-11-17

Hand-back of the `fable` development agent, saved by the delegating session. Claims are the agent's except where marked. Spec: `reports/2026-11-04-subscriber-helper-spec.md`. No commit. Stacks ran from a private copy; no foreign process touched.

## Decisions applied

D1 default replay `log`, skipped with "no tplog" on a `-noPersist` TP (R11). D2 option (a): the helper installs root `upd` as a router, keeps a process's own `upd` as fallback and warns. D3 skip when the log is unreachable; a snapshot mode is a follow-up. D4 only the RTE migrated; the RDB, writedown RDB and chained RDB keep their own connect and `.u.rep` (stated in CONTRIBUTING 2.5 and ARCHITECTURE 5.2).

## Files

New: `core/utils/sub.q` (`.sub.add/.extend/.remove/.status/.h`, plus `.sub.connect` and `.sub.reconnect`; one `.hooks.pc` entry, one timer entry, `TP_RECONNECT_MS` fast cadence, `.u.end` chained through `.hooks.run`, replay `log`/`none`/`custom` with reset before replay, per-message trapping, `sub_*` metrics), `tests/unit/sub-test.q` (103 assertions, 0 skips), `core/tests/fixtures/sub-fixture.q` and `sub-fixture-test.q`, `core/tests/run_sub_e2e.py`, `components/_template/src/subscriber.q`.

Edited: `core/utils/main.q` (loads `sub.q`), `core/src/rte.q` (about 50 lines removed; `.rte.addSubscription/.addEnrichment/.pub` unchanged in signature; `TP_H` kept as a mirror), `core/VERSION` 1.3.0 to 1.4.0 (no component's `.comp.core` raised), `CONTRIBUTING.md`, `ARCHITECTURE.md` 5.2, `core/README.md`, `OPERATIONS.md`, `IMPLEMENTATION.md` (2026-11-17 entry), `components/README.md`, `components/_template/README.md`, `.claude/skills/tickx-interview/SKILL.md` (replay-mode question), one `tests/unit/README.md` row.

## Design notes

- Extra optional keys beyond the draft API: `onConnect`, `onDisconnect`, `connect` (0b registers only), and public `.sub.connect`/`.sub.reconnect`. An explicit empty `tables` list means nothing until extended (found in e2e: with the default the RTE subscribed to every table and warned about missing enrichment; fixed and pinned).
- `.sub.status[]` has the R13 columns plus `replayReason` and `tplog`; `replayStatus` is one of pending, none, done, skipped, failed.
- The RTE replays `none` on purpose: it republishes what it enriches, so a log replay would publish every enriched row twice. The TP-restart gap remains and is documented (OPERATIONS 5).
- `hopen`/`hclose` cannot be stubbed, so the unit suite stubs the helper's seams (`.sub.i.open/.close/.send/.from`).
- `hooks.q` is untouched (its unit suite pins `.hooks.pc` starting empty).

## Tests (agent's runs)

Unit: `sub-test.q` 103/103; `tp-reconnect-test.q` 22 and `main-test.q` 46 unchanged. Whole layer at its last run 2232 assertions, 37 suites, 5 skipped, with failures only in suites another agent was mid-edit on (insert-search, index-rebuild). unittest 37 OK. `run_sub_e2e.py`: logging stack 53/53 (23 harness + 30 suite), `-noPersist` 49/49 (23 + 26): per-sym counts equal the RDB's after first connect, after kill -9 and restart of the subscriber, after `restart.sh TP`, and after a forced end of day (`onEnd` runs, the next replay uses the new log); `-noPersist` reports `skipped`/"no tplog". Core e2e 83/83 with a clean RTE log. query-scaling 98, intraday 66, dual-mode 85 plain ran once each, before the last small `sub.q`/`rte.q` change.

## Unverified

`mkdocs build --strict` (not installed). The three component harnesses were not rerun after the final change. Routing, composition, batch, query-api, doc-ingest, mcp, gpu, oracle and Linux were not run (the regression agent's job). The audit's `energy-alerts` toy was not rebuilt; the fixture plays that role.

## Follow-ups

Snapshot replay mode (D3); replay from the message index at disconnect to close the RTE gap; migrating the RDB roles (second phase after a full harness and oracle cycle); `monitor.sh status` showing `.sub.status[]`; update the `tests/unit/README.md` header counts once the layer settles.
