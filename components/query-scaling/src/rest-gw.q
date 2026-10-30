// components/query-scaling/src/rest-gw.q - REST adapter
//
// Thin HTTP -> q-IPC adapter. N instances share one HTTP port through SO_REUSEPORT (q `-p rp,PORT`;
// the Linux kernel distributes connections across them). Each endpoint handler calls
// .restgw.query, which makes a synchronous q-IPC call to the GW; the GW's deferred-sync
// dispatch blocks this call until the worker answers, so queuing, backpressure, timeout and
// cancellation semantics are inherited from the GW with no duplication here.
//
// Errors come back tagged so HTTP clients can tell BUSY (retry) from TIMEOUT / UNAVAIL
// (transient) from QUERY (your query); a malformed required date is BAD_REQUEST (HTTP 400,
// core/utils/rest.q).
//
// q components/query-scaling/src/rest-gw.q -p rp,$REST_PORT -gwPort $GW_PORT [-gwHost h] \
//     -analyticsDir $ANALYTIC_DIR -procName REST_GW_i

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing REST_GW"];

.restgw.gwTarget:.tls.dial[.cli.host`gwHost; first CLI_ARGS[`gwPort]];

.restgw.connectGWWithRetry:{[maxRetries]
    i:0; h:0N;
    while[(i < maxRetries) and null h;
        h:@[hopen; .restgw.gwTarget; {.log.warn[x]; 0N}];
        if[null h;
            delay:(0.1 * 2 xexp i) + 0.1 * first 1?1f;
            .log.warn[("GW connect attempt %d/%d failed, retrying in %s ms";i+1;maxRetries;string`long$1000*delay)];
            system"sleep ",string delay];
        i+:1];
    if[null h; .ra.fatal["Failed to connect to GW after ",string[maxRetries]," attempts"]];
    h
 };
GW_H:.restgw.connectGWWithRetry[10];
.log.info[("Connected to GW on port [%s]";first CLI_ARGS[`gwPort])];

// @desc Reason -> HTTP error tag
.restgw.tag:{[reason]
    r:$[10h=abs type reason; reason; -11h=type reason; string reason; .Q.s1 reason];
    $[r like "Server busy*";      "BUSY: ",r;
      r like "*timed out*";        "TIMEOUT: ",r;
      r like "No available*";      "UNAVAIL: ",r;
      r like "*cancelled*";        "CANCEL: ",r;
      r like "QR not connected*";  "UNAVAIL: ",r;
      r like "QR disconnected*";   "UNAVAIL: ",r;
                                   "QUERY: ",r]
 };

// @desc Delegate to the GW; an `error`msg result (or a thrown timeout/cancel) is re-raised
// tagged so kx.rest returns HTTP 500 with the tag in `details`
.restgw.query:{[target;query]
    if[(null GW_H) or GW_H=0i; .log.warn["REST call but GW not connected"]; '"UNAVAIL: gateway not connected"];
    res:@[GW_H; (`.kxgw.query; target; query); {[e] `error`msg!(e;"")}];
    if[99h=type res; if[`error in key res;
        .log.warn[("REST query failed: error=%s msg=%s";.Q.s1 res`error;.Q.s1 res`msg)];
        '.restgw.tag[res`error]]];
    res
 };

.hooks.pc[`restgwGw]:{[h] if[h~GW_H; .log.warn["Lost connection to GW"]; GW_H::0N]};
.timer.funcs[`restgwReconnect]:{[]
    if[null GW_H;
        GW_H::@[hopen; .restgw.gwTarget; {.log.warn["GW reconnect failed: ",x]; 0N}];
        if[not null GW_H; .log.info["Reconnected to GW"]]];
 };
.timer.funcs[`gc]:{[] .Q.gc[]};

// ── REST server ──────────────────────────────────────────────────────────
.log.info["Initializing REST server"];
.rest:use`kx.rest;
.rest.init enlist[`autoBind]!enlist[1b];
.ra.load .ra.corePath"utils/rest.q";              // .restgw.requireDate for the analytics handlers
.main.loadDir["Analytics"; first CLI_ARGS[`analyticsDir]];
if[not `endpoints in key `; .ra.fatal["Analytics files defined no .endpoints entries"]];
.log.info["Registering endpoints:\t",.j.j value 1_.endpoints[;`endpoint]];
.rest.register ./: value value each 1_.endpoints;
// kx.rest replaces .z.ph wholesale — map BAD_REQUEST signals to 400 (core/utils/rest.q), then
// put the metrics routes back in front of it
.restgw.installBadRequest[];
.metrics.install[];

// ── Extension point ──────────────────────────────────────────────────────
.ra.extend[];

// 1s: reactive reconnection to the GW
system"t 1000";

.log.info[("REST_GW successfully initialized on port [%s]";`long$first system"p")];

.metrics.collectors[`restgw]:{[] .metrics.g[`restgw_gw_connected; "1 if GW_H is a live handle.";not (null GW_H) or GW_H=0i]};
.metrics.ready:{[] not (null GW_H) or GW_H=0i};
