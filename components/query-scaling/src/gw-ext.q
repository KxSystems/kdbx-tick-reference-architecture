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

// @desc Request tracking — reqID -> the suspended client handle
REQUESTS:([reqID:`guid$()] clientHandle:`int$(); ts:`timestamp$(); status:`$());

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

// @desc The deferred-sync dispatch strategy (replaces the core's synchronous one)
.kxgw.dispatch:{[target;query]
    if[(null QR_H) or QR_H=0i; .log.warn["QR not connected"]; :`error`msg!("QR not connected";"")];
    reqID:first -1?0Ng;
    `REQUESTS upsert (reqID; .z.w; .z.P; `inflight);
    .log.info[("Received query [%s] target [%s] from client [%s]";string reqID;string target;string .z.w)];
    neg[QR_H] (`.qr.dispatch; reqID; query; target); neg[QR_H][];
    -30!(::)
 };

// @desc Resume a suspended client under protected evaluation (-30! signals if the client is gone)
.gw.i.resume:{[handle;isError;result]
    @[-30!; (handle; isError; result); {.log.warn["Failed to resume deferred response (client likely gone): ",x]}]
 };

// @desc Callback from a QP — resume the suspended client
.kxgw.callback:{[reqID;result]
    req:REQUESTS[reqID];
    if[null req`clientHandle; .log.warn["Callback for unknown reqID: ",string reqID]; :()];
    .log.info[("Returning result for reqID [%s] to client [%s]";string reqID;string req`clientHandle)];
    .gw.i.resume[req`clientHandle; 0b; result];
    ![`REQUESTS; enlist (=;`reqID;reqID); 0b; `symbol$()];
 };

// @desc Cancel an in-flight request: error to the client, dequeue at the QR
.kxgw.cancel:{[reqID]
    req:REQUESTS[reqID];
    if[null req`clientHandle; :`error`msg!("Unknown reqID";"")];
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
            ![`REQUESTS; enlist (=;`status;`inflight); 0b; `symbol$()]];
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
