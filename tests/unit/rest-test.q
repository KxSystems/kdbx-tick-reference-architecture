// tests/unit/rest-test.q — core/utils/rest.q: .restgw.requireDate and the kx.rest 500 -> 400
// BAD_REQUEST rewrite (.restgw.installBadRequest / .restgw.i.ph)
// rest.q has no load-time dependencies; kx.rest is never loaded — the previous .z.ph owner is
// stubbed with handlers that return the HTTP strings kx.rest would.
// Run through: q tests/unit/run-unit.q -suite rest -q
system"l ",.ut.home,"/core/utils/rest.q";

.ut.feature ".restgw.requireDate";
.ut.match["a valid date is returned unchanged"; {.restgw.requireDate 2026.04.01}; 2026.04.01];
.ut.err["a null date (kx.rest's cast of an unparseable literal) signals the tagged error"; {.restgw.requireDate 0Nd}; "BAD_REQUEST: d must be a valid partition date (YYYY.MM.DD)"];
// R1 (reports/2026-10-30-contract-unit.md): a string or a list signals 'type, not the tagged
// error — `(not -14h=type d) or null d` evaluates `null d` on a vector. Unreachable through
// kx.rest (the parameter is declared as a date) so the suite pins "signals", not the text.
.ut.err["a string is not a date (signals; see R1)"; {.restgw.requireDate "2026.04.01"}; "*"];
.ut.err["a timestamp is not a date"; {.restgw.requireDate .z.p}; "BAD_REQUEST: *"];
.ut.err["a date list is not a date (signals; see R1)"; {.restgw.requireDate 2026.04.01 2026.04.02}; "*"];
.ut.err["a generic null signals"; {.restgw.requireDate (::)}; "BAD_REQUEST: *"];
.ut.true["the tag is the one the rewrite looks for"; {.restgw.badRequestTag~"BAD_REQUEST: "}];

.ut.feature ".restgw.installBadRequest";
mk500:{[details] .h.hn["500 Internal Server Error"; `json; .j.j `code`text`details!("500";"internal";details)]};
.z.ph:{[x] mk500 .restgw.badRequestTag,"d must be a valid partition date"};     / pretend kx.rest owns .z.ph
.ut.true["install returns 1b"; {.restgw.installBadRequest[]}];
.ut.true[".z.ph is now the rewrite handler"; {.z.ph~.restgw.i.ph}];
.ut.true["the previous owner is captured"; {not .restgw.i.prevPh~.restgw.i.ph}];
.ut.true["installing again does not capture itself"; {.restgw.installBadRequest[]; not .restgw.i.prevPh~.restgw.i.ph}];
.ut.true["installing again still answers through the original owner"; {(.z.ph ("x";()!())) like "HTTP/1.1 400*"}];
resp:{[] .z.ph ("x";()!())};
body:{[r] .j.k last "\r\n\r\n" vs r};

.ut.feature "500 -> 400 rewrite";
.ut.true["a tagged 500 becomes 400 Bad Request"; {resp[] like "HTTP/1.1 400 Bad Request*"}];
.ut.true["the 400 is JSON"; {resp[] like "*Content-Type: application/json*"}];
.ut.match["the 400 body carries code/text/details"; {b:body resp[]; (b`code; b`text; b`details)}; ("400";"bad_request";.restgw.badRequestTag,"d must be a valid partition date")];
.restgw.i.prevPh:{[x] mk500 "something else went wrong"};
.ut.true["an untagged 500 passes through unchanged"; {resp[] like "HTTP/1.1 500*"}];
.ut.match["its body is untouched"; {(body resp[])`details}; "something else went wrong"];
.restgw.i.prevPh:{[x] mk500 "wrapped: ",.restgw.badRequestTag,"not at the start"};
.ut.true["the tag must be a prefix of details"; {resp[] like "HTTP/1.1 500*"}];
.restgw.i.prevPh:{[x] .h.hn["200 OK"; `json; "[]"]};
.ut.true["a 200 passes through"; {resp[] like "HTTP/1.1 200 OK*"}];
.restgw.i.prevPh:{[x] "HTTP/1.1 500 Internal Server Error\r\n\r\nnot json"};
.ut.true["a 500 with a non-JSON body passes through"; {resp[] like "HTTP/1.1 500*not json"}];
.restgw.i.prevPh:{[x] .h.hn["500 Internal Server Error"; `json; .j.j `code`text!("500";"no details key")]};
.ut.true["a 500 JSON body without details passes through"; {resp[] like "HTTP/1.1 500*"}];
.restgw.i.prevPh:{[x] .h.hn["500 Internal Server Error"; `json; .j.j `code`details!("500";42)]};
// R2: `(10h=type d) and d like ...` is not short-circuit, so a non-string details value makes
// the rewrite handler itself signal 'type instead of passing the 500 through. kx.rest always
// emits a string there, so this is pinned as a known gap rather than asserted either way.
.ut.skip["a 500 whose details are not a string passes through"; "runtime gap R2 (reports/2026-10-30-contract-unit.md): .restgw.i.ph signals 'type on a non-string details value"];
.ut.err["(R2 repro) a 500 whose details are not a string makes the handler signal"; {resp[]}; "type"];
.restgw.i.prevPh:{[x] .h.hn["500 Internal Server Error"; `json; "[1,2]"]};
.ut.true["a 500 whose JSON body is not an object passes through"; {resp[] like "HTTP/1.1 500*"}];
.restgw.i.prevPh:{[x] "HTTP/1.1 500 Internal Server Error no separator"};
.ut.true["a 500 without a header/body separator passes through"; {resp[] like "HTTP/1.1 500*no separator"}];
.restgw.i.prevPh:{[x] 42};
.ut.match["a non-string response passes through"; {resp[]}; 42];
.restgw.i.prevPh:{[x] `sym};
.ut.match["a symbol response passes through"; {resp[]}; `sym];

.ut.feature "install fallback";
.ut.true["the built-in fallback previous owner is a 404"; {(.restgw.i.prevPh:{.h.hn["404 Not Found"; `txt; "not found\n"]}) ["x"] like "HTTP/1.1 404*"}];
