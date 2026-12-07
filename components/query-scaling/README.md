# Query scaling

Adds concurrency and read isolation to the query path: a query router (QR), N worker triplets
(a query processor QP_i with its own read-replica RDB_i and HDB_i), a deferred-sync gateway
and a pool of REST adapters sharing one HTTP port. The streaming path is unchanged; the core
GW keeps its public API (`.kxgw.query`, `all`, the tier names) and only its dispatch strategy
is replaced.

## Value to the system

In the core, the GW makes a synchronous call to the one RDB and the one HDB, so a slow query
holds the gateway and every other caller, and every query competes with the RDB's ingest and
the HDB's reloads.

With this component attached:

- **The gateway does not block on a query.** A direct call of a gateway entry point
  (`.kxgw.query`, `.kxgw.queryThen`, `.api.*`) is handed to the router asynchronously and the
  client's response is suspended with q deferred sync (`-30!`); the GW keeps serving while
  the worker runs the query. A message that computes on a result itself runs synchronously
  (see Component targets).
- **Capacity scales horizontally.** Each worker executes against its own RDB_i and HDB_i, so N
  workers run N queries at once; `scale.sh up` adds a triplet at runtime.
- **Read isolation.** The leader RDB does ingest and end-of-day writedown; the replicas serve
  reads. A heavy query never touches the writer.
- **Bounded, fair load.** Round-robin over idle workers, a FIFO queue when all are busy, and an
  explicit "Server busy, queue full" rejection past `MAX_QUEUE_DEPTH`, so overload degrades
  predictably instead of piling up on sockets.
- **Request lifecycle.** Per-request timeout (`REQ_TIMEOUT`), cancellation
  (`.kxgw.cancel`), failure of in-flight requests when the router dies, and automatic
  reconnection of every link.
- **HTTP concurrency independent of query concurrency.** REST_GW adapters are a thin HTTP
  front over the same gateway path; add adapters without adding workers.
- **Leader election and a fenced end of day.** With replicas present, the TP elects the RDB
  that owns end of day by priority (the core RDB at 0, replicas at 100, `RDB_EOD_PRIORITY`
  pins), promotes the next in order when the leader's connection drops, hands it every HDB
  reload list the RDBs announced, and gives the role back to a returning higher-priority RDB.
  End of day is fenced: the TP names the saver, the replicas hold the closing day in memory
  until the saver confirms, and a leader that dies mid-save is replaced by one that saves the
  day from its held rows.

Costs: 3N+1 more q processes plus adapters; every replica RDB holds today's data (memory is
N× the core RDB) and every replica HDB maps the same partitions; the GW and QR remain central
processes, so this is horizontal worker growth, not end-to-end high availability; and more
settings. Do not attach it for a single-client demo.

## What it adds

| | Core alone | With query-scaling |
| --- | --- | --- |
| Processes | 6 | 7 + 3N + R: **QR**, **RDB_i / HDB_i / QP_i** per worker, **REST_GW_j** adapters |
| Gateway dispatch | synchronous per tier | deferred sync through the router; `-noRest` (adapters serve HTTP) |
| Query tiers | `rdb`, `hdb` | unchanged; `all` fans out inside the worker across its peers |
| RDB roles | one leader | leader + N followers; the TP registry elects one leader by priority (core RDB 0, replicas 100, `RDB_EOD_PRIORITY` pins) among the RDBs that have replayed, promotes the next in order on leader loss and hands the role back to a returning higher-priority RDB; end of day is fenced (`.u.endAs`, confirmed with `.u.eodAck`) |
| Configuration | core settings | + `QR_PORT`, `REST_PORT`, `REST_GW_COUNT`, `PARALLEL_PORT_RANGE_START`, `REQ_TIMEOUT`, `MAX_QUEUE_DEPTH`; worker count from `-m` (default 1) at startup; `scale.sh` changes it on the running stack and records it, but the next start uses its own `-m` again |

