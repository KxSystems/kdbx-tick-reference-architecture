# Shared TP subscriber helper — requirements (OUTSTANDING)

Status: **OUTSTANDING — specified, not started. Do not build until Nick gives the go.**
Prerequisite: the 2026-11-04 batch has landed: the gateway routing fix, the unit-test layer,
CONTRIBUTING.md and the docs sweep. That batch sets core/VERSION to 1.1.0 and puts the
`.ut.*` unit runner in place, which this work uses.

## 1. Why

The 2026-11-04 audit built a custom component (`energy-alerts`) whose process subscribes to
the TP. The connect, subscribe and reconnect code had to be copied from `core/src/rte.q`, and
the component lost all its state on restart because nothing replays the TP log for it.

Today the same logic exists in several hand-written copies, each with slightly different
behaviour:

| Process | Connect + retry | Subscribe | Replay | Disconnect | `.u.end` |
|---|---|---|---|---|---|
| RDB `core/src/rdb.q:139-175` | `.rdb.connectTP` + `connectTPWithRetry` (backoff + jitter) | `.u.sub[;`]` over `.u.t inter .catalog.streaming`, inside the same sync call that returns `.u.i`/`.u.L` | `.u.rep`: `-11!` of the TP log, trapped | `.hooks.pc[`rdbTp]` | `.rdb.eod` + `.rdb.hooks.eod` |
| RTE `core/src/rte.q:52-185` | `.rte.connectTP` + `connectTPWithRetry` (same code, copied) | per-table sym unions in `.rte.subscriptions` | none (stateless) | `.hooks.pc[`rteTp]` | log only |
| FH `core/src/fh.q:21-55` | `.fh.tpTarget`, lazy reconnect in the upsert timer | n/a (publisher) | n/a | `.hooks.pc[`fhTp]` | n/a |
| Writedown / chained RDB (`components/intraday-writedown/src/rdb-*.q`) | inherits the RDB's | inherits | inherits, plus shed below the watermark after replay | inherits | inherits |
| Custom component (audit toy) | copied from RTE | copied | **none: state lost on restart** | copied | none |

Reconnect and replay are where gaps (missed messages) and double counts (replaying rows
already held) come from. One tested implementation removes that risk from every future
component and shrinks a stateful component's process to a schema and an update function.

## 2. Scope

In scope:
- a core utility `core/utils/sub.q`, loaded by `core/utils/main.q` like the other utils;
- unit and e2e tests;
- `_template` and CONTRIBUTING.md updates;
- the core version bump;
- migrating the RTE.

Out of scope for the first cut: migrating the RDB, the writedown RDB and the chained RDB.
That is a later, separately approved step, because they carry the EOD and shed logic and the
highest risk. The FH is a publisher; it may reuse only the connection part (§3.1) and is
optional.

## 3. Requirements

Each requirement must be verified by at least one test, as listed in §5.

### 3.1 Connection
- **R1** Connect through `.tls.dial[host;port]`. The defaults are `.cli.host`tpHost` and
  `first CLI_ARGS`tpPort`, and either can be overridden per subscription. Connection errors are
  trapped and logged, never fatal, unless the subscription is declared `required`. In that case
  the process calls `.ra.fatal` after the initial retries run out, which matches the GW's
  connect to the QR.
- **R2** One retry implementation: exponential backoff with jitter for the initial connect,
  matching the current RDB and RTE formula. After that, reconnect is driven by a single
  `.timer.funcs` entry for all subscriptions. No `system"sleep"` outside the initial connect.
- **R3** Disconnects are detected through one `.hooks.pc` entry. It clears the handle, sets
  the state to `disconnected`, logs once per disconnect and increments a reconnect counter.
  Handles the helper didn't open are ignored.
- **R4** A process can hold several named subscriptions at once (for example the TP and a
  chained TP, or two TPs), each with its own state.

### 3.2 Subscription
- **R5** Semantics are identical to the core TP's `.u.sub[t;s]`: `` ` `` for all tables or all
  syms, and sym lists merged with the same union rule as `.rte.addSubscription`. Adding to a
  live subscription resubscribes immediately, and every reconnect resubscribes with the current
  set.
- **R6** Rows go to the subscription's handler `{[t;x] ...}`. A process that subscribes
  without one gets the root `upd`, as today. Two subscriptions in one process must not
  overwrite each other's handler. TP messages arrive as `(`upd;t;x)`, so the helper must route
  them without each component redefining root `upd`. **Design question D2 is open.**

### 3.3 Replay
- **R7** Replay modes per subscription:
  - `none`: live only, which is today's RTE behaviour.
  - `log`: replay today's TP log up to the count captured at subscribe time.
  - `custom`: call a component-supplied function with `(.u.i;.u.L)`.
- **R8** No gap and no duplicate. The subscribe call and the capture of `(.u.i;.u.L)` happen in
  the same synchronous request to the TP, as `.rdb.connectTP` does today. Replay reads exactly
  `.u.i` messages, so live messages start at `.u.i+1`.
- **R9** On a reconnect during the day, the subscription's state is reset before replay. A
  component-supplied `reset` callback runs, defaulting to emptying the subscribed tables, so
  a replay never double-counts rows already held.
- **R10** If the log is unreachable (another host, a container without the shared volume, a
  missing file or a corrupt tail), log a warning and continue live-only. The status records
  `replay=skipped` with the reason. A bad row is skipped and logged, never fatal, matching
  `.u.rep` and `.rdb.upd`.
- **R11** `-noPersist` TPs have no log. Replay is then skipped with the reason `no tplog`.

### 3.4 End of day
- **R12** The TP broadcasts `(`.u.end;d)` (`core/src/u.q:71`). The helper must not overwrite a
  process's own `.u.end`; it chains instead, through the core hook registry
  (`core/utils/hooks.q`). Each subscription may register `onEnd[d]`. After the TP rolls its
  log, the next replay uses the new log name.

### 3.5 Observability
- **R13** `.sub.status[]` returns one row per subscription, keyed by name, with these columns:
  `host`, `port`, `handle`, `state` (`connecting`, `live`, `disconnected` or `failed`),
  `tables`, `syms`, `replayMode`, `replayed` (rows), `replayStatus`, `msgs`, `lastMsg`,
  `connectedAt`, `reconnects`.
- **R14** The same figures are published through `core/utils/metrics.q`, and every state
  change is logged with `.log`. Showing per-subscription state in `monitor.sh status` is a
  stretch goal. The minimum is that `monitor.sh` behaviour doesn't change.

### 3.6 Compatibility and contract
- **R15** Additive only. Nothing changes for existing processes until they are migrated. The
  core version goes up one minor release, from 1.1.0 to 1.2.0. The RTE migration must keep its
  public functions (`.rte.addSubscription`, `.rte.addEnrichment`) and pass the core harness
  unchanged.
- **R16** Bash 3.2 and macOS constraints apply to any script changes, and q code must load on
  KDB-X 5.0 with only `kx.*` modules.
- **R17** `components/_template` gains a commented example of a subscribing process that uses
  the helper. CONTRIBUTING.md's "stateful component processes" section is updated, and so is
  the tickx-interview skill (one question: replay mode).

## 4. Draft API (to be confirmed at build time)

```q
.sub.add[`alerts; `tables`syms`handler`replay`reset`onEnd!(enlist `energy; `; .alerts.upd; `log; .alerts.reset; {[d] ...})]
.sub.extend[`alerts; `energy; `SYM1`SYM2]   / merge syms, resubscribe if live
.sub.remove[`alerts]
.sub.status[]
.sub.h[`alerts]                             / current handle or 0N
```

Optional keys: `host`, `port`, `required` (boolean), `maxRetries`.

## 5. Tests and acceptance

- **Unit suite** `tests/unit/sub-test.q`, run by `tests/unit/run-unit.q` with `.tls.dial`,
  `hopen` and the timer stubbed. It covers:
  - option validation;
  - the sym-union rule;
  - state transitions on connect, disconnect and reconnect;
  - routing to two handlers;
  - reset before replay;
  - replay from a fixture TP log written in the suite, including the bad-row and
    missing-log cases;
  - chaining `.u.end`;
  - the `.sub.status[]` shape.
- **E2E** A fixture subscriber attached through the core harness (`core/tests/run_e2e.py`,
  attached the same way as the gateway-routing fixture). Its checks:
  - It holds the same per-sym counts as the RDB after N publishes.
  - Kill the subscriber mid-stream and restart it: counts still equal the RDB, so nothing was
    missed or duplicated.
  - Kill the TP and restart it: the subscriber reconnects and counts match.
  - A forced EOD calls `onEnd`.
  - A `-noPersist` run reports `replay=skipped`.
- **Regression**:
  - core harness (55/55 or higher);
  - every component harness, re-run as in reports/2026-11-04-gw-routing-fix.md;
  - `python3 -m unittest discover -s tests`;
  - the oracle (`tests/oracle/run_oracle.py --with-mcp`);
  - one Linux re-run on the EC2 host.
- **Acceptance**:
  - R1–R17 pass.
  - The RTE runs on the helper with no change in harness counts.
  - The audit's `energy-alerts` toy, rewritten on the helper, keeps its state across
    `restart.sh ALERTS`.

## 6. Decisions needed from Nick before building

- **D1** Default replay mode for new subscriptions. Recommendation: `log` when the TP has a log,
  `none` for `-noPersist` TPs.
- **D2** How to route `upd`. Option (a): the helper installs root `upd` as a router keyed by
  table and subscription, with a warning if a process defines its own. Option (b): components
  keep root `upd`, and the helper supports only one handler per table per process.
  Recommendation: (a).
- **D3** Remote replay when the TP log isn't reachable, as in k8s or across hosts: skip it
  (R10), or add a snapshot pull from the RDB (`select from t`) as a fourth mode later.
  Recommendation: skip it for now and list the snapshot mode as a follow-up.
- **D4** Whether migrating the RDB, writedown RDB and chained RDB is in a second phase, or never.
  Recommendation: a second phase, after the RTE has run on the helper through at least one
  full harness and oracle cycle.

## 7. Estimate

`sub.q` is about 150–200 lines of q. The unit suite is about 40 assertions, plus one e2e
fixture suite. The RTE migration removes about 40 lines from `rte.q`. Expect one development
agent and one regression agent, the same shape as the 2026-11-04 routing fix.
