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

- **The gateway never blocks.** A request is handed to the router asynchronously and the
  client's response is suspended with q deferred sync (`-30!`); the GW keeps serving while
  the worker runs the query.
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
  when the leader RDB's connection drops.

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
| RDB roles | one leader | leader + N followers; TP promotes a follower on leader loss |
| Configuration | core settings | + `QR_PORT`, `REST_PORT`, `REST_GW_COUNT`, `PARALLEL_PORT_RANGE_START`, `REQ_TIMEOUT`, `MAX_QUEUE_DEPTH`; worker count from `-m` |

## How it attaches

Nothing in `core/` is edited. `scripts/hooks.sh`:

- starts the **QR** before the core (`pre_core`) because the GW dials it at load;
- attaches `src/gw-ext.q` to the GW (`RA_EXT_GW`): reassigns `.kxgw.dispatch`, installs
  `REQUESTS`, `.kxgw.callback`, `.kxgw.cancel`, the timeout sweep and QR reconnection; gives
  the GW `-qrPort -reqTimeout` and `GW_NO_REST=1`;
- attaches `src/tp-ext.q` to the TP: `.u.failoverRDB` on the close hook chain;
- widens the leader RDB's `-hdbPort` list (`RDB_HDB_PORTS`) with every worker HDB so the core's
  end-of-day reload reaches them;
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
`REQ_TIMEOUT`, or a QR disconnect each resolve the suspended handle with an error.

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
result has the same shape and per-tier error slots as the core GW. Component targets (search,
say) register executors in `.qp.handlers`. Every tick the QP re-probes its HDB's
`.hdb.capabilityFlags[]` and re-registers when they change.

**REST adapters.** Each adapter loads the same analytics files the core GW does and calls
`.restgw.query`, a synchronous q-IPC call to the GW that blocks until the worker answers.
Errors come back tagged `BUSY:`, `TIMEOUT:`, `UNAVAIL:`, `CANCEL:` or `QUERY:` in the HTTP 500
`details` so clients can tell what to retry. N adapters share `REST_PORT` through
SO_REUSEPORT; the Linux kernel balances connections across them (macOS semantics differ, so
more than one adapter there is demonstrative).

**Leader failover.** The core TP already records every RDB and its leader flag. When the
leader's connection closes, `tp-ext.q` promotes the first alive follower by setting its
`MAIN_FLAG`, so end of day still has an owner.

## Composed with

- **intraday-writedown**: its hooks give every QP `-idbPort`, so the IDB is a third peer of
  each worker (the QP derives one peer per `-<tier>Port` in `.catalog.tiers`) and `all`
  through the router is keyed by all three tiers; proven by the oracle composition
  (`tests/oracle/`). Replicas as chained RDBs that shed on the watermark remain future; see
  ARCHITECTURE.md §7 — until then a worker's `rdb` tier keeps the flushed rows, so `all`
  double counts `rdb` + `idb` after the first flush (query one tier at a time).
- **query-api**: the structured API ends in `.kxgw.query`, so it rides the router unchanged.
- **dual-mode / gpu**: register `.qr.targetRequires` entries (`vectorCapable`,
  `cuvsCapable`) and `.qp.handlers` for the search targets; `wait-ready.q -pred` waits for a
  capable worker.

## Trade-offs

- Leader failover promotes a follower, but a restart of the original leader registers it as
  leader again while the promoted follower keeps `MAIN_FLAG`; both save the same partition at
  end of day (last write wins). Restart the promoted follower after bringing the leader back,
  or treat the promotion as a bridge until the next maintenance window.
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
failover. Needs only the core.

## Diagram

![query-scaling](../../arch/query-scaling.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c query-scaling -m 2`.
