// core/utils/sub.q - the shared tickerplant subscriber (core 1.4.0)
//
// One tested implementation of connect, subscribe, replay, reconnect and end of day for every
// process that consumes the TP: the RTE runs on it, and a component's own stateful process
// (an alerts engine, a running aggregate) is reduced to a schema, a handler and a call to
// .sub.add. Loaded by core/utils/main.q in every process; it does nothing until a process adds
// a subscription, so processes that never call .sub.add (TP, RDB, HDB, FH, GW ...) are unchanged.
//
//   .sub.add[`tp; `tables`syms`handler`replay`reset`onEnd!(enlist `energy; `; .alerts.upd; `log; .alerts.reset; {[d] ...})]
//   .sub.extend[`tp; `energy; `SYM1`SYM2]     / merge syms (` wins), resubscribe at once if live
//   .sub.remove[`tp]                           / close and forget
//   .sub.status[]                              / one row per subscription, keyed by name
//   .sub.h[`tp]                                / current handle or 0Ni
//   .sub.connect[`tp] / .sub.reconnect[`tp]    / initial connect with retries / one attempt now
//
// Options (all optional):
//   host, port        peer; default -tpHost (localhost) and -tpPort from the command line
//   tables            symbol(s); ` = every table the TP publishes (default `); an empty list
//                     subscribes to nothing until .sub.extend adds a table (the RTE's pattern)
//   syms              symbol(s) applied to every table, or a table!syms dictionary (default `)
//   handler           {[t;x] ...} given the rows as a TABLE (live messages are tables already;
//                     replayed rows are reshaped to one when the table is defined locally). A
//                     subscription without one is served by the root `upd` the process defined
//   replay            `log (default: today's TP log up to the message count captured at
//                     subscribe time), `none (live only), `custom (replayFn[.u.i;.u.L])
//   replayFn          the custom replay function
//   reset             {[] ...} run before every replay; default empties the subscribed tables
//   onEnd             {[d] ...} run when the TP broadcasts .u.end (chained, never replacing)
//   onConnect         {[h] ...} after subscribe + replay; onDisconnect {[h] ...} on a lost handle
//   required          1b: .ra.fatal when the initial retries run out (default 0b: keep retrying)
//   maxRetries        initial connect attempts (default 10, exponential backoff with jitter)
//   connect           0b: register only; .sub.connect[name] later (the RTE registers tables first)
//
// Routing (D2 of the spec, option a). The first .sub.add installs the root `upd` as a router:
// a message from a subscription's own handle goes to that subscription's handler (so two
// subscriptions in one process never see each other's rows), a replayed message goes to the
// subscription replaying, and anything no subscription claims goes to the `upd` the process
// had defined before (kept and warned about), else to every subscription covering the table.
// `.u.end` is handled the same way: the process's own .u.end, if any, runs first, then every
// onEnd through the hook runner (.hooks.run), so a failing one never stops the others.
//
// Replay (R7-R11). The subscribe and the capture of (.u.i; .u.L; .u.d; .u.t) happen in ONE
// synchronous call to the TP, so the log is replayed for exactly .u.i messages and live
// messages start at .u.i+1: no gap, no duplicate. The subscription's reset runs before the
// replay (a reconnect during the day would otherwise double count the rows already held).
// Replayed rows are filtered by the subscription's sym set, as the TP would have. A row whose
// handler fails is counted (`bad) and skipped, never fatal. The replay is SKIPPED, with the
// reason in .sub.status[], when the TP has no log (-noPersist: "no tplog") or the log file is
// not reachable from this process (another host, a container without the volume); it is
// marked `failed when -11! itself fails on a corrupt tail, keeping the rows read so far and
// going live. A snapshot pull from the RDB for the unreachable-log case is a follow-up.
//
// Reconnect (R2, R3). One .hooks.pc entry clears the handle of a lost subscription, one
// .timer.funcs entry reconnects every subscription that is not live. While any is down the
// housekeeping period is lowered to TP_RECONNECT_MS (default 2000, floor 250) and restored when
// all are live again — the same scheme as rdb.q; a process that already owns a cadence (the
// RTE) plugs its functions into .sub.fastOn / .sub.fastOff / .sub.fastReconnect. Set \t before
// the first connect, or arm the cadence yourself after setting it (rte.q does).
//
// Seams for the unit suite (tests/unit/sub-test.q): .sub.i.open / .sub.i.close wrap hopen and
// hclose, .sub.i.send[h;msg] is the only synchronous send, .sub.i.from[] the only read of .z.w,
// and the dial goes through .tls.dial.

