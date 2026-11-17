// tests/unit/sub-test.q — core/utils/sub.q, the shared tickerplant subscriber: option
// validation, the sym-union rule, the state machine (connect, retries, handshake failure,
// disconnect, the reconnect timer and the fast cadence), routing to two handlers by handle and
// to a process's own root upd, reset before replay, replay from a fixture TP log written here
// (the .u.i cap, the sym filter, a bad row, a missing log, a -noPersist TP, a corrupt tail, a
// custom replay), the chained .u.end and the .sub.status[] shape. The wire is stubbed at the
// helper's seams: .sub.i.open / .sub.i.close (hopen and hclose are keywords, not assignable),
// .sub.i.send (the one synchronous send) and .sub.i.from (.z.w); .tls.dial is the real one.
// Run through: q tests/unit/run-unit.q -suite sub -q
CLI_ARGS:(`procName`tpPort)!(enlist "UT_SUB"; enlist "5010");
LOGS:(); ERRS:(); WARNS:();
.log.info:{[x] LOGS,:enlist x}; .log.debug:{[x]};
.log.warn:{[x] LOGS,:enlist x; WARNS,:enlist x}; .log.error:{[x] LOGS,:enlist x; ERRS,:enlist x};
.ra.fatal:{[m] '"fatal: ",m};
setenv[`TLS_MODE;""]; setenv[`TLS_HOST;""]; setenv[`METRICS_ENABLED;""]; setenv[`METRICS_PREFIX;""]; setenv[`TP_RECONNECT_MS;""];
system"l ",.ut.home,"/core/utils/timer.q";
system"l ",.ut.home,"/core/utils/hooks.q";
system"l ",.ut.home,"/core/utils/tls.q";
system"l ",.ut.home,"/core/utils/metrics.q";
system"l ",.ut.home,"/core/utils/sub.q";
msg:{[x] $[10h=type x; x; 0h=type x; first x; ""]};
logged:{[pat] any .ut.like[;pat] each msg each LOGS};
warned:{[pat] any .ut.like[;pat] each msg each WARNS};
errored:{[pat] any .ut.like[;pat] each msg each ERRS};
// the argument list of the first log entry whose format matches
logArgs:{[pat] 1_first LOGS where .ut.like[;pat] each msg each LOGS};
saved:system"t";

// ── the fake tickerplant wire ────────────────────────────────────────────
energy:([] time:`timespan$(); sym:`symbol$(); v:`float$());
weather:([] time:`timespan$(); sym:`symbol$(); temp:`float$());
TPUP:1b; TPI:0; TPL:(::); TPT:`energy`weather; TPSUBS:(); HSFAIL:""; NEXTH:100i; OPENS:(); CLOSED:(); W:0i;
.sub.i.open:{[t] OPENS,:t; if[not TPUP; '"hop: Connection refused"]; NEXTH+:1i; NEXTH};
.sub.i.close:{[h] CLOSED,:h};
.sub.i.send:{[h;m]
    $[.sub.i.handshake~first m; [if[count HSFAIL; 'HSFAIL]; TPSUBS,:m 1; ((TPI;TPL); .z.d; TPT)];
      `.u.sub~first m; [TPSUBS,:enlist 1_m; (m 1; ())];
      '"unexpected message"]};
.sub.i.from:{W};
reset:{[] .sub.subs::(`symbol$())!(); .sub.i.prevUpd::(::); .sub.i.prevEnd::(::); .sub.i.unhandled::`symbol$();
    TPUP::1b; TPI::0; TPL::(::); TPSUBS::(); HSFAIL::""; OPENS::(); CLOSED::(); W::0i; NEXTH::100i; LOGS::(); ERRS::(); WARNS::();
    @[`.;`upd;:;.sub.i.router]; .u.end:.sub.i.endRouter; .sub.i.timerSaved::0N; system"t 0";
    energy::0#energy; weather::0#weather};
A:(); B:(); updA:{[t;x] A,:enlist (t;x)}; updB:{[t;x] B,:enlist (t;x)};
quiet:`connect`replay!(0b;`none);                 / register only, no replay: the default for most cases

// ── option validation ────────────────────────────────────────────────────
.ut.feature ".sub.add: option validation";
reset[];
.ut.err["the name must be a symbol"; {.sub.add["tp"; quiet]}; "sub: name must be a symbol"];
.ut.err["the options must be a dictionary"; {.sub.add[`tp; 1 2]}; "sub: options must be a dictionary"];
.ut.err["an unknown option is rejected by name"; {.sub.add[`tp; quiet,(enlist `bogus)!enlist 1]}; "sub: unknown option(s): bogus"];
.ut.err["tables must be symbols"; {.sub.add[`tp; quiet,(enlist `tables)!enlist "energy"]}; "sub: tables must be symbols"];
.ut.err["syms must be symbols or a table!syms dictionary"; {.sub.add[`tp; quiet,(enlist `syms)!enlist 1 2]}; "sub: syms must be symbols*"];
.ut.err["the handler must be a function"; {.sub.add[`tp; quiet,(enlist `handler)!enlist `notafn]}; "sub: handler must be a function"];
.ut.err["replay must be none, log or custom"; {.sub.add[`tp; `connect`replay!(0b;`snapshot)]}; "sub: replay must be one of none, log, custom"];
.ut.err["a custom replay needs replayFn"; {.sub.add[`tp; `connect`replay!(0b;`custom)]}; "sub: a custom replay needs replayFn*"];
.ut.err["required must be a boolean"; {.sub.add[`tp; quiet,(enlist `required)!enlist 1]}; "sub: required must be a boolean"];
.ut.err["maxRetries must be a positive integer"; {.sub.add[`tp; quiet,(enlist `maxRetries)!enlist 0]}; "sub: maxRetries must be a positive integer"];
.ut.err["no port anywhere is an error"; {saveArgs:CLI_ARGS; CLI_ARGS::(enlist `procName)!enlist enlist "UT_SUB"; r:.[.sub.add; (`tp; quiet); {CLI_ARGS::x; 'y}[saveArgs]]; CLI_ARGS::saveArgs; r}; "sub: no port*"];
.ut.match["a bad add leaves no subscription behind"; {key .sub.subs}; `symbol$()];
.ut.match["defaults: -tpHost (localhost), -tpPort, every table, every sym, replay log, 10 retries, not required";
    {.sub.add[`tp; (enlist `connect)!enlist 0b]; r:.sub.subs`tp; .sub.remove`tp; (r`host; r`port; r`syms; r`replay; r`maxRetries; r`required; r`state)};
    ("localhost"; "5010"; (enlist `)!enlist `; `log; 10; 0b; `connecting)];
.ut.match["host and port accept symbols and integers"; {.sub.add[`tp; quiet,`host`port!(`tp0; 6010)]; r:.sub.subs`tp; .sub.remove`tp; (r`host; r`port)}; ("tp0"; "6010")];
.ut.match["tables with one sym list: the list applies to every table, deduplicated"; {.sub.add[`tp; quiet,`tables`syms!(`energy`weather`energy; `B`A`B)]; r:.sub.subs[`tp;`syms]; .sub.remove`tp; r}; `energy`weather!(`B`A;`B`A)];
.ut.match["a syms dictionary is taken per table and ` absorbs a list"; {.sub.add[`tp; quiet,(enlist `syms)!enlist `energy`weather!(`A`B; `C`)]; r:.sub.subs[`tp;`syms]; .sub.remove`tp; r}; `energy`weather!(`A`B;`)];
.ut.match["tables listed beside a syms dictionary get ` (all)"; {.sub.add[`tp; quiet,`tables`syms!(`weather; (enlist `energy)!enlist `A)]; r:.sub.subs[`tp;`syms]; .sub.remove`tp; r}; `energy`weather!(enlist `A;`)];
.ut.match["an empty tables list subscribes to nothing until extended (the RTE registers its tables later)"; {.sub.add[`tp; `tables`replay!(`symbol$(); `none)]; a:TPSUBS; .sub.extend[`tp; `energyRaw; `]; .sub.subs[`tp;`armed]:1b; .sub.reconnect`tp; r:(a; TPSUBS; .sub.status[][`tp;`tables]); .sub.remove`tp; r}; ((); 2#enlist (`energyRaw;`); enlist `energyRaw)];
.ut.err["the same name twice is refused"; {.sub.add[`tp; quiet]; r:.[.sub.add; (`tp; quiet); {.sub.remove`tp; 'x}]; .sub.remove`tp; r}; "sub: subscription already exists: tp"];
.ut.match[".sub.add returns the name"; {r:.sub.add[`tp; quiet]; .sub.remove`tp; r}; `tp];

// ── the sym-union rule ───────────────────────────────────────────────────
.ut.feature "the sym-union rule (.rte.addSubscription semantics)";
.ut.match["nothing yet + a list -> the list"; {.sub.i.union[`symbol$(); `A`B]}; `A`B];
.ut.match["lists merge distinct, first occurrence order"; {.sub.i.union[`A; `B`A`C]}; `A`B`C];
.ut.match["` already there absorbs a list"; {.sub.i.union[`; `A`B]}; `];
.ut.match["` added absorbs the current list"; {.sub.i.union[`A`B; `]}; `];
.ut.match["the result for ` is the ATOM the TP's .u.sel tests with ~"; {type .sub.i.union[`A; `]}; -11h];
.ut.match[".sub.extend merges into the table's set and returns it"; {reset[]; .sub.add[`tp; quiet,`tables`syms!(`energy; `A)]; m:.sub.extend[`tp; `energy; `B`A]; r:(m; .sub.subs[`tp;`syms]); .sub.remove`tp; r}; (`A`B; (enlist `energy)!enlist `A`B)];
.ut.match["a new table joins the map"; {reset[]; .sub.add[`tp; quiet,`tables`syms!(`energy; `A)]; .sub.extend[`tp; `weather; `]; r:.sub.subs[`tp;`syms]; .sub.remove`tp; r}; `energy`weather!(enlist `A;`)];
.ut.err["extend of an unknown subscription signals"; {reset[]; .sub.extend[`nope; `energy; `]}; "sub: unknown subscription: nope"];
.ut.err["extend checks the sym type"; {reset[]; .sub.add[`tp; quiet]; r:.[.sub.extend; (`tp;`energy;"A"); {.sub.remove`tp; 'x}]; r}; "sub: syms must be symbols"];
.ut.match["extend while not live only records (no message to the TP)"; {reset[]; .sub.add[`tp; quiet,(enlist `tables)!enlist `energy]; .sub.extend[`tp; `energy; `A]; r:TPSUBS; .sub.remove`tp; r}; ()];
.ut.match["extend while live resubscribes at once with the merged set"; {reset[]; .sub.add[`tp; `tables`syms`replay!(`energy; `A; `none)]; .sub.extend[`tp; `energy; `B]; r:last TPSUBS; .sub.remove`tp; r}; (`energy; `A`B)];

// ── connect and the state machine ────────────────────────────────────────
.ut.feature "connect: handshake, state, callbacks";
reset[]; CONN:(); .sub.add[`tp; `tables`handler`replay`onConnect!(`energy`weather; updA; `none; {[h] CONN,:h})];
.ut.match["a reachable TP: state live, the handle kept, armed"; {r:.sub.subs`tp; (r`state; r`handle; r`armed)}; (`live; 101i; 1b)];
.ut.match["the dial went through .tls.dial with the defaults"; {OPENS}; enlist `::5010];
.ut.match["one synchronous handshake subscribed every (table;syms) pair"; {TPSUBS}; ((`energy;`);(`weather;`))];
.ut.true["connectedAt is stamped"; {not null .sub.subs[`tp;`connectedAt]}];
.ut.match["the TP's table list and day are captured"; {(.sub.subs[`tp;`tpTables]; .sub.subs[`tp;`tpDate])}; (`energy`weather; .z.d)];
.ut.match["onConnect ran with the handle"; {CONN}; enlist 101i];
.ut.match[".sub.h gives the handle, 0Ni for an unknown name"; {(.sub.h`tp; .sub.h`nope)}; (101i; 0Ni)];
.ut.match["replay none: status none, no reset, nothing replayed"; {r:.sub.subs`tp; (r`replayStatus; r`replayed)}; (`none; 0)];
.ut.true["the connect is logged with tables and replay status"; {logged "sub?%s?: live on %s, subscribed to ?%s?, replay %s"}];

.ut.feature "connect: retries, a required subscription, a failing handshake";
.ut.match["an unreachable TP: maxRetries attempts, then disconnected and left to the timer"; {reset[]; TPUP::0b; .sub.add[`tp; `maxRetries`replay!(2; `none)]; (count OPENS; .sub.subs[`tp;`state]; .sub.subs[`tp;`handle])}; (2; `disconnected; 0Ni)];
.ut.match["each failed attempt is logged with its number"; {logArgs["sub?%s?: connect attempt %d/%d failed, retrying in %s ms"] 0 1 2}; ("tp"; 1; 2)];
.ut.match["and the final warning says the timer keeps trying"; {logArgs["sub?%s?: %s not available after %d attempt(s); the reconnect timer keeps trying"]}; ("tp"; "localhost:5010"; 2)];
.ut.err["a required subscription that cannot connect is fatal"; {reset[]; TPUP::0b; .sub.add[`tp; `maxRetries`required`replay!(1; 1b; `none)]}; "fatal: sub?tp?: required subscription could not connect to localhost:5010 after 1 attempts"];
.ut.match["a handshake the TP rejects (unknown table): state failed, the handle closed, an error logged";
    {reset[]; HSFAIL::"nosuchtable"; .sub.add[`tp; `maxRetries`replay!(1; `none)]; (.sub.subs[`tp;`state]; .sub.subs[`tp;`handle]; CLOSED; logArgs["sub?%s?: subscribe on %s failed: %s"])}; (`failed; 0Ni; enlist 101i; ("tp"; "localhost:5010"; "nosuchtable"))];
.ut.match["connect:0b registers only; .sub.connect does the initial connect later"; {reset[]; .sub.add[`tp; quiet]; a:(.sub.subs[`tp;`state]; count OPENS; .sub.subs[`tp;`armed]); ok:.sub.connect`tp; (a; ok; .sub.subs[`tp;`state])}; ((`connecting; 0; 0b); 1b; `live)];
.ut.match[".sub.reconnect is one attempt, no sleep, and arms the timer"; {reset[]; TPUP::0b; .sub.add[`tp; quiet]; ok:.sub.reconnect`tp; (ok; count OPENS; .sub.subs[`tp;`state]; .sub.subs[`tp;`armed])}; (0b; 1; `disconnected; 1b)];

.ut.feature "disconnect (.hooks.pc) and the reconnect timer";
reset[]; DISC:(); system"t 60000";
.sub.add[`tp; `tables`handler`replay`onDisconnect!(`energy; updA; `none; {[h] DISC,:h})];
.ut.match["a close of another handle is ignored"; {.z.pc 7i; (.sub.subs[`tp;`state]; .sub.subs[`tp;`reconnects])}; (`live; 0)];
.ut.match["the subscription's handle closing: disconnected, handle cleared, counter up, onDisconnect run"; {.z.pc 101i; r:.sub.subs`tp; (r`state; r`handle; r`reconnects; DISC)}; (`disconnected; 0Ni; 1; enlist 101i)];
.ut.true["logged once"; {1=sum .ut.like[;"sub?%s?: lost connection to %s"] each msg each LOGS}];
.ut.match["and the fast cadence is armed (TP_RECONNECT_MS, the period remembered)"; {(system"t"; .sub.fastReconnect[])}; (2000i; 1b)];
.ut.match["the timer entry retries while the TP is down and stays at the cadence"; {TPUP::0b; .timer.funcs[`subReconnect][]; (count OPENS; .sub.subs[`tp;`state]; system"t")}; (2; `disconnected; 2000i)];
.ut.match["when the TP is back the timer reconnects, resubscribes and restores the period"; {TPUP::1b; .timer.funcs[`subReconnect][]; r:.sub.subs`tp; (r`state; r`handle; last TPSUBS; system"t"; .sub.fastReconnect[])}; (`live; 102i; (`energy;`); 60000i; 0b)];
.ut.match["a quiet tick with everything live does nothing"; {n:count OPENS; .timer.funcs[`subReconnect][]; (count[OPENS]-n; system"t")}; (0; 60000i)];
.ut.match["a disconnected subscription is a metric: sub_connected 0, reconnects 1"; {.z.pc 102i; m:.metrics.collectors[`sub][]; r:exec mval from m where mname in `sub_connected`sub_reconnects_total; .timer.funcs[`subReconnect][]; r}; (0b; 2)];
.ut.match[".sub.remove closes the handle, forgets the subscription and restores the cadence"; {.z.pc 103i; .sub.remove`tp; (count CLOSED; key .sub.subs; system"t"; .sub.fastReconnect[])}; (0; `symbol$(); 60000i; 0b)];
system"t 0";

// ── routing ──────────────────────────────────────────────────────────────
.ut.feature "routing: root upd keyed by subscription and table";
reset[]; A::(); B::();
.sub.add[`a; `tables`handler`replay!(`energy; updA; `none)];                 / handle 101
.sub.add[`b; `tables`syms`handler`replay!(`energy`weather; `X; updB; `none)];  / handle 102
rows:([] time:2#0D09:00; sym:`A`X; v:1 2f);
.ut.true["the first .sub.add installed the root upd as the router"; {upd~.sub.i.router}];
.ut.match["a message from a's handle reaches only a's handler, as a table"; {A::(); B::(); W::101i; upd[`energy; rows]; (count A; count B; type last[A] 1)}; (1; 0; 98h)];
.ut.match["a message from b's handle reaches only b"; {A::(); B::(); W::102i; upd[`energy; rows]; (count A; count B)}; (0; 1)];
.ut.match["a local call (.z.w 0) goes to every subscription covering the table"; {A::(); B::(); W::0i; upd[`energy; rows]; (count A; count B)}; (1; 1)];
.ut.match["... and only to those: weather is b's alone"; {A::(); B::(); W::0i; upd[`weather; rows]; (count A; count B)}; (0; 1)];
.ut.match["a table nobody covers is dropped quietly"; {A::(); B::(); W::0i; upd[`other; rows]; (count A; count B)}; (0; 0)];
.ut.match["msgs and lastMsg are counted per subscription"; {(.sub.subs[`a;`msgs]; .sub.subs[`b;`msgs]; not null .sub.subs[`a;`lastMsg])}; (2; 3; 1b)];
.ut.match["a failing handler is counted as bad and logged, the message is not fatal"; {.sub.subs[`a;`handler]:{[t;x] '"boom"}; W::101i; upd[`energy; rows]; (.sub.subs[`a;`bad]; logArgs["sub?%s?: handler failed for ?%s?: %s"])}; (1; (enlist "a"; "energy"; "boom"))];
.ut.feature "routing: a process that defined its own root upd";
.ut.match["defining upd before the first .sub.add: it is kept as the fallback and warned about";
    {reset[]; P::(); @[`.;`upd;:;{[t;x] P,:enlist t}]; .sub.add[`tp; `tables`handler`replay!(`energy; updA; `none)]; (upd~.sub.i.router; .sub.i.isFn .sub.i.prevUpd; warned "sub: the process defined its own root upd*")}; (1b; 1b; 1b)];
.ut.match["a message from a handle no subscription owns goes to that upd"; {P::(); A::(); W::55i; upd[`energy; rows]; (P; count A)}; (enlist `energy; 0)];
.ut.match["a subscription without a handler is served by it too"; {reset[]; P::(); @[`.;`upd;:;{[t;x] P,:enlist t}]; .sub.add[`tp; `tables`replay!(`energy; `none)]; W::101i; upd[`energy; rows]; P}; enlist `energy];
.ut.match["no handler and no root upd: dropped with one warning per subscription"; {reset[]; .sub.add[`tp; `tables`replay!(`energy; `none)]; W::101i; upd[`energy; rows]; upd[`energy; rows]; (.sub.subs[`tp;`msgs]; sum .ut.like[;"sub?%s?: no handler and no root upd*"] each msg each WARNS)}; (2; 1i)];
.ut.match["a connect re-asserts the router when the process redefined upd afterwards"; {reset[]; .sub.add[`tp; `tables`handler`replay!(`energy; updA; `none)]; @[`.;`upd;:;{[t;x] 0}]; .z.pc 101i; .timer.funcs[`subReconnect][]; (upd~.sub.i.router; .sub.i.isFn .sub.i.prevUpd)}; (1b; 1b)];

// ── replay from a fixture TP log ─────────────────────────────────────────
.ut.feature "replay: a fixture TP log, the .u.i cap, the sym filter, bad rows";
L:hsym `$.ut.tmpdir[],"/tpLog2026.11.17";
L set (); lh:hopen L;
lh enlist (`upd; `energy;  (3#0D09:00; `A`B`A; 1 2 3f));        / column-major, as the feed publishes
lh enlist (`upd; `weather; (1#0D09:00; enlist `W; enlist 20f));
lh enlist (`upd; `energy;  (0D09:01; `B; 4f));                   / one row, atoms
lh enlist (`upd; `energy;  1 2);                                 / malformed: no table shape, insert fails
lh enlist (`upd; `energy;  (2#0D09:02; `A`A; 5 6f));
hclose lh;
.ut.match["the fixture log holds five messages"; {-11!(-2;L)}; 5];
insertA:{[t;x] A,:enlist (t;x); t insert x};
.ut.match["log mode replays exactly .u.i messages into the handler as tables, then goes live";
    {reset[]; A::(); TPI::3; TPL::L; .sub.add[`tp; `tables`handler!(`energy; insertA)]; r:.sub.subs`tp; (r`replayStatus; r`replayed; count A; type each A[;1]; count energy)}; (`done; 4; 2; 98 98h; 4)];
.ut.match["rows of other tables in the log are not delivered to a subscription that excludes them"; {reset[]; TPI::5; TPL::L; .sub.add[`tp; `tables`handler!(`energy; insertA)]; count weather}; 0];
.ut.match["the sym filter applies to replayed rows as the TP would have applied it live"; {reset[]; TPI::5; TPL::L; .sub.add[`tp; `tables`syms`handler!(`energy; `A; insertA)]; (exec distinct sym from energy; count energy; .sub.subs[`tp;`replayed])}; (enlist `A; 4; 4)];
.ut.match["a malformed message is skipped, counted as bad and logged; the replay completes"; {reset[]; TPI::5; TPL::L; .sub.add[`tp; `tables`handler!(`energy; insertA)]; r:.sub.subs`tp; (r`replayStatus; r`bad; r`replayed; count energy; warned "sub?%s?: handler failed for ?%s?: %s")}; (`done; 1; 6; 6; 1b)];
.ut.match["the TP log name is recorded for the status"; {.sub.subs[`tp;`tplog]}; L];
.ut.match["a completed replay is logged with its row count"; {logArgs["sub?%s?: replayed %d row(s) from %s%s"] 0 1}; ("tp"; 6)];
.ut.feature "replay: reset before replay";
.ut.match["the default reset empties the subscribed tables before replaying, so a reconnect never double counts";
    {reset[]; TPI::5; TPL::L; .sub.add[`tp; `tables`handler!(`energy; insertA)]; n1:count energy; .z.pc 101i; .timer.funcs[`subReconnect][]; (n1; count energy; .sub.subs[`tp;`replayed]; logArgs["sub?%s?: emptied %s before replay"])}; (6; 6; 6; ("tp"; "energy"))];
.ut.match["a subscription to ` resets every table the TP publishes that exists here"; {reset[]; `weather insert (0D08:00; `W; 1f); TPI::5; TPL::L; .sub.add[`tp; (enlist `handler)!enlist insertA]; (count energy; count weather)}; (6; 1)];
.ut.match["a component reset replaces the default"; {reset[]; R::0; TPI::5; TPL::L; .sub.add[`tp; `tables`handler`reset!(`energy; insertA; {[] R::R+1})]; .z.pc 101i; .timer.funcs[`subReconnect][]; R}; 2];
.ut.match["a failing reset is logged and the replay still runs"; {reset[]; TPI::5; TPL::L; .sub.add[`tp; `tables`handler`reset!(`energy; insertA; {[] '"nope"})]; (.sub.subs[`tp;`replayStatus]; logArgs["sub?%s?: reset failed: %s"])}; (`done; ("tp"; "nope"))];
.ut.match["replay none never resets"; {reset[]; `energy insert (0D08:00; `Z; 1f); TPI::5; TPL::L; .sub.add[`tp; `tables`handler`replay!(`energy; insertA; `none)]; count energy}; 1];
.ut.feature "replay: skipped and failed cases";
.ut.match["a -noPersist TP (no .u.i / .u.L): skipped with the reason no tplog, state live, nothing reset";
    {reset[]; `energy insert (0D08:00; `Z; 1f); .sub.add[`tp; `tables`handler!(`energy; insertA)]; r:.sub.subs`tp; (r`state; r`replayStatus; r`replayReason; count energy)}; (`live; `skipped; "no tplog"; 1)];
.ut.match["... and warned about"; {logArgs["sub?%s?: replay skipped: %s*live only"]}; ("tp"; "no tplog")];
.ut.match["a log that is not reachable from this process: skipped with the path, state live";
    {reset[]; TPI::5; TPL::hsym `$.ut.tmpdir[],"/elsewhere/tpLog2026.11.17"; .sub.add[`tp; `tables`handler!(`energy; insertA)]; r:.sub.subs`tp; (r`state; r`replayStatus; (r`replayReason) like "tplog not found: *elsewhere/tpLog2026.11.17")}; (`live; `skipped; 1b)];
.ut.match["a corrupt tail: -11! fails, the rows read so far are kept, status failed with the reason, state live";
    {reset[]; C:hsym `$.ut.tmpdir[],"/tpLogCorrupt"; C set (); ch:hopen C; ch enlist (`upd; `energy; (2#0D09:00; `A`B; 1 2f)); hclose ch; ch:hopen C; ch 0x0102030405; hclose ch;
     TPI::3; TPL::C; .sub.add[`tp; `tables`handler!(`energy; insertA)]; r:.sub.subs`tp; (r`state; r`replayStatus; 0<count r`replayReason; count energy; logArgs["sub?%s?: replay failed after %d row(s): %s*"] 0 1)}; (`live; `failed; 1b; 2; ("tp"; 2))];
.ut.match["custom replay: reset, then replayFn[.u.i;.u.L], status done"; {reset[]; CUSTOM::(); TPI::5; TPL::L; .sub.add[`tp; `tables`handler`replay`replayFn!(`energy; insertA; `custom; {[i;L] CUSTOM::(i;L)})]; (CUSTOM; .sub.subs[`tp;`replayStatus]; .sub.subs[`tp;`replayReason])}; ((5;L); `done; "custom")];
.ut.match["custom replay runs even without a tplog (a snapshot pull needs no log)"; {reset[]; CUSTOM::(); TPI::(::); .sub.add[`tp; `tables`handler`replay`replayFn!(`energy; insertA; `custom; {[i;L] CUSTOM::(i;L)})]; (CUSTOM; .sub.subs[`tp;`replayStatus])}; ((::;::); `done)];
.ut.match["a failing custom replay is status failed, state live"; {reset[]; TPI::5; TPL::L; .sub.add[`tp; `tables`handler`replay`replayFn!(`energy; insertA; `custom; {[i;L] '"snapshot unavailable"})]; r:.sub.subs`tp; (r`state; r`replayStatus; r`replayReason)}; (`live; `failed; "snapshot unavailable")];

// ── .u.end chaining ──────────────────────────────────────────────────────
.ut.feature ".u.end: chained, never replaced";
.ut.match["a process's own .u.end defined before the first add runs first, then the onEnd of the sender's subscription only";
    {reset[]; E::(); .u.end:{[d] E,:enlist (`own;d)}; .sub.add[`a; `tables`handler`replay`onEnd!(`energy; updA; `none; {[d] E,:enlist (`a;d)})]; .sub.add[`b; `tables`handler`replay`onEnd!(`energy; updB; `none; {[d] E,:enlist (`b;d)})];
     W::102i; .u.end 2026.11.17; E}; ((`own;2026.11.17);(`b;2026.11.17))];
.ut.match["a local .u.end (.z.w 0) reaches every onEnd"; {E::(); W::0i; .u.end 2026.11.18; E}; ((`own;2026.11.18);(`a;2026.11.18);(`b;2026.11.18))];
.ut.match["a failing onEnd is logged through the hook runner and does not stop the next"; {E::(); .sub.subs[`a;`onEnd]:{[d] '"eod boom"}; W::0i; .u.end 2026.11.19; (E; errored "hook sub.end?a? failed: eod boom")}; (((`own;2026.11.19);(`b;2026.11.19)); 1b)];
.ut.match["a subscription without onEnd is simply not called"; {reset[]; E::(); .sub.add[`a; `tables`handler`replay!(`energy; updA; `none)]; W::101i; .u.end 2026.11.20; (E; .u.end~.sub.i.endRouter)}; ((); 1b)];
.ut.true["the chaining of an existing .u.end is logged"; {reset[]; .u.end:{[d] 1}; .sub.add[`a; quiet]; logged "sub: chaining the process's own .u.end*"}];
.ut.match["a process that defines .u.end after the first add: re-chained at the next connect"; {reset[]; E::(); .sub.add[`a; `tables`handler`replay`onEnd!(`energy; updA; `none; {[d] E,:enlist (`a;d)})]; .u.end:{[d] E,:enlist (`late;d)}; .z.pc 101i; .timer.funcs[`subReconnect][]; W::0i; .u.end 2026.11.21; E}; ((`late;2026.11.21);(`a;2026.11.21))];

// ── status and metrics ───────────────────────────────────────────────────
.ut.feature ".sub.status[] and the metrics";
reset[]; TPI::5; TPL::L;
.sub.add[`a; `tables`handler!(`energy; insertA)];
.sub.add[`b; `tables`syms`handler`replay`port!(`energy`weather; `X; updB; `none; 6010)];
.ut.match["one row per subscription, keyed by name"; {(keys .sub.status[]; exec name from 0!.sub.status[])}; (enlist `name; `a`b)];
.ut.match["the columns of the spec (R13) plus replayReason and tplog"; {cols .sub.status[]}; `name`host`port`handle`state`tables`syms`replayMode`replayed`replayStatus`replayReason`msgs`lastMsg`connectedAt`reconnects`tplog];
.ut.match["the row of a: live, log replay done, the handle, the tables"; {r:.sub.status[]`a; (r`host; r`port; r`handle; r`state; r`tables; r`replayMode; r`replayed; r`replayStatus; r`reconnects; r`tplog)}; ("localhost"; "5010"; 101i; `live; enlist `energy; `log; 6; `done; 0; L)];
.ut.match["the row of b: its own port, per-table syms, replay none"; {r:.sub.status[]`b; (r`port; r`handle; r`tables; r`syms; r`replayMode; r`replayStatus)}; ("6010"; 102i; `energy`weather; `energy`weather!(enlist `X;enlist `X); `none; `none)];
.ut.match["the empty status has the same columns and no rows"; {reset[]; (cols .sub.status[]; count .sub.status[])}; (`name`host`port`handle`state`tables`syms`replayMode`replayed`replayStatus`replayReason`msgs`lastMsg`connectedAt`reconnects`tplog; 0)];
.ut.match["no subscriptions: the collector returns no rows (nothing to scrape)"; {count .metrics.collectors[`sub][]}; 0];
.ut.match["the collector publishes the status figures per subscription, labelled sub"; {TPI::5; TPL::L; .sub.add[`a; `tables`handler!(`energy; insertA)]; m:.metrics.collectors[`sub][]; (`#distinct m`mname; exec first mlabels from m where mname=`sub_connected; exec mval from m where mname in `sub_connected`sub_replayed_rows`sub_replay_ok)};
    (`sub_connected`sub_msgs_total`sub_replayed_rows`sub_replay_ok`sub_reconnects_total`sub_bad_rows_total`sub_fast_reconnect; (enlist `sub)!enlist enlist "a"; (1b; 6; 1b))];
.ut.true["the figures render through the metrics exposition"; {r:.metrics.render[]; (r like "*sub_connected{proc=\"UT_SUB\",sub=\"a\"} 1*") and r like "*sub_replayed_rows{proc=\"UT_SUB\",sub=\"a\"} 6*"}];
.ut.match["every subscription adds one .hooks.pc and one .timer.funcs entry in total, not one per subscription"; {(`sub in key .hooks.pc; `subReconnect in key .timer.funcs; count key .hooks.pc; count key .timer.funcs)}; (1b; 1b; 1; 1)];

reset[]; system"t ",string saved;
