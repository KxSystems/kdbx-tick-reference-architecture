// tests/unit/tp-reconnect-test.q — the fast TP reconnect cadence of core/src/rdb.q and
// core/src/rte.q (B6 mitigation): the housekeeping period (\t) drops to TP_RECONNECT_MS while
// the TP handle is lost and is restored on reconnect; a period of 0 or one already at or below
// the cadence is left alone; arming and restoring are idempotent; TP_RECONNECT_MS is parsed
// with its default and floor. The helpers come through .ut.loadDefs; the logger records.
// Run through: q tests/unit/run-unit.q -suite tp-reconnect -q
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x};
msg:{[x] $[10h=type x; x; 0h=type x; first x; ""]};
logged:{[pat] any .ut.like[;pat] each msg each LOGS};        / .ut.like: `like` rejects a*b*c
saved:system"t";

// ── rdb.q ─────────────────────────────────────────────────────────────────
.ut.feature "rdb.q: TP_RECONNECT_MS";
setenv[`TP_RECONNECT_MS; ""];
.ut.loadDefs["core/src/rdb.q"; `.rdb.tpReconnectMs`.rdb.i.tpTimerSaved`.rdb.i.tpFastOn`.rdb.i.tpFastOff`.rdb.tpFastReconnect];
.ut.match["unset -> 2000 ms"; {.rdb.tpReconnectMs}; 2000];
.ut.match["a value is honoured"; {setenv[`TP_RECONNECT_MS; "5000"]; .ut.loadDefs["core/src/rdb.q"; `.rdb.tpReconnectMs]; .rdb.tpReconnectMs}; 5000];
.ut.match["floored at 250 ms"; {setenv[`TP_RECONNECT_MS; "10"]; .ut.loadDefs["core/src/rdb.q"; `.rdb.tpReconnectMs]; .rdb.tpReconnectMs}; 250];
.ut.match["garbage -> the default"; {setenv[`TP_RECONNECT_MS; "abc"]; .ut.loadDefs["core/src/rdb.q"; `.rdb.tpReconnectMs]; .rdb.tpReconnectMs}; 2000];
setenv[`TP_RECONNECT_MS; ""];

.ut.feature "rdb.q: fast cadence on disconnect, restored on reconnect";
system"t 60000";
.ut.false["not armed at start"; {.rdb.tpFastReconnect[]}];
.ut.match["arming lowers the period to the cadence and remembers the old one"; {.rdb.i.tpFastOn[]; (system"t"; .rdb.i.tpTimerSaved; .rdb.tpFastReconnect[])}; (2000i; 60000i; 1b)];
.ut.true["and says so"; {logged "TP down: reconnecting every %d ms*"}];
.ut.match["arming again is a no-op (the saved period is not overwritten by the fast one)"; {.rdb.i.tpFastOn[]; (system"t"; .rdb.i.tpTimerSaved)}; (2000i; 60000i)];
.ut.match["restoring puts the old period back"; {.rdb.i.tpFastOff[]; (system"t"; .rdb.tpFastReconnect[])}; (60000i; 0b)];
.ut.true["and says so"; {logged "TP back: housekeeping period restored to %d ms"}];
.ut.match["restoring again is a no-op"; {.rdb.i.tpFastOff[]; system"t"}; 60000i];
.ut.match["a timer that is off (0) is left alone"; {system"t 0"; .rdb.i.tpFastOn[]; (system"t"; .rdb.tpFastReconnect[])}; (0i; 0b)];
.ut.match["a period already at or below the cadence is left alone"; {system"t 1000"; .rdb.i.tpFastOn[]; (system"t"; .rdb.tpFastReconnect[])}; (1000i; 0b)];
.ut.match["an extension's longer period (the writedown's 5 min) is lowered and restored"; {system"t 300000"; .rdb.i.tpFastOn[]; a:system"t"; .rdb.i.tpFastOff[]; (a; system"t")}; (2000i; 300000i)];
// the timer entry: null handle -> arm + try; a successful connect restores
.rdb.connectTP:{[] CONNECTED};
reconnect:{[] if[null TP_H; .rdb.i.tpFastOn[]; if[.rdb.connectTP[]; .rdb.i.tpFastOff[]]]};
.ut.match["the reconnect entry arms while the TP stays down"; {system"t 60000"; TP_H::0N; CONNECTED::0b; reconnect[]; reconnect[]; (system"t"; .rdb.tpFastReconnect[])}; (2000i; 1b)];
.ut.match["and restores once the connect succeeds"; {CONNECTED::1b; reconnect[]; (system"t"; .rdb.tpFastReconnect[])}; (60000i; 0b)];
.ut.match["a live handle leaves the timer alone"; {TP_H::5i; CONNECTED::0b; reconnect[]; (system"t"; .rdb.tpFastReconnect[])}; (60000i; 0b)];

// ── rte.q (same scheme, its own namespace) ───────────────────────────────
.ut.feature "rte.q: fast cadence on disconnect, restored on reconnect";
.ut.loadDefs["core/src/rte.q"; `.rte.tpReconnectMs`.rte.i.tpTimerSaved`.rte.i.tpFastOn`.rte.i.tpFastOff`.rte.tpFastReconnect];
.ut.match["unset -> 2000 ms"; {.rte.tpReconnectMs}; 2000];
.ut.match["arming lowers the period and remembers the old one"; {system"t 60000"; .rte.i.tpFastOn[]; (system"t"; .rte.i.tpTimerSaved; .rte.tpFastReconnect[])}; (2000i; 60000i; 1b)];
.ut.true["the RTE message names the residual gap (raw rows published meanwhile are not enriched)"; {logged "TP down: reconnecting every %d ms*raw rows published meanwhile are not enriched"}];
.ut.match["restoring puts the old period back"; {.rte.i.tpFastOff[]; (system"t"; .rte.tpFastReconnect[])}; (60000i; 0b)];
.ut.match["the two processes' state is independent"; {.rdb.i.tpFastOn[]; r:(.rdb.tpFastReconnect[]; .rte.tpFastReconnect[]); .rdb.i.tpFastOff[]; r}; (1b; 0b)];

system"t ",string saved;