## How it attaches

Nothing in `core/` is edited. `scripts/hooks.sh`:

- starts the **QR** before the core (`pre_core`) because the GW dials it at load;
- attaches `src/gw-ext.q` to the GW (`RA_EXT_GW`): reassigns `.kxgw.dispatch` and
  `.kxgw.dispatchThen`, installs `.z.pg` (the direct-call rule), `REQUESTS`, `.kxgw.callback`,
  `.kxgw.cancel`, the timeout sweep and QR reconnection; gives the GW `-qrPort -reqTimeout` and
  `GW_NO_REST=1`;
- attaches `src/tp-ext.q` to the TP: wraps `.u.regRDB` and `.u.rdbReady` (the election,
  `.u.qs.elect` / `.u.qs.settle`), records the HDB lists the RDBs announce (`.u.rdbHdbs`), puts
  `.u.failoverRDB` on the close hook chain, and replaces `.u.end` and `.u.eodAck` with the fenced
  end of day;
- widens the leader RDB's `-hdbPort` list (`RDB_HDB_PORTS`) with every worker HDB so the core's
  end-of-day reload reaches them; declares `comp_query_scaling_scales` (so `-m` sizes it) and
  writes `REST_GW_COUNT` into the topology record through `comp_query_scaling_topology`;
- after the core, starts each triplet (core `rdb.q` with `-role follower`, core `hdb.q`,
  `src/qp.q`) and `REST_GW_COUNT` adapters (`src/rest-gw.q` on `-p rp,$REST_PORT`);
- waits until every worker has registered with the QR (`utils/wait-ready.q`).

```bash
./core/scripts/startup.sh -e .env -c query-scaling -m 2
./components/query-scaling/scripts/scale.sh up 1 -e .env      # down N | to N | rest-up | rest-down | rest-to | status
./core/scripts/restart.sh QP_1 -e .env                        # or QR, RDB_0, HDB_0, REST_GW_0 ...
```

## Mechanics

```
client ─sync─> GW ─async .qr.dispatch─> QR ─async .qp.execute─> QP_i ─sync─> RDB_i | HDB_i
   ^                                                                 │
   └──────────── -30! resume ◄── async .kxgw.callback ◄──────────────┘      QP_i ─async .qr.complete─> QR
REST client ─HTTP─> REST_GW_j ─sync .kxgw.query─> GW (same path)
```

**Deferred sync.** `.kxgw.dispatch` records the request, sends it to the QR and calls
`-30!(::)`; the GW returns to its event loop. The worker's `.kxgw.callback` resumes the
client's handle with the result. A client that disconnects, a request older than
`REQ_TIMEOUT`, or a QR disconnect each resolve the suspended handle with an error. The GW's
`.z.pg` decides per message whether it may be suspended at all: only a direct call of an entry
point (`.kxgw.entryPoints`: `.kxgw.query`, `.kxgw.queryThen`, `.restgw.query`, plus what
query-api and dual-mode register with `.kxgw.addEntryPoint`) qualifies, as a symbol-headed
list, the string-headed list pykx sends, the function value, or a string that parses to such
a call. Any other message (a lambda that computes on a `.kxgw.query` result, a console or
timer call, a nested query inside a handler) is answered through the core's synchronous
strategy over the GW's own `rdb`/`hdb` connections: correct value, GW blocked for its
duration, workers bypassed, one warning in the GW log naming `.kxgw.queryThen`. A suspension
defers the whole reply of the message, so without this rule such a client received the
worker's raw result in place of its own.

**Routing.** The QR keeps `WORKERS` (handle, ports, capability names, alive, in-flight) and
a FIFO `QUEUE`. A request goes to the next idle eligible worker (round-robin), is queued when
all are busy, or is rejected when the queue holds `MAX_QUEUE_DEPTH`. A worker is eligible for
a target when it has every capability `.qr.targetRequires[target]` lists; the core targets
need none. Completion decrements in-flight and dequeues the oldest request that worker can
serve. A relaunched worker re-registering on a dead worker's handle number starts at zero
in-flight; a closing worker is marked dead with nothing in flight.

