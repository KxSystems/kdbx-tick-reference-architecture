// components/query-scaling/tests/unit/rest-tag-test.q — the REST adapter's error path
// (src/rest-gw.q .restgw.query) against the shared classification in core/utils/rest.q: the
// reason -> tag mapping the adapters put in kx.rest's 500 `details` (BAD_REQUEST / BUSY /
// TIMEOUT / UNAVAIL / CANCEL / QUERY, each with its HTTP status), and the adapter's own
// handling of a GW result (an error dictionary is signalled tagged, a tier dictionary with
// every slot failed is signalled, a partial one is returned, the not-connected guard). The
// adapter is loaded by definition (rest-gw.q connects to the GW at load) over the real rest.q;
// the GW handle is a lambda that returns a canned result. Routing (.qr.*, the GW dispatch
// replacement) is covered by routing-test.q.
// Run through: q tests/unit/run-unit.q -suite rest-tag -q
system"l ",.ut.home,"/core/utils/rest.q";
LOGS:(); .log.warn:{[x] LOGS,:enlist x};
.ut.loadDefs["components/query-scaling/src/rest-gw.q"; enlist `.restgw.query];

.ut.feature ".restgw.tag (core/utils/rest.q, shared with the core GW)";
.ut.match["Server busy -> BUSY"; {.restgw.tag "Server busy: queue depth 100"}; "BUSY: Server busy: queue depth 100"];
.ut.match["timed out -> TIMEOUT"; {.restgw.tag "Query timed out after 30s"}; "TIMEOUT: Query timed out after 30s"];
.ut.match["No available <tier> -> UNAVAIL"; {.restgw.tag "No available HDB"}; "UNAVAIL: No available HDB"];
.ut.match["cancelled -> CANCEL"; {.restgw.tag "Request cancelled by client disconnect"}; "CANCEL: Request cancelled by client disconnect"];
.ut.match["QR not connected -> UNAVAIL"; {.restgw.tag "QR not connected"}; "UNAVAIL: QR not connected"];
.ut.match["QR disconnected -> UNAVAIL"; {.restgw.tag "QR disconnected mid-query"}; "UNAVAIL: QR disconnected mid-query"];
.ut.match["Unknown target (a worker's answer for a target with no executor) -> BAD_REQUEST"; {.restgw.tag "Unknown target: searchVecGpu"}; "BAD_REQUEST: Unknown target: searchVecGpu"];
.ut.match["anything else -> QUERY"; {.restgw.tag "type"}; "QUERY: type"];
.ut.match["a symbol reason is stringified"; {.restgw.tag `nyi}; "QUERY: nyi"];
// R3 (reports/2026-10-30-contract-unit.md) fixed: a one-char reason is a char atom; it is now
// made a string before `like` sees it
.ut.match["(R3 fixed) a char-atom reason is tagged QUERY, not a 'type"; {.restgw.tag "x"}; "QUERY: x"];
.ut.match["a non-text reason is rendered with .Q.s1"; {.restgw.tag `error`msg!("HDB query failed";"length")}; "QUERY: `error`msg!(\"HDB query failed\";\"length\")"];
.ut.match["the Server busy prefix must be at the start"; {.restgw.tag "not a Server busy message"}; "QUERY: not a Server busy message"];
.ut.match["an empty reason"; {.restgw.tag ""}; "QUERY: "];
.ut.true["every tag is one of the six the core's rest.q maps to a status"; {all {(`$first ":" vs .restgw.tag x) in `BAD_REQUEST`BUSY`TIMEOUT`UNAVAIL`CANCEL`QUERY} each ("Server busy";"x timed out";"No available RDB";"cancelled";"QR not connected";"Unknown table: t";"other")}];
.ut.match["the statuses the adapter's tags map to"; {.restgw.statuses[`BAD_REQUEST`UNAVAIL`BUSY`TIMEOUT`CANCEL`QUERY][;0]}; ("400 Bad Request";"503 Service Unavailable";"503 Service Unavailable";"504 Gateway Timeout";"500 Internal Server Error";"500 Internal Server Error")];

.ut.feature ".restgw.query (the adapter): GW result -> reply or tagged signal";
GW_H:{[m] RESULT};                                     / the GW handle: a lambda in place of the int
RESULT:([] a:1 2);
.ut.match["a table from the GW is returned"; {.restgw.query[`rdb; "select from energy"]}; ([] a:1 2)];
RESULT:`rdb`hdb!(([] a:1 2);([] a:3 4));
.ut.match["an `all result with every tier answering is returned"; {.restgw.query[`all; "select from energy"]}; `rdb`hdb!(([] a:1 2);([] a:3 4))];
RESULT:`error`msg!("No available HDB";"");
.ut.err["a tier with no live connection -> UNAVAIL"; {.restgw.query[`hdb; "1"]}; "UNAVAIL: No available HDB"];
.ut.true["and the failure is logged"; {any .ut.like[;"*REST query failed: error=*No available HDB*"] each {$[10h=type x; x; .Q.s1 x]} each LOGS}];
RESULT:`error`msg!("Server busy, queue full";"");
.ut.err["the router's queue-full rejection -> BUSY"; {.restgw.query[`rdb; "1"]}; "BUSY: Server busy, queue full"];
RESULT:`error`msg!("QR not connected";"");
.ut.err["GW without its router -> UNAVAIL"; {.restgw.query[`rdb; "1"]}; "UNAVAIL: QR not connected"];
RESULT:`error`msg!("Unknown target: idb; expected one of all, rdb, hdb";"");
.ut.err["an unknown target -> BAD_REQUEST"; {.restgw.query[`idb; "1"]}; "BAD_REQUEST: Unknown target: idb*"];
RESULT:`error`msg!("HDB query failed";"nosuchtable");
.ut.err["a query that failed on the tier -> QUERY with the q error"; {.restgw.query[`hdb; "select from nosuchtable"]}; "QUERY: HDB query failed: nosuchtable"];
RESULT:`rdb`hdb!(`error`msg!("RDB query failed";"nosuchtable");`error`msg!("HDB query failed";"nosuchtable"));
.ut.err["an `all result where every tier failed -> signalled, naming each tier"; {.restgw.query[`all; "select from nosuchtable"]}; "QUERY: every tier failed: rdb: RDB query failed: nosuchtable; hdb: HDB query failed: nosuchtable"];
RESULT:`rdb`hdb!(([] a:1 2);`error`msg!("No available HDB";""));
.ut.match["an `all result where one tier failed is returned with the error slot (200)"; {.restgw.query[`all; "select from energy"]}; `rdb`hdb!(([] a:1 2);`error`msg!("No available HDB";""))];
GW_H:{[m] '"Request timed out after 0D00:00:06"};
.ut.err["a timeout the GW throws is wrapped and tagged TIMEOUT"; {.restgw.query[`rdb; "system\"sleep 9\""]}; "TIMEOUT: Request timed out after 0D00:00:06"];
GW_H:{[m] '"Request cancelled by client disconnect"};
.ut.err["a cancellation the GW throws is tagged CANCEL"; {.restgw.query[`rdb; "1"]}; "CANCEL: Request cancelled by client disconnect"];
GW_H:0N;
.ut.err["no GW handle -> UNAVAIL before any call"; {.restgw.query[`rdb; "1"]}; "UNAVAIL: gateway not connected"];
GW_H:0i;
.ut.err["a zero handle (the GW connect never happened) -> UNAVAIL too"; {.restgw.query[`rdb; "1"]}; "UNAVAIL: gateway not connected"];
