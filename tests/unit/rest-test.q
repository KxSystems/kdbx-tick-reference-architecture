// tests/unit/rest-test.q — core/utils/rest.q: the typed-parameter guards (.restgw.require /
// .restgw.requireDate), the error classification (.restgw.classify / .restgw.tag), the error
// dictionary -> tagged signal rule (.restgw.raise, single tier and `all) and the kx.rest 500 ->
// status rewrite (.restgw.installBadRequest / .restgw.i.ph: 400 / 503 / 504 / 500 by tag)
// rest.q has no load-time dependencies; kx.rest is never loaded — the previous .z.ph owner is
// stubbed with handlers that return the HTTP strings kx.rest would.
// Run through: q tests/unit/run-unit.q -suite rest -q
system"l ",.ut.home,"/core/utils/rest.q";

.ut.feature ".restgw.requireDate";
.ut.match["a valid date is returned unchanged"; {.restgw.requireDate 2026.04.01}; 2026.04.01];
.ut.err["a null date (kx.rest's cast of an unparseable literal) signals the tagged error"; {.restgw.requireDate 0Nd}; "BAD_REQUEST: d must be a valid partition date (YYYY.MM.DD)"];
// R1 (reports/2026-10-30-contract-unit.md) fixed: the type test runs before the null test, so a
// string or a list is a BAD_REQUEST like any other wrong value, never 'type
.ut.err["a string is not a date (R1 fixed: the tagged error, not 'type)"; {.restgw.requireDate "2026.04.01"}; "BAD_REQUEST: d must be a valid partition date (YYYY.MM.DD)"];
.ut.err["a timestamp is not a date"; {.restgw.requireDate .z.p}; "BAD_REQUEST: *"];
.ut.err["a date list is not a date (R1 fixed)"; {.restgw.requireDate 2026.04.01 2026.04.02}; "BAD_REQUEST: *"];
.ut.err["a generic null signals"; {.restgw.requireDate (::)}; "BAD_REQUEST: *"];
.ut.true["the tag is the one the rewrite looks for"; {.restgw.badRequestTag~"BAD_REQUEST: "}];

.ut.feature ".restgw.require (any typed parameter)";
.ut.match["a valid timespan is returned unchanged"; {.restgw.require[`t1;-16h;0D01:02:03]}; 0D01:02:03];
.ut.err["a null timespan (kx.rest's cast of ?t1=garbage) signals BAD_REQUEST naming the parameter and the type"; {.restgw.require[`t1;-16h;0Nn]}; "BAD_REQUEST: t1 must be a valid timespan (0D15:30:00.000000000)"];
.ut.err["a value of another type signals BAD_REQUEST"; {.restgw.require[`t2;-16h;12:00]}; "BAD_REQUEST: t2 must be a valid timespan*"];
.ut.err["a string signals BAD_REQUEST"; {.restgw.require[`t2;-16h;"0D01:00"]}; "BAD_REQUEST: t2 must be*"];
.ut.err["a null symbol signals when the symbol is required"; {.restgw.require[`s;-11h;`]}; "BAD_REQUEST: s must be a valid symbol"];
.ut.match["a symbol is returned"; {.restgw.require[`s;-11h;`A]}; `A];
.ut.err["a null long signals with the type name"; {.restgw.require[`n;-7h;0N]}; "BAD_REQUEST: n must be a valid long"];
.ut.err["an unknown type code still names the parameter"; {.restgw.require[`x;-99h;0N]}; "BAD_REQUEST: x must be a valid value of type -99"];
.ut.err["the date guard is .restgw.require with the partition-date wording"; {.restgw.require[`d;-14h;0Nd]}; "BAD_REQUEST: d must be a valid partition date (YYYY.MM.DD)"];

