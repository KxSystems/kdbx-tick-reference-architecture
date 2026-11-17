# GW target routing fix — GW-local vs routed targets (2026-11-04)

Defect from the 2026-11-04 audit: a component that registered a GW-local target with the core
hook `.kxgw.addTarget[target;handler]` worked with the core alone, but with query-scaling
attached every query to it came back `` `error`msg!("Unknown target: <target>";"") ``.
query-scaling's `gw-ext.q` replaced `.kxgw.dispatch` with a strategy that forwarded *every*
target to the QR → QP, and the QP knows only tiers and `.qp.handlers`; the core's
`.kxgw.handlers` was never consulted. dual-mode and gpu worked only because they ship matching
QP executors (`qp-ext.q`) for their search targets — which must keep going through the workers.

## What changed

The core now distinguishes two kinds of component target (API fixed up front; no deviation):

| Registration | Core alone (synchronous dispatch) | query-scaling (deferred-sync dispatch) |
| --- | --- | --- |
| `.kxgw.addTarget[t;h]` — **GW-local** | `h` runs in the GW | `h` runs in the GW; the QR is not involved |
| `.kxgw.addRoutedTarget[t;h]` — **routed** | `h` runs in the GW (it is the implementation when no workers exist) | sent to the QR → a worker; `.qp.handlers[t]` must exist there, else the worker answers `Unknown target: t` |

`.kxgw.routed` (`` `symbol$() `` by default) lists the routed targets; both registrations add
the target to `.kxgw.targets`.

### Files

| File | Change |
| --- | --- |
| `core/VERSION` | `1.0.0` → `1.1.0` (additive API). Component manifests keep `.comp.core:"1.0.0"`; the launcher's `ra_check_component_contract` and `tests/test_components.py` match on MAJOR only — both still pass. |
| `core/src/gw.q` | `.kxgw.routed`, `.kxgw.addRoutedTarget`; header hook list and the `.kxgw.handlers` comment block rewritten to define the two kinds; dispatch comment updated. The synchronous dispatch is unchanged in behaviour (handlers first, then tiers / `all`). |
| `components/query-scaling/src/gw-ext.q` | Dispatch: a GW-local target (`in key .kxgw.handlers` and `not in .kxgw.routed`) runs in the GW via `.gw.i.local`; a `.kxgw.query` issued *while* a GW-local handler runs falls back to the core's synchronous strategy (`.gw.i.syncDispatch`, saved before the replacement) — see re-entrancy below; the QR send and the `-30!` suspend moved behind two seams, `.gw.i.send` and `.gw.i.suspend`, so the strategy is unit-testable without a QR. No change to routed/tier/`all` behaviour, callbacks, cancel, timeouts or QR-loss handling. |
| `components/dual-mode/src/gw-ext.q` | `searchVec`/`searchTokens` → `.kxgw.addRoutedTarget` (executors in `src/qp-ext.q`); comment corrected. |
| `components/gpu/src/api-ext.q` | `searchVecGpu` → `.kxgw.addRoutedTarget` (executor in `src/qp-ext.q`). Required: with the new local-first dispatch, leaving it as `addTarget` would have run the GPU search in the GW under query-scaling and bypassed the `cuvsCapable` routing rule. |
| `core/tests/run_e2e.py` | (a) Phase 2 log line tolerates a `--suite` outside the repository (it raised `ValueError` from `Path.relative_to` and aborted the run after startup). (b) `--port-range` now picks its contiguous block below the OS ephemeral range (20000–40000, random start) instead of via `bind(0)`: three of eight scaled runs today lost a worker HDB/RDB at startup to `OS reports: Address already in use` on a range port, because another process's outgoing connection landed on it between the probe and the launch. Single ports are unchanged (never seen to collide). |
| `core/README.md`, `ARCHITECTURE.md` §5.2 | GW hook rows list both registrations and their semantics. |
| `components/query-scaling/README.md` | New "Component targets" table, the re-entrancy rule, and `## Testing` gained the routing commands. |
| `components/dual-mode/README.md`, `components/gpu/README.md` | Attach-table rows say routed + where the worker executor lives. |
| `components/_template/README.md` | `gw-ext.q` example showing both registrations and when to pick each. |

Classification of every component's targets (grep of `addTarget` / `.kxgw.handlers` /
`.qp.handlers`):

| Component | Target(s) | Kind | Worker executor |
| --- | --- | --- | --- |
| dual-mode | `searchVec`, `searchTokens` | routed | `src/qp-ext.q` |
| gpu | `searchVecGpu` | routed | `src/qp-ext.q` |
| doc-ingest, mcp, query-api, intraday-writedown, batch-ingest, _template | none | — (query-api ends in `.kxgw.query`; mcp talks to the GW over IPC) | — |

## Re-entrancy finding

Question: what happens when a GW-local handler itself calls `.kxgw.query[`rdb;...]` under
query-scaling, i.e. hits the deferred-sync `-30!(::)` path from inside a handler?

Measured on a live `-c query-scaling -m 2` stack with a throwaway fixture whose handlers
cleared the new guard first (so they took exactly the pre-fix path):

| Handler | What the client received | What the handler saw |
| --- | --- | --- |
| `{(`wrapped; .kxgw.query[`rdb; q])}` | `"RDB_0"` — the worker's raw result; the handler's `(`wrapped; …)` was silently dropped | the nested call returned `::` (the value of `-30!(::)`) |
| handler storing the nested result in a global | `2` (raw) | global = `::` |
| two nested `.kxgw.query` calls | `2` — the first callback's result | second callback: GW warned `Failed to resume deferred response (client likely gone): Handle 14 was not expecting a response msg` |

No hang, no `'domain`, no phantom `REQUESTS` rows (each callback deleted its row), and the GW
stayed usable — which is what made the defect silent: the client gets *an* answer, just not
the handler's. Separately, `-30!(::)` evaluated with no sync message to defer (GW console,
timer) signals `'domain`, so `.kxgw.query` from the GW's own console or a timer is unsupported
under query-scaling (now documented).

