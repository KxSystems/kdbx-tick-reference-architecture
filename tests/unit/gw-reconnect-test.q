// tests/unit/gw-reconnect-test.q — core/src/gw.q: the GW_RECONNECT_MS reconnect cadence (N4).
//
// Loads the core GW standalone exactly as gw-dispatch-test.q does (-noRest 1, tier ports nobody
// listens on, so both tiers start down) and drives .kxgw.reconnect with .kxgw.tryConnect stubbed
// to register fake handles on demand: the period drops to the cadence while a tier is down and
// is restored once every tier is back; the .z.pc hook re-arms it; dead rows are reaped; a period
// that is off or already at or below the cadence is left alone; GW_RECONNECT_MS is parsed with
// its default and floor. No stack.
// Run through: q tests/unit/run-unit.q -suite gw-reconnect -q
// @args -noRest 1 -rdbPort 1 -hdbPort 2 -analyticsDir samples/analytics
home:$[count h:getenv`RA_HOME; h; first system"pwd"];
setenv[`RA_EXT_GW; ""];                          / a developer's shell must not attach anything
setenv[`GW_RECONNECT_MS; ""];
system"l ",home,"/core/src/gw.q";
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x};
msg:{[x] $[10h=type x; x; 0h=type x; first x; ""]};
logged:{[pat] any .ut.like[;pat] each msg each LOGS};

.ut.feature "GW_RECONNECT_MS";
.ut.match["unset -> 5000 ms"; {.kxgw.reconnectMs}; 5000];
.ut.match["a value is honoured"; {setenv[`GW_RECONNECT_MS; "2000"]; .ut.loadDefs["core/src/gw.q"; `.kxgw.reconnectMs]; .kxgw.reconnectMs}; 2000];
.ut.match["floored at 250 ms"; {setenv[`GW_RECONNECT_MS; "10"]; .ut.loadDefs["core/src/gw.q"; `.kxgw.reconnectMs]; .kxgw.reconnectMs}; 250];
.ut.match["garbage -> the default"; {setenv[`GW_RECONNECT_MS; "abc"]; .ut.loadDefs["core/src/gw.q"; `.kxgw.reconnectMs]; .kxgw.reconnectMs}; 5000];
.ut.match["empty -> the default"; {setenv[`GW_RECONNECT_MS; ""]; .ut.loadDefs["core/src/gw.q"; `.kxgw.reconnectMs]; .kxgw.reconnectMs}; 5000];

.ut.feature "a GW started ahead of its databases";
.ut.match["both tiers are down (nothing listens on the tier ports)"; {.kxgw.down[]}; `rdb`hdb];
.ut.true["the reconnect cadence is armed at the end of the load, not left to the first 60 s tick"; {.kxgw.fastReconnect[]}];
.ut.match["the timer runs at the cadence and remembers the 60 s period"; {(system"t"; .kxgw.i.timerSaved)}; (5000i; 60000i)];
.ut.true["the reconnect function is a timer entry"; {`reconnect in key .timer.funcs}];

.ut.feature ".kxgw.reconnect: arm while down, restore when every tier is back";
// the connect stub registers a fake alive handle for the tiers named in UP
UP:`symbol$();
HANDLE:100i;
.kxgw.tryConnect:{[label;hosts;ports] t:`$lower -1_label; if[t in UP; HANDLE+:1i; `CONNECTIONS upsert (HANDLE; `$label,"1"; 1b)]};
.ut.match["nothing comes up: still down, still at the cadence"; {.kxgw.reconnect[]; (.kxgw.down[]; system"t"; .kxgw.fastReconnect[])}; (`rdb`hdb; 5000i; 1b)];
.ut.match["the RDB comes back: hdb still down, still at the cadence"; {UP::enlist `rdb; .kxgw.reconnect[]; (.kxgw.down[]; system"t"; .kxgw.fastReconnect[])}; (enlist `hdb; 5000i; 1b)];
.ut.match["only the down tier is retried (the live RDB is not reconnected again)"; {UP::`rdb`hdb; .kxgw.reconnect[]; exec proc from CONNECTIONS where alive}; `RDB_1`HDB_1];
.ut.match["every tier back: the 60 s period is restored and the flag drops"; {(.kxgw.down[]; system"t"; .kxgw.fastReconnect[]; .kxgw.i.timerSaved)}; (`symbol$(); 60000i; 0b; 0N)];
.ut.true["and says so"; {logged "Every tier back: housekeeping period restored to %d ms"}];
.ut.match["a tick with every tier alive changes nothing"; {.kxgw.reconnect[]; (system"t"; .kxgw.fastReconnect[]; count CONNECTIONS)}; (60000i; 0b; 2)];

.ut.feature "the .z.pc hook: a lost handle re-arms the cadence";
LOGS:();
hdbH:first exec handle from CONNECTIONS where proc=`HDB_1;
.ut.match["the hook marks the handle dead and lowers the period at once"; {.hooks.pc[`gwConnections] hdbH; (exec alive from CONNECTIONS where proc=`HDB_1; system"t"; .kxgw.fastReconnect[])}; (enlist 0b; 5000i; 1b)];
.ut.true["the loss is logged"; {logged "Lost connection to DB process*"}];
.ut.true["and so is the cadence"; {logged "Tier down: reconnecting every %d ms*"}];
.ut.match["the hdb tier is down, the rdb tier is not"; {.kxgw.down[]}; enlist `hdb];
.ut.match["a handle the GW does not track is ignored"; {n:count CONNECTIONS; .hooks.pc[`gwConnections] 999i; (count CONNECTIONS; .kxgw.down[])}; (2; enlist `hdb)];
.ut.match["the next tick reaps the dead row, reconnects and restores the period"; {.kxgw.reconnect[]; (exec proc from CONNECTIONS; system"t"; .kxgw.fastReconnect[])}; (`RDB_1`HDB_1; 60000i; 0b)];
.ut.false["the dead handle is gone"; {hdbH in exec handle from CONNECTIONS}];

.ut.feature "arming is idempotent and leaves a short or off period alone";
.ut.match["arming twice does not overwrite the saved period with the cadence"; {.kxgw.i.fastOn[]; .kxgw.i.fastOn[]; r:(system"t"; .kxgw.i.timerSaved); .kxgw.i.fastOff[]; r}; (5000i; 60000i)];
.ut.match["restoring twice is a no-op"; {.kxgw.i.fastOff[]; (system"t"; .kxgw.fastReconnect[])}; (60000i; 0b)];
.ut.match["a timer that is off (0) is left alone"; {system"t 0"; .kxgw.i.fastOn[]; r:(system"t"; .kxgw.fastReconnect[]); system"t 60000"; r}; (0i; 0b)];
.ut.match["a period already at or below the cadence (query-scaling's 1 s sweep) is left alone"; {system"t 1000"; .kxgw.i.fastOn[]; r:(system"t"; .kxgw.fastReconnect[]); system"t 60000"; r}; (1000i; 0b)];
.ut.match["a longer period is lowered and restored"; {system"t 300000"; .kxgw.i.fastOn[]; a:system"t"; .kxgw.i.fastOff[]; r:(a; system"t"); system"t 60000"; r}; (5000i; 300000i)];
.ut.match["the reconnect path under a 1 s period: tiers reconnect, the period is untouched"; {system"t 1000"; .hooks.pc[`gwConnections] first exec handle from CONNECTIONS where proc=`RDB_1; a:(.kxgw.down[]; system"t"); .kxgw.reconnect[]; r:(a; .kxgw.down[]; system"t"); system"t 60000"; r}; ((enlist `rdb; 1000i); `symbol$(); 1000i)];