.ut.feature ".restgw.classify";
.ut.match["Unknown target -> BAD_REQUEST"; {.restgw.classify "Unknown target: idb; expected one of all, rdb, hdb"}; `BAD_REQUEST];
.ut.match["Unknown tier(s) -> BAD_REQUEST"; {.restgw.classify "Unknown tier(s) in query dictionary: nope"}; `BAD_REQUEST];
.ut.match["Unknown table -> BAD_REQUEST"; {.restgw.classify "Unknown table: nosuch"}; `BAD_REQUEST];
.ut.match["Unknown filter column -> BAD_REQUEST"; {.restgw.classify "Unknown filter column(s) for energy: foo"}; `BAD_REQUEST];
.ut.match["Missing required param -> BAD_REQUEST"; {.restgw.classify "Missing required param: table"}; `BAD_REQUEST];
.ut.match["Invalid target -> BAD_REQUEST"; {.restgw.classify "Invalid target: must be one of all, rdb, hdb"}; `BAD_REQUEST];
.ut.match["Table is not available on requested target -> BAD_REQUEST"; {.restgw.classify "Table is not available on requested target: content"}; `BAD_REQUEST];
.ut.match["Only select/exec -> BAD_REQUEST"; {.restgw.classify "Only select/exec queries allowed; got head: !"}; `BAD_REQUEST];
.ut.match["Forbidden -> BAD_REQUEST"; {.restgw.classify "Forbidden function in query: system"}; `BAD_REQUEST];
.ut.match["Parse error -> BAD_REQUEST"; {.restgw.classify "Parse error: ("}; `BAD_REQUEST];
.ut.match["Invalid kdb+ literal -> BAD_REQUEST"; {.restgw.classify "Invalid kdb+ literal 'x' for type 'd': type"}; `BAD_REQUEST];
.ut.match["'must be' (a parameter type rule) -> BAD_REQUEST"; {.restgw.classify "table must be a symbol"}; `BAD_REQUEST];
.ut.match["a missing date filter -> BAD_REQUEST"; {.restgw.classify "HDB queries on 'energy' must include a `date` filter to avoid scanning every partition"}; `BAD_REQUEST];
.ut.match["an already-tagged BAD_REQUEST text -> BAD_REQUEST"; {.restgw.classify "BAD_REQUEST: d must be a valid partition date (YYYY.MM.DD)"}; `BAD_REQUEST];
.ut.match["No available <tier> -> UNAVAIL"; {.restgw.classify "No available HDB"}; `UNAVAIL];
.ut.match["No QP workers available -> UNAVAIL"; {.restgw.classify "No QP workers available"}; `UNAVAIL];
.ut.match["QR not connected -> UNAVAIL"; {.restgw.classify "QR not connected"}; `UNAVAIL];
.ut.match["gateway not connected -> UNAVAIL"; {.restgw.classify "gateway not connected"}; `UNAVAIL];
.ut.match["QR disconnected -> UNAVAIL"; {.restgw.classify "QR disconnected mid-query"}; `UNAVAIL];
.ut.match["Server busy -> BUSY"; {.restgw.classify "Server busy, queue full"}; `BUSY];
.ut.match["the Server busy prefix must be at the start"; {.restgw.classify "not a Server busy message"}; `QUERY];
.ut.match["timed out -> TIMEOUT"; {.restgw.classify "Request timed out after 0D00:00:06"}; `TIMEOUT];
.ut.match["cancelled -> CANCEL"; {.restgw.classify "Request cancelled by client disconnect"}; `CANCEL];
.ut.match["<TIER> query failed -> QUERY"; {.restgw.classify "HDB query failed: nosuchtable"}; `QUERY];
.ut.match["Query execution failed -> QUERY"; {.restgw.classify "Query execution failed: length"}; `QUERY];
.ut.match["a bare q error -> QUERY"; {.restgw.classify "type"}; `QUERY];
.ut.match["an empty reason -> QUERY"; {.restgw.classify ""}; `QUERY];
.ut.match["a symbol reason is classified by its text"; {.restgw.classify `$"No available RDB"}; `UNAVAIL];
.ut.match["a one-char reason (char atom) is classified, not a 'type (R3)"; {.restgw.classify "x"}; `QUERY];
.ut.true["every class has a status"; {all (distinct .restgw.classify each ("Unknown target: x";"No available RDB";"Server busy";"x timed out";"cancelled";"other")) in key .restgw.statuses}];

.ut.feature ".restgw.tag";
.ut.match["Server busy -> BUSY"; {.restgw.tag "Server busy: queue depth 100"}; "BUSY: Server busy: queue depth 100"];
.ut.match["timed out -> TIMEOUT"; {.restgw.tag "Query timed out after 30s"}; "TIMEOUT: Query timed out after 30s"];
.ut.match["No available <tier> -> UNAVAIL"; {.restgw.tag "No available HDB"}; "UNAVAIL: No available HDB"];
.ut.match["Unknown target -> BAD_REQUEST"; {.restgw.tag "Unknown target: idb; expected one of all, rdb, hdb"}; "BAD_REQUEST: Unknown target: idb; expected one of all, rdb, hdb"];
.ut.match["anything else -> QUERY"; {.restgw.tag "type"}; "QUERY: type"];
.ut.match["a symbol reason is stringified"; {.restgw.tag `nyi}; "QUERY: nyi"];
.ut.match["(R3 fixed) a char-atom reason is tagged, not a 'type"; {.restgw.tag "x"}; "QUERY: x"];
.ut.match["a non-text reason is rendered with .Q.s1"; {.restgw.tag `error`msg!("HDB query failed";"length")}; "QUERY: `error`msg!(\"HDB query failed\";\"length\")"];
.ut.match["an already-tagged text is not tagged twice"; {.restgw.tag "UNAVAIL: gateway not connected"}; "UNAVAIL: gateway not connected"];
.ut.match["an empty reason"; {.restgw.tag ""}; "QUERY: "];
.ut.true["every tag is one the status table knows"; {all {(`$first ":" vs .restgw.tag x) in key .restgw.statuses} each ("Server busy";"x timed out";"No available RDB";"cancelled";"QR not connected";"Unknown table: t";"other")}];