**Workers.** A QP holds one connection per peer tier it was given a port for (`rdb` and `hdb`
at least, `idb` when a tier component supplies it). Single-tier targets are synchronous
calls; `all` fans out with `.db.execAsync` on every peer and collects the answers, so the
result has the same shape and per-tier error slots as the core GW. Every tick the QP re-probes
its HDB's `.hdb.capabilityFlags[]` and re-registers when they change.

**Component targets.** The GW's replaced `.kxgw.dispatch` honours the two registrations the
core offers (`core/src/gw.q`):

| Registration | Core alone | With query-scaling |
| --- | --- | --- |
| `.kxgw.addTarget[t;h]` (GW-local) | `h` runs in the GW | `h` runs in the GW; the QR is not involved |
| `.kxgw.addRoutedTarget[t;h]` (routed) | `h` runs in the GW (fallback) | sent to the QR → a worker; `.qp.handlers[t]` must exist there (dual-mode and gpu ship `qp-ext.q`), else the worker answers `` `error`msg!("Unknown target: t";"") `` |

A GW-local handler that needs a tier result composes with `.kxgw.queryThen[target;query;cb]`
(core 1.2.0): the handler returns the marker `.kxgw.deferred` as its tail value, the client
stays suspended, the worker runs the query, and `.kxgw.callback` runs `cb` on the result and
resumes the client with `cb`'s value. `cb` may return another `.kxgw.queryThen` (a chain; each
step is its own `REQUESTS` row, so `REQ_TIMEOUT` is per step). A signal inside `cb` resumes the
client with the same error text the core's synchronous strategy would raise; a worker error
dictionary is passed to `cb` like any result. A plain `.kxgw.query` nested in a handler still
works as a safety net, but runs synchronously over the GW's own `rdb`/`hdb` connections (the
leader RDB and the core HDB), blocks the GW and bypasses the workers, with a warning in the
log. `.kxgw.query` or `.kxgw.queryThen` from the GW's own console or a timer runs synchronously
the same way (there is no client message to suspend).

**REST adapters.** Each adapter loads the same analytics files the core GW does and calls
`.restgw.query`, a synchronous q-IPC call to the GW that blocks until the worker answers.
Errors take the status and tag the core's `core/utils/rest.q` assigns (identical to the core
GW's own listener): 400 `BAD_REQUEST:` (validation, a malformed typed parameter), 503
`UNAVAIL:` / `BUSY:` (retry), 504 `TIMEOUT:`, 500 `QUERY:` / `CANCEL:`, in one JSON body
`{"code","text","details"}`; an `all` result where only some tiers failed is a 200 with the
error dictionaries in their slots. N adapters share `REST_PORT` through SO_REUSEPORT; the Linux
kernel balances connections across them (macOS semantics differ, so more than one adapter there
is demonstrative).

**Leader election.** The core TP records every RDB with its role, its end-of-day priority and
whether it has replayed (`.u.RDB_CONNECTIONS`); `tp-ext.q` makes that registry authoritative.
Nobody is leader at registration. Once an RDB's tplog replay has succeeded it announces
`.u.rdbReady`, and the TP settles the election (`.u.qs.elect`): the eligible RDBs are the alive,
ready ones with a non-null priority, ordered by priority, then procName shortlex (length then
name, so `RDB` < `RDB_0` < `RDB_9` < `RDB_10`), then handle. The first is promoted by setting
its `MAIN_FLAG` remotely and is handed the union of every HDB reload list the RDBs announced
(`.u.rdbHdbs`, after connect and after `.rdb.addHdb`), so its end of day reloads the core HDB and
every worker HDB. The sitting leader is displaced only by a candidate whose priority is
strictly lower (demoted before the newcomer is promoted; equal priority never flaps), so the
core `-role leader` RDB (priority 0) reclaims the role from a replica (100) when it returns, and
`restart.sh TP` re-derives the same leader from the same static configuration. Priorities:
role default (`leader` 0, `follower` 100, component roles null = never elected; with
intraday-writedown attached nobody is elected at all: the WDB is the saver), pinned by `-eodPriority n`, `RDB_EOD_PRIORITY_<procName>` or
`RDB_EOD_PRIORITY`. Every change bumps `tp_leader_epoch` and logs one line
(`Leader RDB: old -> new (priority p) epoch n reason r`); no eligible RDB at all is logged as `No eligible RDB`:
an error when a sitting leader was just lost (reason `close` / `saveFailed`), a warning while the stack
is still coming up (reason `register` / `ready`: nobody has finished its replay yet).

