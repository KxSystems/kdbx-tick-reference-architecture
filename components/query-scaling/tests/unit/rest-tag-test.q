// components/query-scaling/tests/unit/rest-tag-test.q — .restgw.tag from src/rest-gw.q: the
// reason -> HTTP error tag mapping the REST adapters put in kx.rest's 500 `details` (BUSY /
// TIMEOUT / UNAVAIL / CANCEL / QUERY), loaded by definition (rest-gw.q connects to the GW at
// load). Routing (.qr.*, the GW dispatch replacement) is covered by routing-test.q.
// Run through: q tests/unit/run-unit.q -suite rest-tag -q
.ut.loadDefs["components/query-scaling/src/rest-gw.q"; enlist `.restgw.tag];

.ut.feature ".restgw.tag";
.ut.match["Server busy -> BUSY"; {.restgw.tag "Server busy: queue depth 100"}; "BUSY: Server busy: queue depth 100"];
.ut.match["timed out -> TIMEOUT"; {.restgw.tag "Query timed out after 30s"}; "TIMEOUT: Query timed out after 30s"];
.ut.match["No available <tier> -> UNAVAIL"; {.restgw.tag "No available HDB"}; "UNAVAIL: No available HDB"];
.ut.match["cancelled -> CANCEL"; {.restgw.tag "Request cancelled by client disconnect"}; "CANCEL: Request cancelled by client disconnect"];
.ut.match["QR not connected -> UNAVAIL"; {.restgw.tag "QR not connected"}; "UNAVAIL: QR not connected"];
.ut.match["QR disconnected -> UNAVAIL"; {.restgw.tag "QR disconnected mid-query"}; "UNAVAIL: QR disconnected mid-query"];
.ut.match["anything else -> QUERY"; {.restgw.tag "type"}; "QUERY: type"];
.ut.match["a symbol reason is stringified"; {.restgw.tag `nyi}; "QUERY: nyi"];
// R3 (see the report): a one-char reason is a char atom; `10h=abs type` accepts it but `like`
// then signals 'type on the atom. q error texts are never one character, so pinned as is.
.ut.err["(R3) a char-atom reason signals type"; {.restgw.tag "x"}; "type"];
.ut.match["a non-text reason is rendered with .Q.s1"; {.restgw.tag `error`msg!("HDB query failed";"length")}; "QUERY: `error`msg!(\"HDB query failed\";\"length\")"];
.ut.match["the Server busy prefix must be at the start"; {.restgw.tag "not a Server busy message"}; "QUERY: not a Server busy message"];
.ut.match["an empty reason"; {.restgw.tag ""}; "QUERY: "];
.ut.true["every tag is one of the five the core's rest.q documents"; {all {(first ":" vs .restgw.tag x) in ("BUSY";"TIMEOUT";"UNAVAIL";"CANCEL";"QUERY")} each ("Server busy";"x timed out";"No available RDB";"cancelled";"QR not connected";"other")}];