.ut.feature ".restgw.isError / .restgw.reason";
.ut.true["an `error`msg dictionary is an error"; {.restgw.isError `error`msg!("No available HDB";"")}];
.ut.false["a table is not"; {.restgw.isError ([] a:1 2)}];
.ut.false["a keyed table is not (its key is a table, not symbols)"; {.restgw.isError ([s:`a`b] v:1 2)}];
.ut.false["a tier-keyed dictionary is not an error itself"; {.restgw.isError `rdb`hdb!(1;2)}];
.ut.false["an atom is not"; {.restgw.isError 42}];
.ut.match["the reason is the error text alone when msg is empty"; {.restgw.reason `error`msg!("No available HDB";"")}; "No available HDB"];
.ut.match["the reason carries the msg when there is one"; {.restgw.reason `error`msg!("HDB query failed";"nosuchtable")}; "HDB query failed: nosuchtable"];
.ut.match["a symbol error and msg are spelt out"; {.restgw.reason `error`msg!(`type;`x)}; "type: x"];
.ut.match["a dictionary without msg"; {.restgw.reason (enlist `error)!enlist "boom"}; "boom"];

.ut.feature ".restgw.raise";
.ut.match["a table is returned unchanged"; {.restgw.raise ([] a:1 2)}; ([] a:1 2)];
.ut.match["a keyed table is returned unchanged"; {.restgw.raise ([s:`a`b] v:1 2)}; ([s:`a`b] v:1 2)];
.ut.match["an atom is returned unchanged"; {.restgw.raise 7}; 7];
.ut.match["an `all result with no error slot is returned unchanged"; {.restgw.raise `rdb`hdb!(1;2)}; `rdb`hdb!(1;2)];
.ut.err["an `error`msg result is signalled with its class"; {.restgw.raise `error`msg!("No available HDB";"")}; "UNAVAIL: No available HDB"];
.ut.err["a tier failure is QUERY and carries the q error"; {.restgw.raise `error`msg!("HDB query failed";"nosuchtable")}; "QUERY: HDB query failed: nosuchtable"];
.ut.err["an unknown target is BAD_REQUEST"; {.restgw.raise `error`msg!("Unknown target: idb; expected one of all, rdb, hdb";"")}; "BAD_REQUEST: Unknown target: idb*"];
.ut.err["a queue-full rejection is BUSY"; {.restgw.raise `error`msg!("Server busy, queue full";"")}; "BUSY: Server busy, queue full"];
.ut.err["a thrown timeout wrapped by the adapter is TIMEOUT"; {.restgw.raise `error`msg!("Request timed out after 0D00:00:06";"")}; "TIMEOUT: *"];
.ut.err["every tier failed -> signalled, naming each tier"; {.restgw.raise `rdb`hdb!(`error`msg!("No available RDB";"");`error`msg!("No available HDB";""))}; "UNAVAIL: every tier failed: rdb: No available RDB; hdb: No available HDB"];
.ut.err["every tier failed with one class -> that class (QUERY)"; {.restgw.raise `rdb`hdb!(`error`msg!("RDB query failed";"nosuchtable");`error`msg!("HDB query failed";"nosuchtable"))}; "QUERY: every tier failed: rdb: RDB query failed: nosuchtable; hdb: HDB query failed: nosuchtable"];
.ut.err["every tier failed with mixed classes -> QUERY"; {.restgw.raise `rdb`hdb!(`error`msg!("No available RDB";"");`error`msg!("HDB query failed";"type"))}; "QUERY: every tier failed: *"];
.ut.match["some tiers failed -> returned as is (200 with the error slots)"; {.restgw.raise `rdb`hdb!(([] a:1 2);`error`msg!("No available HDB";""))}; `rdb`hdb!(([] a:1 2);`error`msg!("No available HDB";""))];
.ut.match["one tier of one failed is still every tier"; {@[.restgw.raise; (enlist `hdb)!enlist `error`msg!("No available HDB";""); {x}]}; "UNAVAIL: every tier failed: hdb: No available HDB"];
.ut.match["an empty `all result is returned unchanged"; {.restgw.raise (`symbol$())!()}; (`symbol$())!()];

.ut.feature ".restgw.installBadRequest";
mk500:{[details] .h.hn["500 Internal Server Error"; `json; .j.j `code`text`details!("500";"internal_error";details)]};
.z.ph:{[x] mk500 .restgw.badRequestTag,"d must be a valid partition date"};     / pretend kx.rest owns .z.ph
.ut.true["install returns 1b"; {.restgw.installBadRequest[]}];
.ut.true[".z.ph is now the rewrite handler"; {.z.ph~.restgw.i.ph}];
.ut.true["the previous owner is captured"; {not .restgw.i.prevPh~.restgw.i.ph}];
.ut.true["installing again does not capture itself"; {.restgw.installBadRequest[]; not .restgw.i.prevPh~.restgw.i.ph}];
.ut.true["installing again still answers through the original owner"; {(.z.ph ("x";()!())) like "HTTP/1.1 400*"}];
resp:{[] .z.ph ("x";()!())};
body:{[r] .j.k last "\r\n\r\n" vs r};

.ut.feature "500 -> status rewrite by tag";
.ut.true["a BAD_REQUEST-tagged 500 becomes 400 Bad Request"; {resp[] like "HTTP/1.1 400 Bad Request*"}];
.ut.true["the 400 is JSON"; {resp[] like "*Content-Type: application/json*"}];
.ut.match["the 400 body carries code/text/details"; {b:body resp[]; (b`code; b`text; b`details)}; ("400";"bad_request";.restgw.badRequestTag,"d must be a valid partition date")];
.restgw.i.prevPh:{[x] mk500 "UNAVAIL: No available HDB"};
.ut.true["an UNAVAIL-tagged 500 becomes 503 Service Unavailable"; {resp[] like "HTTP/1.1 503 Service Unavailable*"}];
.ut.match["its body says so"; {b:body resp[]; (b`code; b`text; b`details)}; ("503";"service_unavailable";"UNAVAIL: No available HDB")];
.restgw.i.prevPh:{[x] mk500 "BUSY: Server busy, queue full"};
.ut.match["a BUSY-tagged 500 becomes 503 busy"; {b:body resp[]; (b`code; b`text)}; ("503";"busy")];
.restgw.i.prevPh:{[x] mk500 "TIMEOUT: Request timed out after 0D00:00:06"};
.ut.true["a TIMEOUT-tagged 500 becomes 504 Gateway Timeout"; {resp[] like "HTTP/1.1 504 Gateway Timeout*"}];
.ut.match["its body says so"; {b:body resp[]; (b`code; b`text)}; ("504";"gateway_timeout")];
.restgw.i.prevPh:{[x] mk500 "QUERY: HDB query failed: nosuchtable"};
.ut.true["a QUERY-tagged 500 stays 500"; {resp[] like "HTTP/1.1 500 Internal Server Error*"}];
.ut.match["but its text names the class and the details keep the tag"; {b:body resp[]; (b`code; b`text; b`details)}; ("500";"query_failed";"QUERY: HDB query failed: nosuchtable")];
.restgw.i.prevPh:{[x] mk500 "CANCEL: Request cancelled by client disconnect"};
.ut.match["a CANCEL-tagged 500 is 500 cancelled"; {b:body resp[]; (b`code; b`text)}; ("500";"cancelled")];
.ut.match["every status in the table is a 4xx or 5xx (never 200)"; {distinct {first x} each first each value .restgw.statuses}; "45"];
.restgw.i.prevPh:{[x] mk500 "something else went wrong"};
.ut.true["an untagged 500 passes through unchanged"; {resp[] like "HTTP/1.1 500*"}];
.ut.match["its body is untouched"; {(body resp[])`details}; "something else went wrong"];
.restgw.i.prevPh:{[x] mk500 "wrapped: ",.restgw.badRequestTag,"not at the start"};
.ut.true["the tag must be a prefix of details"; {resp[] like "HTTP/1.1 500*"}];
.ut.match["and the untouched body keeps kx.rest's text"; {(body resp[])`text}; "internal_error"];
.restgw.i.prevPh:{[x] .h.hn["200 OK"; `json; "[]"]};
.ut.true["a 200 passes through"; {resp[] like "HTTP/1.1 200 OK*"}];
.restgw.i.prevPh:{[x] .h.hn["404 Not Found"; `txt; "not found"]};
.ut.true["a 404 passes through"; {resp[] like "HTTP/1.1 404*"}];
.restgw.i.prevPh:{[x] "HTTP/1.1 500 Internal Server Error\r\n\r\nnot json"};
.ut.true["a 500 with a non-JSON body passes through"; {resp[] like "HTTP/1.1 500*not json"}];
.restgw.i.prevPh:{[x] .h.hn["500 Internal Server Error"; `json; .j.j `code`text!("500";"no details key")]};
.ut.true["a 500 JSON body without details passes through"; {resp[] like "HTTP/1.1 500*"}];
.restgw.i.prevPh:{[x] .h.hn["500 Internal Server Error"; `json; .j.j `code`details!("500";42)]};
// R2 fixed: the string test guards the `like`, so a non-string details value passes through
.ut.true["(R2 fixed) a 500 whose details are not a string passes through"; {resp[] like "HTTP/1.1 500*"}];
.ut.match["and its body is untouched"; {(body resp[])`details}; 42f];
.restgw.i.prevPh:{[x] .h.hn["500 Internal Server Error"; `json; "[1,2]"]};
.ut.true["a 500 whose JSON body is not an object passes through"; {resp[] like "HTTP/1.1 500*"}];
.restgw.i.prevPh:{[x] "HTTP/1.1 500 Internal Server Error no separator"};
.ut.true["a 500 without a header/body separator passes through"; {resp[] like "HTTP/1.1 500*no separator"}];
.restgw.i.prevPh:{[x] 42};
.ut.match["a non-string response passes through"; {resp[]}; 42];
.restgw.i.prevPh:{[x] `sym};
.ut.match["a symbol response passes through"; {resp[]}; `sym];

.ut.feature "handler -> status, end to end through the rewrite";
// a handler that calls .restgw.raise on a GW result, inside a stub of kx.rest's 500 wrapping
serve:{[res] @[{.restgw.raise x; .h.hn["200 OK"; `json; .j.j x]}; res; {mk500 x}]};
.restgw.i.prevPh:{[x] serve `error`msg!("Unknown target: idb; expected one of all, rdb, hdb";"")};
.ut.match["an unknown target (/energy/idb without the tier) is a 400"; {b:body resp[]; (3#9_resp[]; b`text; b`details)}; ("400";"bad_request";"BAD_REQUEST: Unknown target: idb; expected one of all, rdb, hdb")];
.restgw.i.prevPh:{[x] serve `error`msg!("No available HDB";"")};
.ut.true["a tier with no live connection is a 503"; {resp[] like "HTTP/1.1 503*"}];
.restgw.i.prevPh:{[x] serve `error`msg!("HDB query failed";"nosuchtable")};
.ut.true["a query that failed on the tier is a 500"; {resp[] like "HTTP/1.1 500*"}];
.restgw.i.prevPh:{[x] serve `rdb`hdb!(`error`msg!("No available RDB";"");`error`msg!("No available HDB";""))};
.ut.true["an `all where every tier failed is a 503"; {resp[] like "HTTP/1.1 503*"}];
.restgw.i.prevPh:{[x] serve `rdb`hdb!(([] a:1 2);`error`msg!("No available HDB";""))};
.ut.true["an `all where one tier failed is a 200"; {resp[] like "HTTP/1.1 200*"}];
.ut.true["with the error dictionary in that tier's slot"; {resp[] like "*\"hdb\":{\"error\":\"No available HDB\"*"}];
.restgw.i.prevPh:{[x] serve ([] a:1 2)};
.ut.true["a table is a 200"; {resp[] like "HTTP/1.1 200*"}];
.restgw.i.prevPh:{[x] @[{.restgw.require[`t1;-16h;x]; .h.hn["200 OK"; `json; "[]"]}; 0Nn; {mk500 x}]};
.ut.match["a malformed typed parameter (?t1=garbage -> 0Nn) is a 400 naming it"; {b:body resp[]; (b`code; b`details)}; ("400";"BAD_REQUEST: t1 must be a valid timespan (0D15:30:00.000000000)")];

.ut.feature "install fallback";
.ut.true["the built-in fallback previous owner is a 404"; {(.restgw.i.prevPh:{.h.hn["404 Not Found"; `txt; "not found\n"]}) ["x"] like "HTTP/1.1 404*"}];