// @desc Subscription registry: name -> record (see .sub.i.template)
.sub.subs:(`symbol$())!();

.sub.i.template:`host`port`handle`state`armed`syms`handler`replay`replayFn`reset`onEnd`onConnect`onDisconnect`required`maxRetries`connect`replayed`replayStatus`replayReason`msgs`lastMsg`connectedAt`reconnects`bad`tplog`tpCount`tpDate`tpTables!
    ("localhost";"";0Ni;`connecting;0b;(`symbol$())!();(::);`log;(::);(::);(::);(::);(::);0b;10;1b;0;`pending;"";0;0Np;0Np;0;0;`;0N;0Nd;`symbol$());

.sub.i.optKeys:`host`port`tables`syms`handler`replay`replayFn`reset`onEnd`onConnect`onDisconnect`required`maxRetries`connect;
.sub.i.modes:`none`log`custom;
.sub.i.isFn:{[f] type[f] within 100 112h};
.sub.i.str:{[x] $[10h=abs type x; (),x; -11h=type x; string x; type[x] in -5 -6 -7h; string x; '"sub: expected a string, symbol or integer"]};
// Normalise a sym set: ` (all) wins over any list, else the distinct list
.sub.i.norm:{[s] $[` in (),s; `; distinct (),s]};
// The union rule shared with .rte.addSubscription: ` absorbs everything
.sub.i.union:{[cur;new] .sub.i.norm ((),cur),(),new};
.sub.i.rows:{[x] $[98h=type x; count x; 0>type first x; 1; count first x]};
.sub.i.check:{[name] if[not name in key .sub.subs; '"sub: unknown subscription: ",.sub.i.str name]};
.sub.i.set:{[name;d] .sub.subs[name]:.sub.subs[name],d;};
.sub.i.peer:{[r] r[`host],":",r`port};
.sub.i.symsStr:{[s] $[`~s; "` (all)"; ", " sv string (),s]};
// An empty map subscribes to nothing until .sub.extend adds a table; ` is every table
.sub.i.tablesStr:{[s] $[0=count key s; "(none yet)"; ", " sv string key s]};

// ── Seams ──────────────────────────────────────────────────────────────────
.sub.i.open:{[tgt] hopen tgt};
.sub.i.send:{[h;msg] h msg};
.sub.i.from:{[] .z.w};
.sub.i.close:{[h] @[hclose; h; ::];};

// ── Options ────────────────────────────────────────────────────────────────
.sub.i.fnOpt:{[o;k] f:$[k in key o; o k; (::)]; if[not ((::)~f) or .sub.i.isFn f; '"sub: ",string[k]," must be a function"]; f};
.sub.i.options:{[o]
    if[(::)~o; o:()!()];
    if[not 99h=type o; '"sub: options must be a dictionary"];
    if[count bad:(key o) except .sub.i.optKeys; '"sub: unknown option(s): "," " sv string bad];
    host:$[`host in key o; .sub.i.str o`host; .cli.host`tpHost];
    if[0=count host; host:"localhost"];
    port:$[`port in key o; .sub.i.str o`port; `tpPort in key CLI_ARGS; first CLI_ARGS`tpPort; '"sub: no port: give `port or start the process with -tpPort"];
    if[0=count port; '"sub: port is empty"];
    tbls:$[`tables in key o; o`tables; `];
    if[not 11h=abs type tbls; '"sub: tables must be symbols"];
    tbls:distinct (),tbls;
    s:$[`syms in key o; o`syms; `];
    syms:$[99h=type s;
        [if[not (11h=abs type key s) and all 11h=abs type each value s; '"sub: syms dictionary must map tables to symbols"];
         d:(key s)!.sub.i.norm each value s;
         $[`tables in key o; d,((tbls except key s)!count[tbls except key s]#`); d]];
        11h=abs type s; tbls!count[tbls]#enlist .sub.i.norm s;
        '"sub: syms must be symbols or a table!syms dictionary"];
    handler:.sub.i.fnOpt[o;`handler];
    mode:$[`replay in key o; o`replay; `log];
    if[not (-11h=type mode) and mode in .sub.i.modes; '"sub: replay must be one of ",", " sv string .sub.i.modes];
    replayFn:.sub.i.fnOpt[o;`replayFn];
    if[(mode=`custom) and (::)~replayFn; '"sub: a custom replay needs replayFn {[i;L] ...}"];
    reset:.sub.i.fnOpt[o;`reset]; onEnd:.sub.i.fnOpt[o;`onEnd]; onConnect:.sub.i.fnOpt[o;`onConnect]; onDisconnect:.sub.i.fnOpt[o;`onDisconnect];
    required:$[`required in key o; o`required; 0b];
    if[not -1h=type required; '"sub: required must be a boolean"];
    maxRetries:$[`maxRetries in key o; o`maxRetries; 10];
    if[not (type[maxRetries] in -5 -6 -7h) and maxRetries>0; '"sub: maxRetries must be a positive integer"];
    connect:$[`connect in key o; o`connect; 1b];
    if[not -1h=type connect; '"sub: connect must be a boolean"];
    .sub.i.template, `host`port`syms`handler`replay`replayFn`reset`onEnd`onConnect`onDisconnect`required`maxRetries`connect!
        (host;port;syms;handler;mode;replayFn;reset;onEnd;onConnect;onDisconnect;required;`long$maxRetries;connect)
 };

// ── Routing: root upd and .u.end ──────────────────────────────────────────
.sub.i.prevUpd:(::);
.sub.i.prevEnd:(::);
.sub.i.replaying:`;
.sub.i.unhandled:`symbol$();

// Which subscriptions a message for table `t` belongs to (see the header)
.sub.i.targets:{[t]
    if[0=count .sub.subs; :`symbol$()];
    if[not null .sub.i.replaying; :enlist .sub.i.replaying];
    names:key .sub.subs;
    w:.sub.i.from[];
    byHandle:$[(not null w) and w>0; names where w=.sub.subs[names;`handle]; `symbol$()];
    if[count byHandle; :byHandle];
    if[not (::)~.sub.i.prevUpd; :`symbol$()];
    names where .sub.i.covers[t] each names
 };
.sub.i.covers:{[t;n] s:.sub.subs[n;`syms]; (` in key s) or t in key s};

// Replayed rows arrive as the feed sent them (a list of columns, or atoms for one row); give
// the handler the table shape it sees live when the table is defined here
.sub.i.asTable:{[t;x]
    if[98h=type x; :x];
    if[not t in tables`.; :x];
    c:cols t;
    @[{[c;x] $[0>type first x; enlist c!x; flip c!x]}[c]; x; x]
 };

.sub.i.deliver:{[t;x;n]
    r:.sub.subs n;
    s:r`syms;
    replaying:not null .sub.i.replaying;
    if[replaying;
        if[not .sub.i.covers[t;n]; :()];
        x:.sub.i.asTable[t;x];
        f:$[t in key s; s t; s `];
        if[(not `~f) and 98h=type x; x:select from x where sym in f];
        if[0=.sub.i.rows x; :()]];
    .sub.subs[n;`msgs]+:1;
    .sub.subs[n;`lastMsg]:.z.p;
    h:r`handler;
    if[(::)~h;
        if[not (::)~.sub.i.prevUpd; h:.sub.i.prevUpd];
        if[(::)~h;
            if[not n in .sub.i.unhandled; .sub.i.unhandled,:n;
                .log.warn[("sub[%s]: no handler and no root upd: messages for [%s] are dropped"; string n; string t)]];
            :()]];
    ok:.[{[h;t;x] h[t;x]; 1b}; (h;t;x); {[n;t;e] .sub.subs[n;`bad]+:1; .log.warn[("sub[%s]: handler failed for [%s]: %s"; string n; string t; e)]; 0b}[n;t]];
    if[ok and replaying; .sub.subs[n;`replayed]+:.sub.i.rows x];
 };

// @desc The root `upd` once a subscription exists: routes (t;x) by subscription
.sub.i.router:{[t;x]
    names:.sub.i.targets t;
    if[0=count names;
        if[not (::)~.sub.i.prevUpd; :.sub.i.prevUpd[t;x]];
        .log.debug[("sub: upd for [%s] claimed by no subscription, dropped"; string t)];
        :()];
    .sub.i.deliver[t;x] each names;
 };

// @desc The root `.u.end` once a subscription exists: the process's own first, then every onEnd
.sub.i.endRouter:{[d]
    if[not (::)~.sub.i.prevEnd; @[.sub.i.prevEnd; d; {[e] .log.error["sub: the process's own .u.end failed: ",e]}]];
    if[0=count .sub.subs; :()];
    names:key .sub.subs;
    w:.sub.i.from[];
    if[(not null w) and w>0; if[count m:names where w=.sub.subs[names;`handle]; names:m]];
    names:names where .sub.i.isFn each .sub.subs[names;`onEnd];
    if[count names; .log.info[("sub: .u.end for %s -> %s"; string d; ", " sv string names)]];
    .hooks.run[`sub.end; names!.sub.subs[names;`onEnd]; d];
 };

// Install (and re-assert at every connect: a process that defined `upd` after the first
// .sub.add would otherwise take the messages away from the handlers)
.sub.i.installUpd:{[]
    cur:@[get; `upd; {(::)}];
    if[cur~.sub.i.router; :()];
    if[not (::)~cur;
        .sub.i.prevUpd::cur;
        .log.warn["sub: the process defined its own root upd; the helper now routes upd by subscription and hands it only the messages no subscription claims (give each subscription a handler instead)"]];
    @[`.; `upd; :; .sub.i.router];
 };
.sub.i.installEnd:{[]
    cur:@[get; `.u.end; {(::)}];
    if[cur~.sub.i.endRouter; :()];
    if[not (::)~cur;
        .sub.i.prevEnd::cur;
        .log.info["sub: chaining the process's own .u.end before the subscriptions' onEnd"]];
    .u.end:.sub.i.endRouter;
 };

// ── Replay ─────────────────────────────────────────────────────────────────
.sub.i.defaultReset:{[name]
    r:.sub.subs name; s:r`syms;
    ts:($[` in key s; r`tpTables; key s]) inter tables`.;
    {@[`.;x;0#]} each ts;                       / 0# keeps the column attributes (`g#sym)
    if[count ts; .log.info[("sub[%s]: emptied %s before replay"; string name; ", " sv string ts)]];
 };
.sub.i.reset:{[name]
    f:.sub.subs[name;`reset];
    $[(::)~f; .sub.i.defaultReset name;
        @[f; ::; {[name;e] .log.error[("sub[%s]: reset failed: %s"; string name; e)]}[name]]];
 };
.sub.i.replayDone:{[name;st;reason]
    .sub.i.set[name; `replayStatus`replayReason!(st;reason)];
    n:.sub.subs[name;`replayed];
    $[st=`done; .log.info[("sub[%s]: replayed %d row(s) from %s%s"; string name; n; string .sub.subs[name;`tplog]; $[count reason; " (",reason,")"; ""])];
      st=`skipped; .log.warn[("sub[%s]: replay skipped: %s — live only"; string name; reason)];
      .log.error[("sub[%s]: replay failed after %d row(s): %s — live only"; string name; n; reason)]];
 };
.sub.i.replay:{[name;i;L]
    mode:.sub.subs[name;`replay];
    .sub.i.set[name; `replayed`replayStatus`replayReason!(0;`pending;"")];
    if[mode=`none; :.sub.i.set[name; `replayStatus`replayReason!(`none;"")]];
    if[mode=`log;
        if[not (type[i] in -5 -6 -7h) and (-11h=type L) and not null L; :.sub.i.replayDone[name;`skipped;"no tplog"]];
        if[()~key L; :.sub.i.replayDone[name;`skipped;"tplog not found: ",string L]]];
    .sub.i.reset name;
    .sub.i.replaying::name;
    r:$[mode=`custom;
        .[{[f;i;L] f[i;L]; 1b}; (.sub.subs[name;`replayFn]; i; L); {(0b;x)}];
        .[{[i;L] -11!(i;L); 1b}; (i;L); {(0b;x)}]];
    .sub.i.replaying::`;
    $[1b~r; .sub.i.replayDone[name;`done;$[mode=`custom;"custom";""]]; .sub.i.replayDone[name;`failed;r 1]];
 };

// ── Connect ────────────────────────────────────────────────────────────────
// Sent to the TP as one synchronous request: subscribe to every (table;syms) pair and hand
// back the log position and name, the TP's day and its table list. `.u`i`L is (::;::) on a
// -noPersist TP, which never defines them.
.sub.i.handshake:{[pairs] if[count pairs; {.u.sub[x;y]} ./: pairs]; (`.u `i`L; .u.d; .u.t)};

// @desc One connection attempt for `name`: dial, handshake, replay, callbacks. 1b when live.
.sub.i.connect:{[name]
    r:.sub.subs name;
    tgt:.tls.dial[r`host; r`port];
    h:@[.sub.i.open; tgt; {[name;tgt;e] .log.warn[("sub[%s]: connect to %s failed: %s"; string name; string tgt; e)]; 0Ni}[name;tgt]];
    if[null h; :0b];
    pairs:{(x;y)}'[key r`syms; value r`syms];
    hs:.[{[h;m] (1b; .sub.i.send[h;m])}; (h; (.sub.i.handshake; pairs)); {(0b;x)}];
    if[not first hs;
        .sub.i.close h;
        .sub.i.set[name; `handle`state!(0Ni;`failed)];
        .log.error[("sub[%s]: subscribe on %s failed: %s"; string name; .sub.i.peer r; hs 1)];
        :0b];
    hs:hs 1;
    i:hs[0;0]; L:hs[0;1];                       / (::;::) from a -noPersist TP: keep typed nulls in the record
    .sub.i.set[name; `handle`state`armed`connectedAt`tpCount`tplog`tpDate`tpTables!(h;`live;1b;.z.p;$[type[i] in -5 -6 -7h;`long$i;0N];$[-11h=type L;L;`];hs 1;(),hs 2)];
    .sub.i.installUpd[]; .sub.i.installEnd[];
    .sub.i.replay[name; i; L];
    .log.info[("sub[%s]: live on %s, subscribed to [%s], replay %s"; string name; .sub.i.peer r;
        .sub.i.tablesStr r`syms; string .sub.subs[name;`replayStatus])];
    f:r`onConnect;
    if[not (::)~f; @[f; h; {[name;e] .log.error[("sub[%s]: onConnect failed: %s"; string name; e)]}[name]]];
    1b
 };

// @desc Initial connect with exponential backoff and jitter (the RDB/RTE formula). A required
// subscription that never connects is fatal; otherwise the timer keeps trying.
.sub.connect:{[name]
    .sub.i.check name;
    r:.sub.subs name; n:r`maxRetries; i:0; ok:0b;
    .sub.subs[name;`armed]:1b;
    while[(not ok) and i<n;
        ok:.sub.i.connect name;
        i+:1;
        if[(not ok) and i<n;
            delay:(0.1 * 2 xexp i-1) + 0.1 * first 1?1f;
            .log.warn[("sub[%s]: connect attempt %d/%d failed, retrying in %s ms"; string name; i; n; string `long$1000*delay)];
            system"sleep ",string delay]];
    if[not ok;
        if[r`required; .ra.fatal["sub[",string[name],"]: required subscription could not connect to ",.sub.i.peer[r]," after ",string[n]," attempts"]];
        if[`connecting=.sub.subs[name;`state]; .sub.subs[name;`state]:`disconnected];
        .log.warn[("sub[%s]: %s not available after %d attempt(s); the reconnect timer keeps trying"; string name; .sub.i.peer r; n)];
        .sub.fastOn[]];
    ok
 };

// @desc One reconnect attempt now (no retries, no sleep); arms the timer for the rest
.sub.reconnect:{[name]
    .sub.i.check name;
    .sub.subs[name;`armed]:1b;
    ok:.sub.i.connect name;
    if[not ok; if[`connecting=.sub.subs[name;`state]; .sub.subs[name;`state]:`disconnected]];
    .sub.i.cadence[];
    ok
 };

// ── Public API ─────────────────────────────────────────────────────────────
// @desc Register a subscription and, unless `connect is 0b, connect to the TP now. Returns the name.
.sub.add:{[name;opts]
    if[not -11h=type name; '"sub: name must be a symbol"];
    if[null name; '"sub: name must not be empty"];
    if[name in key .sub.subs; '"sub: subscription already exists: ",string name];
    o:.sub.i.options opts;
    .sub.subs[name]:o;
    .sub.i.installUpd[]; .sub.i.installEnd[];
    .log.info[("sub[%s]: added for %s, tables [%s], replay %s"; string name; .sub.i.peer o; .sub.i.tablesStr o`syms; string o`replay)];
    if[o`connect; .sub.connect name];
    name
 };

// @desc Merge `syms` into the subscription's set for `tab` (` wins) and, when live, resubscribe
// at once. Returns the merged set. An extend never replays: the replay belongs to the connect.
.sub.extend:{[name;tab;syms]
    .sub.i.check name;
    if[not -11h=type tab; '"sub: table must be a symbol"];
    if[not 11h=abs type syms; '"sub: syms must be symbols"];
    r:.sub.subs name; s:r`syms;
    merged:.sub.i.union[$[tab in key s; s tab; `symbol$()]; syms];
    s[tab]:merged;
    .sub.subs[name;`syms]:s;
    .log.info[("sub[%s]: subscription for [%s] now [%s]"; string name; string tab; .sub.i.symsStr merged)];
    if[(`live=r`state) and not null r`handle;
        .[{[h;tab;merged] .sub.i.send[h; (`.u.sub; tab; merged)]}; (r`handle; tab; merged);
            {[name;tab;e] .log.error[("sub[%s]: resubscribe for [%s] failed: %s"; string name; string tab; e)]}[name;tab]]];
    merged
 };

// @desc Close the handle (quietly) and forget the subscription. Returns the name.
.sub.remove:{[name]
    .sub.i.check name;
    h:.sub.subs[name;`handle];
    if[not null h; .sub.i.close h];
    .sub.subs::.sub.subs _ name;
    .sub.i.unhandled::.sub.i.unhandled except name;
    .log.info[("sub[%s]: removed"; string name)];
    .sub.i.cadence[];
    name
 };

// @desc Current handle of a subscription, 0Ni when disconnected or unknown
.sub.h:{[name] $[name in key .sub.subs; .sub.subs[name;`handle]; 0Ni]};

// @desc One row per subscription, keyed by name
.sub.i.statusCols:`name`host`port`handle`state`tables`syms`replayMode`replayed`replayStatus`replayReason`msgs`lastMsg`connectedAt`reconnects`tplog;
.sub.status:{[]
    if[0=count .sub.subs;
        :1!flip .sub.i.statusCols!(`symbol$();();();`int$();`symbol$();();();`symbol$();`long$();`symbol$();();`long$();`timestamp$();`timestamp$();`long$();`symbol$())];
    row:{[n;r] (n; r`host; r`port; r`handle; r`state; key r`syms; r`syms; r`replay; r`replayed; r`replayStatus; r`replayReason; r`msgs; r`lastMsg; r`connectedAt; r`reconnects; r`tplog)};
    1!flip .sub.i.statusCols!flip row'[key .sub.subs; value .sub.subs]
 };

// ── Disconnect, reconnect timer, cadence ───────────────────────────────────
.sub.reconnectMs:{v:"J"$getenv`TP_RECONNECT_MS; $[null v; 2000; 250|v]}[];
.sub.i.timerSaved:0N;
.sub.i.fastOn:{[]
    if[not null .sub.i.timerSaved; :()];
    cur:system"t";
    if[(0=cur) or cur<=.sub.reconnectMs; :()];
    .sub.i.timerSaved::cur;
    system"t ",string .sub.reconnectMs;
    .log.info[("sub: a subscription is down: reconnecting every %d ms (housekeeping period %d ms restored when all are live)"; .sub.reconnectMs; cur)];
 };
.sub.i.fastOff:{[]
    if[null .sub.i.timerSaved; :()];
    system"t ",string .sub.i.timerSaved;
    .log.info[("sub: every subscription is live: housekeeping period restored to %d ms"; .sub.i.timerSaved)];
    .sub.i.timerSaved::0N;
 };
.sub.i.fastReconnect:{[] not null .sub.i.timerSaved};
// Replaceable: a process with its own cadence functions (rte.q) assigns them here
.sub.fastOn:.sub.i.fastOn;
.sub.fastOff:.sub.i.fastOff;
.sub.fastReconnect:.sub.i.fastReconnect;

// The subscriptions the timer should (re)connect: armed and not live
.sub.i.down:{[] if[0=count .sub.subs; :`symbol$()]; n:key .sub.subs; n where (.sub.subs[n;`armed]) and not `live=.sub.subs[n;`state]};
// Arm or restore the cadence from the current state
.sub.i.cadence:{[] $[count .sub.i.down[]; .sub.fastOn[]; .sub.fastOff[]]};

.hooks.pc[`sub]:{[h]
    if[0=count .sub.subs; :()];
    names:key[.sub.subs] where h=.sub.subs[key .sub.subs;`handle];
    {[h;n]
        r:.sub.subs n;
        .log.warn[("sub[%s]: lost connection to %s"; string n; .sub.i.peer r)];
        .sub.i.set[n; `handle`state!(0Ni;`disconnected)];
        .sub.subs[n;`reconnects]+:1;
        f:r`onDisconnect;
        if[not (::)~f; @[f; h; {[n;e] .log.error[("sub[%s]: onDisconnect failed: %s"; string n; e)]}[n]]];
     }[h] each names;
    if[count names; .sub.fastOn[]];
 };

.timer.funcs[`subReconnect]:{[]
    down:.sub.i.down[];
    if[0=count down; if[.sub.fastReconnect[]; .sub.fastOff[]]; :()];
    .sub.fastOn[];
    {[n] .log.info[("sub[%s]: attempting reconnect"; string n)]; .sub.i.connect n} each down;
    if[0=count .sub.i.down[]; .sub.fastOff[]];
 };

// ── Metrics ────────────────────────────────────────────────────────────────
.metrics.collectors[`sub]:{[]
    if[0=count .sub.subs; :0#.metrics.i.schema];
    n:key .sub.subs;
    lbl:{enlist[`sub]!enlist string x} each n;
    raze (
        raze .metrics.gl[`sub_connected;        "1 while the subscription is live on the tickerplant."]'[lbl; `live=.sub.subs[n;`state]];
        raze .metrics.cl[`sub_msgs_total;       "upd messages delivered to the subscription (live and replayed)."]'[lbl; .sub.subs[n;`msgs]];
        raze .metrics.gl[`sub_replayed_rows;    "Rows replayed from the tplog at the last connect."]'[lbl; .sub.subs[n;`replayed]];
        raze .metrics.gl[`sub_replay_ok;        "1 if the last replay completed (or the subscription asks for none)."]'[lbl; .sub.subs[n;`replayStatus] in `done`none];
        raze .metrics.cl[`sub_reconnects_total; "Connections lost since start."]'[lbl; .sub.subs[n;`reconnects]];
        raze .metrics.cl[`sub_bad_rows_total;   "Messages whose handler failed (skipped, logged)."]'[lbl; .sub.subs[n;`bad]];
        .metrics.g[`sub_fast_reconnect;         "1 while the timer runs at TP_RECONNECT_MS because a subscription is down."; .sub.fastReconnect[]]
    )
 };