Decision: **make it work.** While a GW-local handler runs (`.gw.i.inLocal`, set and cleared by
`.gw.i.local`, cleared on signal too), `.kxgw.dispatch` routes any nested `.kxgw.query` to the
core's synchronous strategy over the GW's own `rdb`/`hdb` connections (the leader RDB and the
core HDB, which the GW keeps under query-scaling). The nested query is correct, bypasses the
router, and blocks the GW for its duration — exactly the core GW's behaviour, and no worse than
the handler itself, which already runs synchronously in the GW. A nested *routed* target runs
its GW-side fallback handler. Rule for authors (README, template): keep GW-local handlers
light; heavy work is a routed target with a worker executor.

Verified live: the fixture's `fixtureCount` (nests `.kxgw.query[`rdb;…]`) returns its composed
dictionary under both strategies and, under query-scaling, its nested query is answered by
`RDB` (the leader, the GW's own connection) while a plain `rdb` query from the same client is
answered by `RDB_0`/`RDB_1` (a worker replica).

## Tests added

| Suite | Command | Result |
| --- | --- | --- |
| `tests/unit/gw-dispatch-test.q` — core `gw.q` standalone: both registrations, `.kxgw.query` unknown-target error, sync dispatch of local + routed handlers, handler signal propagation, tier dispatch with `.kxgw.i.one` stubbed (`all`, per-tier dict, partial dict, unknown tier key), re-entrancy under the sync strategy | `q tests/unit/run-unit.q -suite gw-dispatch -q` | 32/32 |
| `components/query-scaling/tests/unit/routing-test.q` — the replaced dispatch with `.gw.i.send`/`.gw.i.suspend` stubbed and `QR_H` a `/dev/null` handle: local handler runs in the GW and sends nothing; routed/tier/`all` go to the QR and suspend; QR-down path; nested `.kxgw.query` from a local handler (tier, `all`, routed, failing handler); callback resume/drop | `q tests/unit/run-unit.q -suite routing -q` | 36/36 |
| `core/tests/fixtures/gw-local-target.q` + `gw-local-target-test.q` — fixture GW extension attached through `RA_EXT_GW` in the harness env file (query-scaling's `gw-ext.q` is appended after it, the order a deployment has); 18–19 assertions per run | `python3 components/query-scaling/tests/run_routing_e2e.py` (core alone, then `-c query-scaling -m 2`) | core 41/41, scaled 42/42 |

Before the fix, the scaled routing run's GW-local assertions all fail with `Unknown target`
(that is the audit's exact failure); after it they pass and the routed fixture target still
reaches a worker (which answers `Unknown target: fixtureRouted` because the fixture deliberately
ships no executor — asserting the contract from both sides).

## Regression

Harnesses run one at a time on this Mac, after all changes.

| Suite | Command | Baseline | After |
| --- | --- | --- | --- |
| contract tests | `python3 -m unittest discover -s tests` | 10/10 | 11/11 (another agent added one test) |
| core | `python3 core/tests/run_e2e.py` | 55/55 | 55/55 |
| query-scaling | `python3 components/query-scaling/tests/run_e2e.py` | 69/69 | 69/69 |
| query-api | `python3 components/query-api/tests/run_e2e.py` | 59/59 | 59/59 |
| query-api scaled | `python3 components/query-api/tests/run_e2e.py --scaled` | — | 59/59 |
| dual-mode | `python3 components/dual-mode/tests/run_e2e.py` | 73/73 | 73/73 |
| dual-mode scaled | `python3 components/dual-mode/tests/run_e2e.py --scaled` | 76/76 | 76/76 (two earlier attempts, 40/45 and 32/43, lost worker processes to the port collision described below; green once the harness fix was in) |
| dual-mode strict | `python3 components/dual-mode/tests/run_e2e.py --strict` | 73/73 | 73/73 |
| doc-ingest | `python3 components/doc-ingest/tests/run_e2e.py` | 69/69 | 69/69 |
| doc-ingest scaled | `python3 components/doc-ingest/tests/run_e2e.py --scaled` | 71/71 | 71/71 |
| unit (mine) | `q tests/unit/run-unit.q -suite gw-dispatch -q` / `-suite routing` | — | 32/32, 36/36 (the full `-q` run also carries another agent's in-progress metrics/rest/tls/catalog suites, which have failures of their own) |

No count dropped; the gpu and mcp harnesses were not rerun here (gpu needs the L4 host; mcp's
GW contract is unchanged — the fixed registration lives in dual-mode's `gw-ext.q`, which the
dual-mode runs above cover).

Harness note: in three of the first eight scaled runs today a worker HDB or RDB died at
startup with `OS reports: Address already in use` on a port from the harness's
`--port-range` (57319, 57557, 58940+58943). The contiguous block was chosen with `bind(0)`, so
it sat in the OS ephemeral range, was probed free and released, and before the triplets
launched another process's outgoing connection (several agents run stacks on this Mac) took
one of its ports. Pre-existing flakiness unrelated to the routing change; fixed in
`core/tests/run_e2e.py` by choosing the block below the ephemeral range (see Files). Every
scaled run after the fix passed first time. Nothing of mine was left running
(`pgrep -fl -- '-procName'` showed only other sessions' stacks, which were not touched).
