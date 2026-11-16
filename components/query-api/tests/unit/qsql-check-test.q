// components/query-api/tests/unit/qsql-check-test.q — .api.qsql's parse-tree allowlist:
// .api.i.qsqlValidate / .api.qsqlCheck (what a free-form query may contain), the allowlist
// builders (.api.i.treeFns / .api.i.resolveFnNames / .api.i.nsFnSyms / .api.i.nsFns /
// .api.qsqlRefreshAllowed), the higher-order detection, and .api.qsql's target / tier!query
// dispatch rules. api.q is loaded through api-stub.q (catalog, log and GW stubbed).
// Run through: q tests/unit/run-unit.q -suite qsql-check -q
system"l ",.ut.home,"/components/query-api/tests/unit/api-stub.q";
ok:{[q] .api.i.qsqlValidate q};

.ut.feature "allowlist construction";
.ut.true["the select/exec head is the ? primitive"; {.api.qsqlSelectHead~first parse "select from x"}];
.ut.true["primitives named in qsqlAllowedFnNames resolve to values on the list"; {all (count;avg;like;within) in .api.qsqlAllowedFns}];
// Q1 (see the report): @[value;x;::] hands the ERROR TEXT to :: so an unresolved name survives as a
// string (never a function value, so it can match no parse-tree node — harmless, but the filter
// `where not (::)~/:` is a no-op). Pinned as is.
.ut.match["(Q1) an unresolved name is kept as its error string, not dropped"; {.api.i.resolveFnNames ("count";"no_such_fn_xyz")}; (count;"no_such_fn_xyz")];
.ut.true["safe example queries contribute their internal k-lambdas (count each ...)"; {any .api.qsqlAllowedFns ~\: first parse "x each y"}];
.ut.true["the each / over / scan / prior keywords are higher-order"; {all .api.i.isHigherOrder each (first parse "x each y"; first parse "x over y"; first parse "x scan y"; first parse "x prior y")}];
.ut.true["an adverb (103h) is higher-order"; {.api.i.isHigherOrder (')}];
.ut.false["a binary operator is not higher-order"; {.api.i.isHigherOrder (+)}];
.ut.false["a value is not higher-order"; {.api.i.isHigherOrder count}];
.ut.match["treeFns collects every function-valued node (the ? head included)"; {asc .Q.s1 each .api.i.treeFns parse "select count i by sym from trade where price>1"}; asc .Q.s1 each (?;count;>)];
.ut.match["treeFns descends dictionaries (the select's column clause)"; {count .api.i.treeFns (enlist `a)!enlist (avg;`p)}; 1];
.ut.match["an empty namespace list yields no names"; {count .api.i.nsFnSyms `$()}; 0];
.ut.match["a missing namespace yields no names"; {.api.i.nsFnSyms enlist `.no_such_ns}; `$()];
.ut.match["allowed namespaces are .func and .analytics"; {.api.qsqlAllowedNamespaces}; `.func`.analytics];

.ut.feature "accepted queries";
.ut.match["plain select"; {ok "select from trade"}; "select from trade"];
.ut.match["exec distinct"; {ok "exec distinct sym from trade"}; "exec distinct sym from trade"];
.ut.match["count by"; {ok "select count i by sym from trade"}; "select count i by sym from trade"];
.ut.match["in / within / like predicates"; {ok "select from trade where sym in `A`B, price within 1 100, (string sym) like \"A*\""}; "select from trade where sym in `A`B, price within 1 100, (string sym) like \"A*\""];
.ut.match[".z.d arithmetic is data (unresolved symbol outside applied position)"; {ok "select from trade where day=.z.d-1"}; "select from trade where day=.z.d-1"];
.ut.match["xbar bars with a dotted time accessor"; {ok "select sum size, n:count i by 5 xbar time.minute from trade"}; "select sum size, n:count i by 5 xbar time.minute from trade"];
.ut.match["count each over a nested column"; {ok "select from content where 0<count each vectorID"}; "select from content where 0<count each vectorID"];
.ut.match["a bare column beside a computed one (column clause walked per expression)"; {ok "select sym, string price from trade"}; "select sym, string price from trade"];
.ut.match["exec of one bare column (the bare-column exception)"; {ok "exec sym from trade"}; "exec sym from trade"];
.ut.match["aggregates"; {ok "select avg price, max price, dev price, med price by sym from trade"}; "select avg price, max price, dev price, med price by sym from trade"];
.ut.match["not on a boolean"; {ok "select from trade where not null price"}; "select from trade where not null price"];
.ut.match["sorting and taking are read-only"; {ok "select from trade where price=max price"}; "select from trade where price=max price"];
.ut.match["string functions"; {ok "select upper string sym from trade"}; "select upper string sym from trade"];

.ut.feature "rejected: not a select/exec";
.ut.err["update"; {ok "update price:0 from trade"}; "Only select/exec queries allowed*"];
.ut.err["delete"; {ok "delete from trade"}; "Only select/exec queries allowed*"];
.ut.err["assignment"; {ok "x:1"}; "Only select/exec queries allowed*"];
.ut.err["set"; {ok "`x set 1"}; "Only select/exec queries allowed*"];
.ut.err["system"; {ok "system \"id\""}; "Only select/exec queries allowed*"];
.ut.err["a bare value"; {ok "trade"}; "Only select/exec queries allowed*"];
.ut.err["an unparseable string"; {ok "select from"}; "Parse error: *"];
.ut.err["a non-string"; {ok 42}; "query must be a string"];
.ut.err["a symbol"; {ok `trade}; "query must be a string"];

.ut.feature "rejected: forbidden nodes inside a select";
.ut.err["an inline lambda"; {ok "select b:{system\"id\"}[] from trade"}; "Forbidden inline function in query: *"];
.ut.err["exec of an inline lambda"; {ok "exec {`PWNED set 42}[] from trade"}; "Forbidden inline function in query: *"];
.ut.err["value"; {ok "select from trade where price=count value \"getenv`HOME\""}; "Forbidden function in query: *"];
.ut.err["hopen"; {ok "select from trade where price=hopen `::5000"}; "Forbidden *"];
.ut.err["hcount on a file handle"; {ok "select from trade where price=count hcount `:/etc/passwd"}; "Forbidden *"];
.ut.err["read0"; {ok "select from trade where price=count read0 `:/etc/passwd"}; "Forbidden *"];
.ut.err["set via a projection"; {ok "select set[`x] price from trade"}; "Forbidden *"];
.ut.err["a file symbol as data"; {ok "select from trade where sym=`:/etc/passwd"}; "Forbidden file/handle symbol in query: *"];
.ut.err["a handle symbol as data"; {ok "select from trade where sym=`::5000"}; "Forbidden file/handle symbol in query: *"];
.ut.err["a dotted name in head position (dispatch by name)"; {ok "select .q.value[\"6*7\"] from trade"}; "Forbidden dynamic dispatch in query: *"];
.ut.err["a dotted name as the function argument of each"; {ok "select `.q.value each sym from trade"}; "Forbidden dynamic dispatch in query: *"];
.ut.err["a dotted name curried into each"; {ok "select each[`.q.value] sym from trade"}; "Forbidden dynamic dispatch in query: *"];
.ut.err["an unknown table name in head position"; {ok "select from trade where price=nosuch[1]"}; "Forbidden dynamic dispatch in query: *"];
.ut.err["xasc (sorts a splay on disk when given a path)"; {ok "select from `sym xasc trade"}; "Forbidden *"];
.ut.err["a namespace function that is not loaded in the GW"; {ok "select .func.nope price from trade"}; "Forbidden dynamic dispatch in query: *"];

.ut.feature "allowed namespaces (.func)";
.func.double:{2*x};
.ut.err["a freshly defined .func function is not yet permitted"; {ok "select .func.double price from trade"}; "Forbidden dynamic dispatch in query: *"];
.ut.true["refresh picks it up and reports the name count"; {0<.api.qsqlRefreshAllowed[]}];
.ut.true["its fully-qualified name is now callable"; {`.func.double in .api.qsqlAllowedFnSyms}];
.ut.match["so the query passes"; {ok "select .func.double price from trade"}; "select .func.double price from trade"];
.ut.match["and the same value inline passes by identity"; {ok "select {2*x} price from trade"}; "select {2*x} price from trade"];
.ut.err["a different inline lambda is still forbidden"; {ok "select {3*x} price from trade"}; "Forbidden inline function in query: *"];
.ut.match["it may be the function argument of each"; {ok "select .func.double each price from trade"}; "select .func.double each price from trade"];
// Q2 (see the report): a namespace dictionary carries the empty-symbol key whose value is ::
// (type 101h), so nsFns counts :: as a function value and the identity primitive is allowlisted.
.ut.match["(Q2) nsFns returns the function values plus the namespace's :: entry"; {count .api.i.nsFns enlist `.func}; 2];
.ut.true["(Q2) so :: is on the allowlist"; {any .api.qsqlAllowedFns ~\: (::)}];
.ut.match["nsFnSyms returns the qualified names"; {.api.i.nsFnSyms enlist `.func}; enlist `.func.double];
.func.data:42;
.ut.match["non-function names in the namespace are not callable"; {.api.qsqlRefreshAllowed[]; `.func.data in .api.qsqlAllowedFnSyms}; 0b];

.ut.feature ".api.qsql dispatch";
.ut.match["a valid query goes to the target"; {LAST::(); r:.api.qsql[`rdb; "select from trade"]; (r; LAST)}; (`dispatched; (`rdb; "select from trade"))];
.ut.err["an unknown target"; {.api.qsql[`idb; "select from trade"]}; "Invalid target: must be one of all, rdb, hdb"];
.ut.err["a rejected query never reaches the gateway"; {LAST::(); .[.api.qsql; (`rdb; "delete from trade"); {LAST::`never; 'x}]}; "Only select/exec*"];
.ut.match["(and LAST is untouched)"; {LAST}; `never];
.ut.match["tier!query dictionary with target `all"; {LAST::(); .api.qsql[`all; `rdb`hdb!("select from trade";"select from trade where day=.z.d")]; LAST}; (`all; `rdb`hdb!("select from trade";"select from trade where day=.z.d"))];
.ut.err["a dictionary with a single-tier target"; {.api.qsql[`rdb; `rdb`hdb!("select from trade";"select from trade")]}; "A tier!query dictionary is only valid with target `all"];
.ut.err["a dictionary naming an unknown tier"; {.api.qsql[`all; `rdb`idb!("select from trade";"select from trade")]}; "Unknown tier(s): idb"];
.ut.err["every query in the dictionary is validated"; {.api.qsql[`all; `rdb`hdb!("select from trade";"delete from trade")]}; "Only select/exec*"];
.ut.match["one string with target `all"; {.api.qsql[`all; "select count i from trade"]; LAST}; (`all; "select count i from trade")];
