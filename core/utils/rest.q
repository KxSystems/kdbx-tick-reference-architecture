// core/utils/rest.q - shared helpers for the processes that serve REST through kx.rest
// (the core GW with its in-process listener, the query-scaling REST adapters).
//
// kx.rest gives every handler error the same shape, HTTP 500 with
// {"code":"500","text":"internal_error","details":"<signal>"}, and returns whatever a handler
// RETURNS as a 200 body, so an `error`msg dictionary from .kxgw.query used to go out as
// 200 {"error":...}. It also casts an unparseable typed parameter literal to the typed null
// instead of rejecting it (`GET /energy/hdb?d=notadate` reaches the handler with d=0Nd). This
// file makes both REST servers behave the same way, and never answer 200 for an error:
//
//   .restgw.classify[reason]       the error class of a reason text (the tag):
//                                    BAD_REQUEST  validation: unknown target / tier / table /
//                                                 column / parameter, forbidden or unparseable
//                                                 query, table not placed on the target
//                                    UNAVAIL      no live tier connection, router or gateway not
//                                                 connected, no workers
//                                    BUSY         queue full (query-scaling backpressure)
//                                    TIMEOUT      request or database timeout
//                                    CANCEL       the client went away mid-request
//                                    QUERY        the query itself failed on the tier
//   .restgw.tag[reason]            "<TAG>: <reason>" — what a handler signals
//   .restgw.raise[result]          an `error`msg result is signalled tagged; an `all result
//                                  (tier!result) is signalled when EVERY tier failed and is
//                                  returned as is (200, the error slots in the JSON) when only
//                                  some did; anything else is returned unchanged
//   .restgw.require[name;type;v]   a typed parameter that arrived as the typed null (a bad
//                                  literal) or with another type signals BAD_REQUEST
//   .restgw.requireDate[d]         .restgw.require for the partition date `d`
//   .restgw.installBadRequest[]    wraps kx.rest's .z.ph: a 500 whose details carry a tag goes
//                                  out with that tag's status (.restgw.statuses) and the
//                                  code/text/details JSON shape kx.rest's own 400s use
//
//   tag          HTTP  text
//   BAD_REQUEST  400   bad_request
//   UNAVAIL      503   service_unavailable
//   BUSY         503   busy
//   TIMEOUT      504   gateway_timeout
//   CANCEL       500   cancelled
//   QUERY        500   query_failed
//
// Load after kx.rest is initialised; call .restgw.installBadRequest[] after .rest.register and
// before .metrics.install[] (metrics puts its own routes in front of whatever owns .z.ph).

.restgw.badRequestTag:"BAD_REQUEST: ";

// @desc tag -> (status line; text), in the order .restgw.i.ph tries them
.restgw.statuses:`BAD_REQUEST`UNAVAIL`BUSY`TIMEOUT`CANCEL`QUERY!(
    ("400 Bad Request";"bad_request");
    ("503 Service Unavailable";"service_unavailable");
    ("503 Service Unavailable";"busy");
    ("504 Gateway Timeout";"gateway_timeout");
    ("500 Internal Server Error";"cancelled");
    ("500 Internal Server Error";"query_failed"));

// @desc Reason text (anything) -> string. A char atom (one-character reason) becomes a string
// so `like` never sees an atom (R3); a symbol is spelt out; anything else is rendered.
.restgw.i.str:{[r] $[10h=type r; r; -10h=type r; enlist r; -11h=type r; string r; .Q.s1 r]};

// @desc Validation-class message prefixes / fragments (the texts .kxgw.query, the workers and
// the .api.* entry points return; a prefix is matched with "X*", a fragment with "*X*")
.restgw.i.badPrefixes:("Unknown target";"Unknown tier";"Unknown table";"Unknown filter";"Unknown select column";
    "Unknown by column";"Unknown agg column";"Unknown where col";"Missing required param";"Invalid target";
    "Invalid kdb+ literal";"Forbidden";"Only select/exec";"Parse error";"Table is not available on requested target";
    "A tier!query dictionary";"BAD_REQUEST");
.restgw.i.badFragments:(" must be ";" must include a `date` filter";" cannot be empty";"params must be");