**Fenced end of day.** The TP's `.u.end` sends every RDB `(.u.endAs; date; isLeader)` (the RTE
and other subscribers keep the plain `.u.end`). The leader saves and confirms with
`(.u.eodAck; procName; date; ok)`; every other RDB holds the closing day's tables in memory
(`.rdb.held[date]`, new rows keep flowing into the emptied live tables) until the TP relays
`(.u.eodConfirmed; date)`. A leader that reports a failed save is demoted and marked not ready
(it stays out until it reconnects), and a leader that dies before confirming is caught by the
close hook; in both cases the next eligible RDB is promoted and told `(.u.endAs; date; 1b)`, and
it saves the day from its held snapshot. A save that is merely slow is never reissued (two
writers on one partition would corrupt it): after `RDB_EOD_ACK_TIMEOUT_MS` (default 300000)
the wait is an error and `tp_eod_unconfirmed` / `rdb_eod_unconfirmed`, and the followers keep
holding. The operator then confirms by hand (`.u.eodConfirmed[date]` on the holders, or
`.u.qs.resolveEod[date]` on the TP) or saves by hand (`.u.endAs[date;1b]` on one of them). An RDB
asked to save a day that closed before it connected (its replay was the next day's log)
refuses through `.rdb.eodPast` rather than write the new day under the old date. A failed save
on any RDB is an `END OF DAY SAVE FAILED` error with the row count, `.rdb.eodFailed` set
(metric `rdb_eod_failed`) and the rows kept (held under the date when fenced); the EOD hooks
still run.

## Composed with

- **intraday-writedown**: its hooks give every QP `-idbPort`, so the IDB is a third peer of
  each worker (the QP derives one peer per `-<tier>Port` in `.catalog.tiers`) and `all`
  through the router is keyed by all three tiers; and they give every replica `RDB_i`
  `-idbDir`, `-idbPort` and `rdb-query.q` through `-ext`, so a replica sheds on the WDB's cuts
  like the core RDB — a worker's `rdb` tier is the un-flushed tail, `all` counts every row
  once and the replica's memory is bounded like the core RDB's. In this composition the
  standalone WDB is the only saver (`.u.eodOwner` is `` `saver ``): no RDB is elected, promoted
  or demoted, every RDB registers with a null priority and refuses the leader action,
  `tp_leader_present` means "a saver is registered", and a day closed while the WDB is down
  is held (capped by `RDB_EOD_HOLD_MAX_MB`) by every RDB and rebuilt by the returning WDB from
  its staging and the day's TP log. `scale.sh up` registers the new `HDB_i` with the WDB
  (`.wdb.addHdb`). `tests/run_composition_e2e.py` proves it; the oracle composition
  (`tests/oracle/`) covers the routing.
- **query-api**: its entry points (`.api.query`, `.api.qsql`, `.api.meta`,
  `.api.compareWindows`) are registered with `.kxgw.addEntryPoint`, so a direct call of any of
  them rides the router; a client lambda that composes on one of them runs synchronously (see
  Component targets). The `--scaled` run of the query-api harness on 2026-11-05 left no
  "Synchronous .kxgw.query" warning in the GW log.
- **dual-mode / gpu**: their search targets are routed (`.kxgw.addRoutedTarget`), with
  `.qr.targetRequires` entries (`vectorCapable`, `cuvsCapable`) and `.qp.handlers` executors
  on the workers; `wait-ready.q -pred` waits for a capable worker. dual-mode registers
  `.api.searchVec`, `.api.searchTokens` and `.api.listIndexes` as entry points.
- **mcp**: every tool dispatches a registered entry point directly (`(".api.query"; params)`,
  never a wrapper lambda), so LLM traffic is deferred to the workers like any other client.
- **any component with a GW-local target** (`.kxgw.addTarget`): unchanged, the handler keeps
  running in the GW (see Component targets above).

## Trade-offs

- Leadership follows the TP registry, decided by static priorities: a returning `-role
  leader` RDB reclaims the role from the replica that was promoted (the replicas are read
  copies, the core RDB is the intended writer). Within one priority class the order is by
  name at the moment of the election (`RDB_0` before `RDB_1`), and a later-ready equal-priority
  RDB never displaces a sitting leader, so which replica leads after a TP restart depends on
  which replayed first — predictable only across classes. The election has no quorum: a
  partitioned TP cannot happen here (one TP, one registry), but a TP restart loses the
  pending end-of-day state, so a save in flight across a TP restart is confirmed by the
  leader's re-sent ack on reconnect or, failing that, by the operator.
- The fenced end of day costs memory on the followers: each holds the closing day until the
  leader confirms, so a slow save doubles a replica's footprint for its duration, and an
  unconfirmed day (reported after `RDB_EOD_ACK_TIMEOUT_MS`) is kept until the operator acts.
- A client message that computes on a `.kxgw.query` result cannot be made non-blocking: it is
  correct, runs synchronously on the GW and logs a warning. Compose with `.kxgw.queryThen` in
  a GW-local target or call an `.api.*` entry point instead.
- GW and QR are single processes: a GW restart fails in-flight requests (clients get an
  error, not a hang); a QR restart fails in-flight requests and the GW and workers reconnect
  within seconds.
- `REQ_TIMEOUT` should exceed `QUERY_TIMEOUT` so the database's own `-T` fires first and
  the worker stays usable; a worker killed mid-query is reaped by the GW timeout.
- Replicas do not shard: every RDB_i holds all of today and every HDB_i maps the whole
  history. Scaling adds execution capacity, not dataset capacity.
- With `REALTIME_PERSIST=0` the replicas miss the feed's first rows. `startup.sh` waits for the
  core RDB to subscribe before it starts the FH, but the replicas are launched by this
  component's `start` hook, after the feed, and there is no TP log to replay. With a TP log
  the replicas replay the gap and hold everything. Closing this means starting the replicas
  in `post_tp` and waiting with `ra_wait_subscribed`, which is not built.

## Testing

```bash
python3 components/query-scaling/tests/run_e2e.py
```

Runs core + this component with two workers on free ports, `MAX_QUEUE_DEPTH=1`,
`REQ_TIMEOUT=6` and `QUERY_TIMEOUT=4` (about two minutes): routing and `all` through the
workers, the core `api-test.q` end to end, replicas holding data, the REST adapter pool with
the core `rest-test.q`, bounded-queue rejection under four concurrent slow queries, the
database timeout surfacing as an error, GW request timeout when every worker dies mid-query,
relaunched workers re-registering with zero in-flight, QR and adapter restarts, `scale.sh`
up/down with the leader's EOD list widening, end of day reaching every worker HDB, and leader
election (Phase 7: killing the leader promotes exactly `RDB_0`; `restart.sh RDB` reclaims the
role by priority leaving exactly one leader; `MAIN_FLAG` on every RDB matches the registry;
`restart.sh TP` re-derives the same leader; the leader killed mid-save is replaced by `RDB_0`,
which saves the held day, and every HDB holds it; the next
end of day is saved once, reaches the core HDB and both worker HDBs, and no RDB logs
`END OF DAY SAVE FAILED`). 79 checks on 2026-11-05. Needs only the core.

```bash
python3 components/query-scaling/tests/run_routing_e2e.py          # [--core-only | --scaled-only]
```

Target routing through a live GW: the fixture GW extension `core/tests/fixtures/gw-local-target.q`
registers GW-local targets (one plain, ones that compose on a tier and on `all` with
`.kxgw.queryThen`, a two-step chain, one that composes onto another GW-local target, one whose
continuation signals, one that signals outright, a slow one, one that nests a plain
`.kxgw.query` as the safety net) and a routed target; `core/tests/fixtures/gw-local-target-test.q`
asserts that each gives the same reply under both strategies, that a client lambda composing
on `.kxgw.query` keeps its own value, and, scaled, that the GW keeps answering while a slow
handler's worker query is in flight and that no request row or per-message flag is left
behind. First with the core alone (55 checks), then with this component and two workers (62),
the composition in which a GW-local target used to come back `Unknown target` (audit,
2026-11-04). About two minutes.

```bash
python3 components/query-scaling/tests/run_lifecycle_e2e.py          # [--keep]
```

The launcher's scale rule and double-start guard with real stacks on the same directories:
`-m 2` then `-m 3` then no `-m` (the header, the processes verified, the leader RDB's
`-hdbPort` reload list and the topology record follow `-m` or the default, never the previous
run's record even after `scale.sh up` / `rest-up`); a second `startup.sh` on a live stack is
refused with exit 1 and leaves it intact; `monitor.sh status` and `scale.sh status` follow the
record of the running stack. About half a minute. Needs only the core. The q-free half of the
same contract (cycle detection, `-c deploy`, `-m` validation, relative `-e`, option order) is
`tests/test_launcher.py`, run by `python3 -m unittest discover -s tests`.

```bash
q tests/unit/run-unit.q -suite routing -q       # 100 assertions
q tests/unit/run-unit.q -suite failover -q      # the election and the fenced end of day on the TP
q tests/unit/run-unit.q -suite rdb-eod -q       # the RDB side (core suite): hold, confirm, saveHeld, priority
```

Unit suites, no stack. `routing-test.q` covers the replaced dispatch: the direct-call rule for
every message shape, GW-local handlers running in the GW without touching `QR_H`, routed
targets, tiers and `all` reaching the QR and suspending the client, `.kxgw.queryThen` single
steps and chains (worker error dictionaries reach the continuation, a signal in it resumes
the client with an error once, duplicate callbacks are ignored), the synchronous safety net
with its warning for nested, console and composing-lambda calls, and timeout, cancel, QR-loss
and client-gone cleanup. `failover-test.q` covers `tp-ext.q`: the election order, leadership
following readiness, the strict-priority preemption rule, stale rows superseded, promotion
with the union of announced HDB lists, the fenced `.u.end` / `.u.eodAck` / `.u.eodConfirmed`
protocol, the re-issue of an unconfirmed day to the next leader, the ack timeout, and the
orders of failure and return of the intraday-writedown composition (cases F2 and F4-F7 in the suite).

```bash
python3 components/query-scaling/tests/run_composition_e2e.py
```

Runs core + intraday-writedown + this component with one worker (`FLUSH_INTV_MIN=1`, five to
six minutes): the WDB is the one saver beside the election, the core RDB and the replica are
ineligible and both shed on its cuts, `all` through the router (atom and per-tier
dictionary forms) counts every row once after a flush, after an end of day and after a replica
restart, nobody is promoted while the WDB is down, an end of day closed without it is held by
the core RDB and the replica and closed complete by the returning WDB (its staging plus the
tail recovered from the TP log), and a `restart.sh TP` leaves nobody elected.

## Diagram

![query-scaling](../../arch/query-scaling.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c query-scaling -m 2`.
