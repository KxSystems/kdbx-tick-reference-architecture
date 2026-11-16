// components/query-scaling/src/gw-ext.q — gateway extension: deferred-sync dispatch through the QR
//
// Replaces the core GW's synchronous .kxgw.dispatch. A request gets an id, is sent to the
// router asynchronously and the client's sync response is SUSPENDED with -30! so the GW
// never blocks; the worker's .kxgw.callback resumes it. q-IPC clients and the REST adapters
// (which call .kxgw.query over q-IPC) share one code path and one set of timeout,
// cancellation and backpressure semantics.
//
// Extra CLI args: -qrPort <port> [-qrHost <host>] -reqTimeout <seconds|timespan>

if[not `qrPort in key CLI_ARGS; .ra.fatal["gw-ext.q (query-scaling) requires -qrPort"]];

// @desc Request tracking — reqID -> the suspended client handle (0Ni when the request came
// from a context with no client to answer: console, timer) and the continuation to run on the
// worker's result (:: for a plain .kxgw.query, a {[result] ...} for .kxgw.queryThen)
REQUESTS:([reqID:`guid$()] clientHandle:`int$(); ts:`timestamp$(); status:`$(); cont:());

// @desc Request timeout: plain seconds ("45") or a timespan literal ("0D00:00:45"); default 60s
.gw.i.parseTimeout:{[raw]
    d:0D00:01:00;
    if[0=count raw; .log.warn["No -reqTimeout supplied — defaulting to ",string d]; :d];
    s:$[10h=type raw; raw; first raw];
    if[0=count s; .log.warn["Empty -reqTimeout — defaulting to ",string d]; :d];
    n:"J"$s;
    if[not null n; :`timespan$1e9*n];
    t:"N"$s;
    if[not null t; :t];
    .log.warn["Unparseable -reqTimeout [",s,"] — defaulting to ",string d];
    d
 };
REQ_TIMEOUT:.gw.i.parseTimeout CLI_ARGS[`reqTimeout];
.log.info[("Request timeout set to [%s]";string REQ_TIMEOUT)];

// @desc Connect to the QR with retry; fatal if it never comes up
.gw.connectQRWithRetry:{[maxRetries]
    i:0; h:0N;
    while[(i < maxRetries) and null h;
        h:@[hopen; .tls.dial[.cli.host`qrHost; first CLI_ARGS[`qrPort]]; {.log.warn[x]; 0N}];
        if[null h;
            delay:(0.1 * 2 xexp i) + 0.1 * first 1?1f;
            .log.warn[("QR connect attempt %d/%d failed, retrying in %s ms";i+1;maxRetries;string`long$1000*delay)];
            system"sleep ",string delay];
        i+:1];
    if[null h; .ra.fatal["Failed to connect to QR after ",string[maxRetries]," attempts"]];
    h
 };
