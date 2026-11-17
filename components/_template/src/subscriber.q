// components/<name>/src/subscriber.q — a stateful process that subscribes to the tickerplant
// through the shared helper (core/utils/sub.q, core 1.4.0). Commented example: copy it,
// uncomment, rename `.alerts` to your namespace, and launch it from scripts/hooks.sh with
//   launch_q ALERTS "$RA_HOME/components/<name>/src/subscriber.q" -p "$ALERTS_PORT" -tpPort "$TICK_PORT" -schemaDir "$SCHEMA_DIR"
// (see CONTRIBUTING.md §2.5 and §4; core/tests/fixtures/sub-fixture.q is the same thing with
// the test's bookkeeping, proven against the RDB by core/tests/run_sub_e2e.py).
//
// // Every core and component process starts the same way: main.q gives you CLI_ARGS, logging,
// // the timer and hook chains, .tls.dial, metrics, the catalog and the subscriber helper.
// .ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
// system"l ",.ra.i.core,"/utils/main.q";
// .log.info["Initializing ALERTS"];
//
// // The tables the handler inserts into: the shared schemas (and your own directory appended to
// // SCHEMA_DIR by the env hook). The helper's default reset empties the SUBSCRIBED tables before
// // a replay; derived state of your own (thresholds, running aggregates) needs your reset below.
// .main.loadDir["Schema"; first CLI_ARGS`schemaDir];
// .alerts.thresholds:(`symbol$())!`float$();
// .alerts.fired:([] time:`timespan$(); sym:`symbol$(); consumption:`float$(); threshold:`float$());
//
// // The handler: rows arrive as a TABLE, live and replayed alike (replayed rows are already
// // sym-filtered and reshaped). Keep it idempotent per message; a signal is logged and counted
// // (sub_bad_rows_total), never fatal.
// .alerts.upd:{[t;x]
//     t insert x;
//     hot:select from x where consumption>.alerts.thresholds sym;
//     if[count hot; `.alerts.fired insert select time, sym, consumption, threshold:.alerts.thresholds sym from hot];
//  };
//
// // Your reset runs before every replay (first connect, a reconnect during the day, a restart):
// // clear everything the replay rebuilds, so a reconnect never double counts.
// .alerts.reset:{[] energy::0#energy; .alerts.fired::0#.alerts.fired};
//
// // End of day: the TP's `.u.end[date]` reaches you here (never assign .u.end yourself).
// .alerts.rollDay:{[d] .log.info[("ALERTS: end of day %s, %d alert(s) fired"; string d; count .alerts.fired)]; .alerts.reset[]};
//
// // One subscription named `tp. Defaults: -tpHost/-tpPort, replay `log (the day's TP log is
// // replayed up to the message count captured at subscribe time, then live rows follow; on a
// // -noPersist TP the replay is skipped and .sub.status[] says "no tplog"), 10 connect attempts
// // with backoff, then the shared reconnect timer. Options: host, port, tables, syms (symbols or
// // a table!syms dictionary), handler, replay (`log`none`custom), replayFn, reset, onEnd,
// // onConnect, onDisconnect, required, maxRetries, connect.
// .sub.add[`tp; `tables`syms`handler`reset`onEnd!(enlist `energy; `; .alerts.upd; .alerts.reset; .alerts.rollDay)];
//
// // A GW target to read the state (see README.md "How it attaches"): on the GW extension,
// // .kxgw.addTarget[`alerts; {[p] h:hopen .tls.dial[.cli.host`alertsHost; first CLI_ARGS`alertsPort]; r:h ".alerts.fired"; hclose h; r}];
//
// // The reconnect runs on the shared timer: set the period (or arm .sub.fastOn[] after setting
// // it when the first connect failed), then you are done. .sub.status[] is the operator's view.
// .ra.extend[];
// if[not system"t"; system"t 60000"];
// if[null .sub.h`tp; .sub.fastOn[]];
// .log.info[("ALERTS initialized on port [%s]; subscription: %s"; `long$first system"p"; .Q.s1 .sub.status[]`tp)];
