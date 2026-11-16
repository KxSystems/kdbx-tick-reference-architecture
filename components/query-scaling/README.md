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
- **Leader failover.** With replicas present, the TP promotes a follower to own end of day
  when the leader RDB's connection drops, hands it every HDB reload list the RDBs announced,
  and keeps exactly one leader: a restarted `-role leader` RDB rejoins as a follower.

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
| RDB roles | one leader | leader + N followers; the TP registry keeps one leader: it promotes a follower on leader loss and registers a returning leader as a follower |
| Configuration | core settings | + `QR_PORT`, `REST_PORT`, `REST_GW_COUNT`, `PARALLEL_PORT_RANGE_START`, `REQ_TIMEOUT`, `MAX_QUEUE_DEPTH`; worker count from `-m` (default 1) at startup; `scale.sh` changes it on the running stack and records it, but the next start uses its own `-m` again |

## How it attaches

Nothing in `core/` is edited. `scripts/hooks.sh`:

- starts the **QR** before the core (`pre_core`) because the GW dials it at load;
- attaches `src/gw-ext.q` to the GW (`RA_EXT_GW`): reassigns `.kxgw.dispatch` and
  `.kxgw.dispatchThen`, installs `.z.pg` (the direct-call rule), `REQUESTS`, `.kxgw.callback`,
  `.kxgw.cancel`, the timeout sweep and QR reconnection; gives the GW `-qrPort -reqTimeout` and
  `GW_NO_REST=1`;
- attaches `src/tp-ext.q` to the TP: wraps `.u.regRDB` (one leader per stack), records the
  HDB lists the RDBs announce (`.u.rdbHdbs`), and puts `.u.failoverRDB` on the close hook chain;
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
worker's raw result in place of its own (`reports/2026-11-04-gw-routing-fix.md`).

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
Errors come back tagged `BUSY:`, `TIMEOUT:`, `UNAVAIL:`, `CANCEL:` or `QUERY:` in the HTTP 500
`details` so clients can tell what to retry. N adapters share `REST_PORT` through
SO_REUSEPORT; the Linux kernel balances connections across them (macOS semantics differ, so
more than one adapter there is demonstrative).

**Leader failover.** The core TP records every RDB and its leader flag; `tp-ext.q` makes that
registry authoritative. At registration an RDB that asks to be leader while an alive leader
exists is recorded as a follower, and the core RDB takes `MAIN_FLAG` from the flag the TP
recorded, so a restarted `-role leader` RDB rejoins as a follower and leadership moves only
when the leader's connection is lost. A follower is never promoted at registration (an
intraday-writedown RDB connecting late must not find a replica holding its role); with no
alive leader the next `-role leader` registration takes it. Every RDB announces its HDB
reload list to the TP (`.u.rdbHdbs`, after connect and after `.rdb.addHdb`). When the leader's
connection closes, `tp-ext.q` promotes the first alive follower in connection order by setting
its `MAIN_FLAG` and hands it the union of every announced list through `.rdb.addHdb`, so its
end of day reloads the core HDB and every worker HDB, not only its own. A failed save on any
RDB is an `END OF DAY SAVE FAILED` error with the row count, `.rdb.eodFailed` set (metric
`rdb_eod_failed`) and the rows kept in memory; the EOD hooks still run.

## Composed with

- **intraday-writedown**: its hooks give every QP `-idbPort`, so the IDB is a third peer of
  each worker (the QP derives one peer per `-<tier>Port` in `.catalog.tiers`) and `all`
  through the router is keyed by all three tiers; proven by the oracle composition
  (`tests/oracle/`). Replicas as chained RDBs that shed on the watermark remain future; see
  ARCHITECTURE.md §7 — until then a worker's `rdb` tier keeps the flushed rows, so `all`
  double counts `rdb` + `idb` after the first flush (query one tier at a time).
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

- Leadership follows the TP registry, not the `-role` flag: a returning `-role leader` RDB
  rejoins as a follower, so after a failover the replica that was promoted owns end of day
  until it is lost in turn. Which follower is promoted is the first alive one in connection
  order; RDB_0 and RDB_1 start together, so an operator cannot predict which replica it will
  be. Correctness does not depend on the choice (the promoted RDB holds the union of every
  announced HDB list), only predictability does; a stable order is an open design question
  (`reports/2026-11-05-e2e-verification.md`).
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
failover (Phase 7: killing the leader promotes a follower; `restart.sh RDB` rejoins as a
follower leaving exactly one leader; `MAIN_FLAG` on every RDB matches the registry; the next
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
q tests/unit/run-unit.q -suite failover -q      # 40 assertions
```

Unit suites, no stack. `routing-test.q` covers the replaced dispatch: the direct-call rule for
every message shape, GW-local handlers running in the GW without touching `QR_H`, routed
targets, tiers and `all` reaching the QR and suspending the client, `.kxgw.queryThen` single
steps and chains (worker error dictionaries reach the continuation, a signal in it resumes
the client with an error once, duplicate callbacks are ignored), the synchronous safety net
with its warning for nested, console and composing-lambda calls, and timeout, cancel, QR-loss
and client-gone cleanup. `failover-test.q` covers `tp-ext.q`'s registration wrapper (a second
leader is registered as a follower, a stale row is superseded), promotion of the first alive
follower with the union of announced HDB lists, a second failover, and the loud end-of-day
failure in `rdb.q`.

## Diagram

![query-scaling](../../arch/query-scaling.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c query-scaling -m 2`.