QR_H:.gw.connectQRWithRetry[10];
.log.info[("Connected to QR on port [%s]";first CLI_ARGS[`qrPort])];

// ── Dispatch ─────────────────────────────────────────────────────────────
// Three kinds of target reach .kxgw.dispatch / .kxgw.dispatchThen here:
//   GW-local  (.kxgw.addTarget)        run in the GW, exactly as under the core's strategy;
//                                      the QR is not involved
//   routed    (.kxgw.addRoutedTarget)  sent to the QR -> a worker, where .qp.handlers[target]
//                                      must exist (the GW-side handler is only the core's
//                                      synchronous fallback and is skipped here)
//   tiers / `all                       sent to the QR -> a worker
//
// When may a client be suspended? -30!(::) defers the WHOLE reply of the sync message being
// served: whatever the message computes after the suspension is dropped and the client gets
// the worker's result instead. So the client is suspended only when the dispatch result IS
// the message's reply — the message is a direct call of a registered entry point
// (.kxgw.entryPoints: .kxgw.query, .kxgw.queryThen, .api.query ...; .gw.i.directCall decides
// from the message text or list). Any other sync message — `1+.kxgw.query[...]`, a lambda
// that runs two queries and joins them — is evaluated with the core's synchronous strategy
// over the GW's own tier connections (.gw.i.syncDispatch): correct, but it blocks the GW and
// bypasses the workers, so it is logged as a warning. The same safety net serves a plain
// .kxgw.query nested in a GW-local handler, a console or a timer. Composition that should not
// block the GW is written with .kxgw.queryThen: the continuation runs when the worker answers
// (.kxgw.callback) and its return value is the reply; it may itself return a .kxgw.queryThen,
// which is a further suspension of the same client (a chain), never a nested sync call.
.gw.i.syncDispatch:.kxgw.dispatch;
.gw.i.inLocal:0b;          / a GW-local handler is running
.gw.i.inSync:0b;           / a client's sync message is being served (.z.pg)
.gw.i.canDefer:0b;         / ... and that message is a direct call of an entry point
.gw.i.suspended:0b;        / ... and -30!(::) has been issued for it already
.gw.i.inCont:0b;           / a continuation is running (.kxgw.callback)
.gw.i.client:0Ni;          / the client the running continuation answers
.gw.i.lastReq:0Ng;         / the request row the latest suspension/chain created

// @desc Is this sync message a direct call of an entry point (its value IS the dispatch result)?
// A string is parsed; a list is a call when its head names an entry point (symbol, the string
// form q-IPC clients such as pykx send, or the function value itself).
.gw.i.directCall:{[x]
    if[10h=type x; x:@[parse; x; {()}]];
    if[not 0h=type x; :0b];
    if[0=count x; :0b];
    h:first x;
    $[-11h=type h; h in .kxgw.entryPoints;
      10h=type h; (`$trim h) in .kxgw.entryPoints;
      100h=type h; any {[h;n] h~@[value; n; {::}]}[h] each .kxgw.entryPoints;
      0b]
 };

// @desc Every sync message passes here: decide whether it may be suspended, evaluate it as the
// default .z.pg (value) would, clear the per-message state even when it signals
.z.pg:{[x]
    .gw.i.inSync::1b; .gw.i.suspended::0b; .gw.i.canDefer::.gw.i.directCall x;
    r:@[value; x; {[e] .gw.i.resetMsg[]; 'e}];
    .gw.i.resetMsg[];
    r
 };
.gw.i.resetMsg:{[] .gw.i.inSync::0b; .gw.i.suspended::0b; .gw.i.canDefer::0b};

// @desc Run a GW-local handler, flagging the re-entrant window; the flag is cleared and the
// signal re-raised when the handler fails
.gw.i.local:{[target;query]
    .gw.i.inLocal::1b;
    r:.[.kxgw.handlers target; enlist query; {[e] .gw.i.inLocal::0b; 'e}];
    .gw.i.inLocal::0b;
    r
 };

// @desc Hand a request to the QR (async, flushed) — the seam a unit test stubs for QR_H
.gw.i.send:{[reqID;query;target] neg[QR_H] (`.qr.dispatch; reqID; query; target); neg[QR_H][]};

// @desc Suspend the client's sync response until .kxgw.callback resumes it (seam for -30!)
.gw.i.suspend:{[] -30!(::)};

// @desc Why a request runs synchronously, or "" when it may be deferred
.gw.i.syncReason:{[]
    $[.gw.i.inCont;  "called from a continuation";
      .gw.i.inLocal; "nested in a GW-local handler";
      not .gw.i.inSync; "no client sync message to suspend (console, timer or async message)";
      .gw.i.suspended; "the client is already suspended by an earlier dispatch in this message";
      not .gw.i.canDefer; "the message is not a direct call of a gateway entry point";
      ""]
 };

// @desc The deferred-sync dispatch strategy (replaces the core's synchronous one)
.kxgw.dispatch:{[target;query]
    if[(target in key .kxgw.handlers) and not target in .kxgw.routed; :.gw.i.local[target;query]];
    if[count why:.gw.i.syncReason[];
        .log.warn[("Synchronous .kxgw.query to [%s] (%s): it blocks the GW and bypasses the workers; compose with .kxgw.queryThen in a GW-local target or an .api.* entry point"; string target; why)];
        :.gw.i.syncDispatch[target;query]];
    if[(null QR_H) or QR_H=0i; .log.warn["QR not connected"]; :`error`msg!("QR not connected";"")];
    reqID:.gw.i.track[target;query;.z.w;::];
    .gw.i.suspended::1b;
    .gw.i.suspend[]
 };

// @desc Record a request and hand it to the QR; cont is :: or the continuation
.gw.i.track:{[target;query;client;cont]
    reqID:first -1?0Ng;
    `REQUESTS upsert (reqID; client; .z.P; `inflight; cont);
    .gw.i.lastReq::reqID;
    .log.info[("Received query [%s] target [%s] from client [%s]%s";string reqID;string target;string client;$[(::)~cont;"";" with continuation"])];
    .gw.i.send[reqID;query;target];
    reqID
 };

// @desc Compose `cb` after the continuation of request `reqID` (a GW-local handler reached
// through .kxgw.queryThen deferred itself: cb must run on ITS final value). If that
// continuation chains again, cb follows the chain.
.gw.i.compose:{[reqID;cb]
    inner:REQUESTS[reqID;`cont];
    .[`REQUESTS; (reqID;`cont); :; {[cb;inner;r] rr:$[(::)~inner; r; inner r]; $[.kxgw.isDeferred rr; [.gw.i.compose[.gw.i.lastReq; cb]; rr]; cb rr]}[cb;inner]];
 };

// @desc The continuation strategy (replaces the core's cb .kxgw.dispatch[...]): suspend the
// client (or, inside a continuation, chain for the same client), send the query, run cb on the
// worker's result in .kxgw.callback. Returns .kxgw.deferred. Falls back to the synchronous
// strategy where no suspension is possible (not a direct-call message, console, timer).
.kxgw.dispatchThen:{[target;query;cb]
    if[(target in key .kxgw.handlers) and not target in .kxgw.routed;
        r:.gw.i.local[target;query];
        if[.kxgw.isDeferred r; .gw.i.compose[.gw.i.lastReq; cb]; :r];
        :cb r];
    if[.gw.i.inCont;
        if[(null QR_H) or QR_H=0i; :cb `error`msg!("QR not connected";"")];
        .gw.i.track[target;query;.gw.i.client;cb];
        :.kxgw.deferred];
    if[(not .gw.i.inSync) or .gw.i.suspended or not .gw.i.canDefer;
        .log.warn[("Synchronous .kxgw.queryThen to [%s] (%s): it blocks the GW and bypasses the workers"; string target; .gw.i.syncReason[])];
        :cb .gw.i.syncDispatch[target;query]];
    if[(null QR_H) or QR_H=0i; :cb `error`msg!("QR not connected";"")];
    .gw.i.track[target;query;.z.w;cb];
    .gw.i.suspended::1b;
    .gw.i.suspend[];
    .kxgw.deferred
 };

// @desc Resume a suspended client under protected evaluation (-30! signals if the client is
// gone); a request with no client (console, timer) has nothing to resume
.gw.i.resume:{[handle;isError;result]
    if[null handle; :()];
    @[-30!; (handle; isError; result); {.log.warn["Failed to resume deferred response (client likely gone): ",x]}]
 };

// @desc Callback from a QP — run the continuation if there is one, then resume the suspended
// client with the reply. The row is dropped first, so a chained .kxgw.queryThen in the
// continuation creates a fresh row for the same client and nothing resumes twice. A
// continuation that signals resumes the client with isError=1b and the signal text (what the
// synchronous strategy would have raised); one that returns .kxgw.deferred has chained.
.kxgw.callback:{[reqID;result]
    req:REQUESTS[reqID];
    if[null req`ts; .log.warn["Callback for unknown reqID: ",string reqID]; :()];
    ![`REQUESTS; enlist (=;`reqID;reqID); 0b; `symbol$()];
    client:req`clientHandle; cont:req`cont;
    if[(::)~cont;
        .log.info[("Returning result for reqID [%s] to client [%s]";string reqID;string client)];
        :.gw.i.resume[client; 0b; result]];
    .gw.i.inCont::1b; .gw.i.client::client;
    r:.[{[c;x] (0b; c x)}; (cont;result); {[e] (1b; e)}];
    .gw.i.inCont::0b; .gw.i.client::0Ni;
    if[r 0;
        .log.warn[("Continuation for reqID [%s] failed: %s"; string reqID; r 1)];
        :.gw.i.resume[client; 1b; r 1]];
    if[.kxgw.isDeferred r 1; .log.info[("Continuation for reqID [%s] chained a further query for client [%s]"; string reqID; string client)]; :()];
    .log.info[("Returning continuation result for reqID [%s] to client [%s]";string reqID;string client)];
    .gw.i.resume[client; 0b; r 1];
 };

// @desc Cancel an in-flight request: error to the client, dequeue at the QR
.kxgw.cancel:{[reqID]
    req:REQUESTS[reqID];
    if[null req`ts; :`error`msg!("Unknown reqID";"")];
    .gw.i.resume[req`clientHandle; 1b; "Request cancelled"];
    ![`REQUESTS; enlist (=;`reqID;reqID); 0b; `symbol$()];
    if[not null QR_H; neg[QR_H] (`.qr.dequeue; enlist reqID); neg[QR_H][]];
    .log.info[("Cancelled request [%s]";string reqID)];
    `ok
 };

// @desc In-flight requests this GW is tracking (for tests and operators)
.kxgw.inflight:{[] 0!REQUESTS};

// @desc Timeout sweep
.timer.funcs[`gwTimeout]:{[]
    stale:select from REQUESTS where status=`inflight, ts < .z.P - REQ_TIMEOUT;
    if[count stale;
        staleIDs:exec reqID from stale;
        .log.warn[("Timing out %d stale request(s)";count stale)];
        .gw.i.resume[;1b;"Request timed out"] each exec clientHandle from stale;
        ![`REQUESTS; enlist (in;`reqID;enlist staleIDs); 0b; `symbol$()];
        if[not null QR_H; neg[QR_H] (`.qr.dequeue; staleIDs); neg[QR_H][]];
    ];
 };

// @desc QR loss fails every in-flight request; a departing client's requests are dropped
.hooks.pc[`gwQr]:{[h]
    if[h~QR_H;
        .log.warn["Lost connection to QR"];
        QR_H::0N;
        inflight:select from REQUESTS where status=`inflight;
        if[count inflight;
            .log.warn[("Failing %d inflight request(s) due to QR disconnect";count inflight)];
            .gw.i.resume[;1b;"QR disconnected, request failed"] each exec clientHandle from inflight;
            / enlist: a bare `inflight in a parse tree is a column reference, not the literal
            ![`REQUESTS; enlist (=;`status;enlist `inflight); 0b; `symbol$()]];
    ];
    stale:exec reqID from REQUESTS where clientHandle=h;
    if[count stale;
        .log.warn[("Client [%s] disconnected with %d inflight request(s)";string h;count stale)];
        ![`REQUESTS; enlist (in;`reqID;enlist stale); 0b; `symbol$()]];
 };

.timer.funcs[`gwReconnect]:{[]
    if[null QR_H;
        QR_H::@[hopen; .tls.dial[.cli.host`qrHost; first CLI_ARGS[`qrPort]]; {.log.warn["QR reconnect failed: ",x]; 0N}];
        if[not null QR_H; .log.info["Reconnected to QR"]]];
 };

// @desc Async message handler — the QP callbacks arrive asynchronously
.z.ps:{value x};

// Timer tick must be well below REQ_TIMEOUT for timeouts to fire promptly
system"t 1000";

.metrics.collectors[`gwRequests]:{[]
    byStatus:select cnt:count i by status from REQUESTS;
    oldest:$[0=count REQUESTS; 0Nf; `float$(.z.p - min exec ts from REQUESTS) % 1000000000];
    raze (
        .metrics.g[`gw_requests_inflight;          "Requests currently tracked in REQUESTS.";count REQUESTS];
        .metrics.g[`gw_qr_connected;               "1 if QR_H is a live handle.";not null QR_H];
        .metrics.g[`gw_request_timeout_seconds;    "Configured -reqTimeout, in seconds.";`float$REQ_TIMEOUT % 1000000000];
        .metrics.g[`gw_oldest_request_age_seconds; "Age of the oldest inflight request, seconds; null when none.";oldest]
    )
 };

.log.info["Query-scaling: deferred-sync dispatch through the QR installed"];