// @desc The error class (tag) of a reason text
.restgw.classify:{[reason]
    r:.restgw.i.str reason;
    $[any r like/: .restgw.i.badPrefixes,\:"*";   `BAD_REQUEST;
      any r like/: ("*",/:.restgw.i.badFragments),\:"*"; `BAD_REQUEST;
      r like "Server busy*";                       `BUSY;
      r like "*timed out*";                        `TIMEOUT;
      r like "No available*";                      `UNAVAIL;
      r like "No QP workers*";                     `UNAVAIL;
      r like "*not connected*";                    `UNAVAIL;
      r like "*disconnected*";                     `UNAVAIL;
      r like "*cancelled*";                        `CANCEL;
                                                   `QUERY]
 };

// @desc Reason -> tagged text ("UNAVAIL: No available HDB"). A reason that already carries a
// tag is left alone, so a tagged signal re-raised through .restgw.tag is not tagged twice.
.restgw.tag:{[reason]
    r:.restgw.i.str reason;
    if[any r like/: string[key .restgw.statuses],\:": *"; :r];
    string[.restgw.classify r],": ",r
 };

// @desc Is x an `error`msg dictionary (the shape every GW / worker / .api.* error takes)?
.restgw.isError:{[x] $[99h=type x; $[11h=type key x; `error in key x; 0b]; 0b]};

// @desc The reason text of an error dictionary: the error, with the msg when there is one
// ("HDB query failed: nosuchtable")
.restgw.reason:{[e]
    r:.restgw.i.str e`error;
    m:$[`msg in key e; .restgw.i.str e`msg; ""];
    $[count m; r,": ",m; r]
 };

// @desc Signal an error result tagged, so kx.rest's 500 carries the class in `details` and
// .restgw.i.ph gives it the right status. Three shapes:
//   `error`msg!...            signalled with its class
//   tier!result (an `all)     every tier failed -> signalled; the class is the common one when
//                             the tiers agree, else QUERY; the details name each tier.
//                             Some tiers failed -> returned as is: 200 with the error
//                             dictionaries in their slots, the caller sees which tiers answered
//   anything else             returned unchanged
.restgw.raise:{[res]
    if[not 99h=type res; :res];
    if[.restgw.isError res; '.restgw.tag .restgw.reason res];
    if[not 11h=type key res; :res];                     / a keyed table
    bad:.restgw.isError each value res;
    if[not all bad; :res];
    if[0=count bad; :res];
    reasons:.restgw.reason each value res;
    classes:distinct .restgw.classify each reasons;
    cls:$[1=count classes; first classes; `QUERY];
    '(string cls),": every tier failed: ","; " sv (string key res),'": ",/:reasons
 };

// @desc Type names for the parameter guard messages
.restgw.i.typeNames:(neg 1 2 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19h)!(
    "boolean";"guid";"byte";"short";"int";"long";"real";"float";"char";"symbol";
    "timestamp (2026.04.17D15:30:00.000000000)";"month (2026.04m)";"date (YYYY.MM.DD)";"datetime";
    "timespan (0D15:30:00.000000000)";"minute (15:30)";"second (15:30:00)";"time (15:30:00.000)");

// @desc Required typed parameter: kx.rest hands the handler the typed null when the literal
// did not parse, so a null (or a value of another type: a string, a list — R1) signals a
// BAD_REQUEST-tagged error; the value is returned otherwise.
//
// @param name  {symbol}  Parameter name, for the message
// @param t     {short}   Expected atom type (-14h date, -16h timespan ...)
// @param v     {*}       The value kx.rest passed
.restgw.require:{[name;t;v]
    tn:$[t in key .restgw.i.typeNames; .restgw.i.typeNames t; "value of type ",string t];
    msg:.restgw.badRequestTag,string[name]," must be a valid ",$[-14h=t; "partition date (YYYY.MM.DD)"; tn];
    if[not t=type v; 'msg];
    if[null v; 'msg];
    v
 };

// @desc Required partition date for an HDB route
.restgw.requireDate:{[d] .restgw.require[`d;-14h;d]};

// @desc A kx.rest 500 whose details carry a tag goes out with that tag's status and text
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
    if[not 10h=type d; :r];                             / R2: a non-string details passes through
    tags:key .restgw.statuses;
    hit:where d like/: string[tags],\:": *";
    if[0=count hit; :r];
    st:.restgw.statuses tags first hit;
    .h.hn[st 0; `json; .j.j `code`text`details!(3#st 0;st 1;d)]
 };

// Idempotent, like .metrics.install: never capture our own handler as the previous owner
.restgw.installBadRequest:{[]
    if[not .z.ph~.restgw.i.ph; .restgw.i.prevPh:$[`ph in key `.z; .z.ph; .restgw.i.prevPh]];
    .z.ph:.restgw.i.ph;
    1b
 };
