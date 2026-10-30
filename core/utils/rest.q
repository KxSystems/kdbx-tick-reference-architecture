// core/utils/rest.q - shared helpers for the processes that serve REST through kx.rest
// (the core GW with its in-process listener, the query-scaling REST adapters).
//
// kx.rest casts an unparseable parameter literal to the typed null instead of rejecting it:
// `GET /energy/hdb?d=notadate` reaches the handler with d=0Nd and `date=0Nd` matches nothing,
// so the client saw 200 []. A missing required parameter is a 400 ("missing"), only the
// malformed literal was lenient. The module maps a handler signal to HTTP 500 and offers no
// 4xx path, so the guard works in two halves: .restgw.requireDate signals a BAD_REQUEST-tagged
// error from the handler, and .restgw.installBadRequest wraps kx.rest's .z.ph so that a 500
// whose details carry the tag goes out as 400 bad_request (same tag style as .restgw.tag:
// BUSY / TIMEOUT / UNAVAIL / CANCEL / QUERY).
//
// Load after kx.rest is initialised; call .restgw.installBadRequest[] after .rest.register and
// before .metrics.install[] (metrics puts its own routes in front of whatever owns .z.ph).

.restgw.badRequestTag:"BAD_REQUEST: ";

// @desc Required partition date for an HDB route: signals a tagged error when the literal
// did not parse (kx.rest hands the handler a null), returns the date otherwise
.restgw.requireDate:{[d]
    if[(not -14h=type d) or null d; '.restgw.badRequestTag,"d must be a valid partition date (YYYY.MM.DD)"];
    d
 };

// @desc A kx.rest 500 whose details carry the BAD_REQUEST tag becomes a 400 bad_request
.restgw.i.prevPh:{.h.hn["404 Not Found"; `txt; "not found\n"]};
.restgw.i.ph:{[x]
    r:.restgw.i.prevPh x;
    if[not 10h=type r; :r];
    if[not r like "HTTP/1.1 500*"; :r];
    sep:ss[r; "\r\n\r\n"];
    if[0=count sep; :r];
    body:@[.j.k; (4+first sep)_r; {()}];
    if[not 99h=type body; :r];
    if[not `details in key body; :r];
    d:body`details;
    if[not (10h=type d) and d like .restgw.badRequestTag,"*"; :r];
    .h.hn["400 Bad Request"; `json; .j.j `code`text`details!("400";"bad_request";d)]
 };

// Idempotent, like .metrics.install: never capture our own handler as the previous owner
.restgw.installBadRequest:{[]
    if[not .z.ph~.restgw.i.ph; .restgw.i.prevPh:$[`ph in key `.z; .z.ph; .restgw.i.prevPh]];
    .z.ph:.restgw.i.ph;
    1b
 };
