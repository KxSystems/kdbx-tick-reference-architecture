# <Component name>

One paragraph: what this component adds to the core tick architecture and the problem it
solves.

## Value to the system

Written for a reader deciding whether to attach this component. What changes for them, what
it costs (processes, memory, I/O, configuration), and when they should not attach it.

## What it adds

| | Core alone | With this component |
| --- | --- | --- |
| Processes | | |
| Query tiers | | |
| Runtime directories | | |
| Configuration | | |

## How it attaches

- Core processes extended, and through which hooks (`.hooks.pc`, `.timer.funcs`, `.u.hooks.*`,
  `.rdb.hooks.*` / `-role` / `.rdb.eodPriority` / `.rdb.eod` (the leader action only; a role
  that only clears calls `.rdb.eodClear`) / `.rdb.eodPast` / `.rdb.fillPartitions`,
  `.hdb.hooks.*` / `.hdb.capabilities`,
  `.kxgw.addTier` / `.kxgw.addTarget` / `.kxgw.addRoutedTarget` (+ `.qp.handlers` for the
  workers) / `.kxgw.queryThen` / `.kxgw.addEntryPoint` / `.kxgw.dispatch`, `.catalog.addTier` /
  `.catalog.validators`). The full list and the rules are in
  [CONTRIBUTING.md](../../CONTRIBUTING.md).
- Processes launched, in order relative to the core. A process of your own that subscribes to
  the tickerplant is built on the shared helper `core/utils/sub.q` (`.sub.add` with a handler,
  a replay mode and `onEnd`): `src/subscriber.q` in this template is the commented example,
  CONTRIBUTING.md §2.5 the rules.
- Environment variables (`component.env`).

```bash
./core/scripts/startup.sh -e .env -c <name>
```

A GW extension (`src/gw-ext.q`, attached with `ra_add_ext GW "$DIR/src/gw-ext.q"` in
`scripts/hooks.sh`) registers each of its targets in one of two ways:

```q
// GW-LOCAL: the handler is the implementation and runs in the GW under every dispatch
// strategy (the core's synchronous GW and query-scaling's deferred GW alike).
.kxgw.addTarget[`myStatus; {[params] `proc`tiers!(`$.ra.procName; .kxgw.tiers[])}];

// GW-LOCAL composing on a tier result: .kxgw.queryThen runs the continuation when the result
// is in and its value is the reply. Synchronous with the core alone; under query-scaling the
// client is suspended, the worker runs the query and the GW keeps serving. A plain nested
// .kxgw.query still works but runs synchronously on the GW (blocks it, bypasses the workers,
// logs a warning).
.kxgw.addTarget[`myCount; {[p] .kxgw.queryThen[`rdb; "count t"; {[n] `n`at!(n;.z.p)}]}];

// An API function whose return value IS the .kxgw.query result it ends in is an entry point:
// register it so query-scaling may suspend a direct call of it (anything else is evaluated
// synchronously so a composing client never receives the raw worker result). It never signals
// to the client: a validation failure is RETURNED as `error`msg!(text;"") — trap the body
// (with query-api loaded, .api.i.guard is that trap) and let only the helpers signal.
.my.api:{[params] .[.my.i.api; enlist params; {[e] `error`msg!(e;"")}]};
.my.i.api:{[params] if[not 99h=type params; '"params must be a dict"]; .kxgw.query[`rdb; (`.my.build; params)]};
.kxgw.addEntryPoint[`.my.api];

// ROUTED: with the core alone the handler runs (an HDB-side call here); with query-scaling the
// GW sends the target to a worker instead, so also ship src/qp-ext.q (RA_EXT_QP_i) with
//   .qp.handlers[`mySearch]:{[reqID;params] .qp.execSingle[reqID; (`.hdb.mySearch; params); `hdb]};
// and, when only some workers can serve it, a .qr.targetRequires rule in src/qr-ext.q.
.kxgw.addRoutedTarget[`mySearch; {[params] .kxgw.i.one[`hdb; (`.hdb.mySearch; params)]}];
```

## Mechanics

How it works, in enough depth to operate and debug it.

## Composed with

What changes when this component is combined with each other component (or "no
interaction").

## Trade-offs

Benefits, costs, failure modes, and when to pick it.

## Testing

```bash
python3 components/<name>/tests/run_e2e.py
```

What the suite covers and what it needs (core + declared dependencies only).

## Diagram

![<name>](../../arch/<name>.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c <name>` (see `arch/compose.py` for the fragment format).
