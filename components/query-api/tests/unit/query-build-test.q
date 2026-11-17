// components/query-api/tests/unit/query-build-test.q — the structured query API: the schema
// registry (.api.init), filter coercion (.api.i.castScalar / .api.i.castValue /
// .api.castFilterValues), where-clause building (.api.buildWhereClause, every operator and
// legacy form, nested-column cells), .api.buildQuery (partition-pruning order, by/agg dicts),
// .api.query's validation and dispatch (heavy columns, `all fan-out legs), .api.meta, the
// two-window comparison (api-cmp.q) — the built parse trees are also EXECUTED in-process
// against sample rows to pin their semantics — and the entry-point error contract (a
// validation failure is RETURNED as `error`msg!(text;""), never signalled: .ut.errDict).
// api.q is loaded through api-stub.q.
// Run through: q tests/unit/run-unit.q -suite query-build -q
system"l ",.ut.home,"/components/query-api/tests/unit/api-stub.q";
// Sample rows (the GW never holds data; these only serve to execute the built parse trees)
trade:([] time:09:30 09:31 09:32 09:33 09:34; sym:`A`B`A`C`B; price:10 20 30 40 50f; size:1 2 3 4 5; day:2026.01.01 2026.01.01 2026.01.02 2026.01.02 2026.01.03);
content:([] time:3#09:30; sym:3#`doc; vectorID:(("v1";"v2");enlist "v3";()); content:("one";"two";"three"); eventTime:3#2026.01.01D09:00);
run:{[q] value q};                          / (lambda; tab; where; by; cols) -> the lambda applied

.ut.feature ".api.init registry";
.ut.match["tables are the catalog placement keys"; {.api.tables}; `trade`quote`content`weatherHeatIndex];
.ut.match["schema types come from meta"; {.api.schema[`trade]`time`sym`price`size`day}; "nsfjd"];
.ut.match["partitioned tables gain the virtual date column"; {.api.schema[`trade]`date}; "d"];
.ut.match["a nested column reports the general-list type char"; {.api.schema[`content]`vectorID}; " "];
.ut.true["allCols is the union of every table's columns"; {all `price`bid`vectorID`date in .api.allCols}];
.ut.match["heavyCols starts empty"; {.api.heavyCols}; (`symbol$())!()];
.ut.match["whereOps"; {.api.whereOps}; `in`within`gte`lte`gt`lt`eq];
.ut.match["aggFuncs"; {.api.aggFuncs}; `avg`sum`min`max`count`dev`var`first`last`med];

.ut.feature ".api.i.castScalar";
.ut.match["s: string -> symbol"; {.api.i.castScalar["s";"AAPL"]}; `AAPL];
.ut.match["d: date literal"; {.api.i.castScalar["d";"2026.04.01"]}; 2026.04.01];
.ut.match["p: timestamp literal"; {.api.i.castScalar["p";"2026.04.01D09:30:00.000000000"]}; 2026.04.01D09:30:00.000000000];
.ut.match["m: month"; {.api.i.castScalar["m";"2026.04"]}; 2026.04m];
.ut.match["n: timespan"; {.api.i.castScalar["n";"0D00:00:01.000000000"]}; 0D00:00:01.000000000];
.ut.match["u: minute"; {.api.i.castScalar["u";"09:30"]}; 09:30];
.ut.match["v: second"; {.api.i.castScalar["v";"09:30:15"]}; 09:30:15];
.ut.match["t: time"; {.api.i.castScalar["t";"09:30:15.250"]}; 09:30:15.250];
.ut.match["g: guid"; {.api.i.castScalar["g";"0a369037-75d3-b24d-6721-5a1d44d4bed5"]}; "G"$"0a369037-75d3-b24d-6721-5a1d44d4bed5"];
.ut.match["z: datetime"; {.api.i.castScalar["z";"2026.04.01T09:30:00.000"]}; 2026.04.01T09:30:00.000];
.ut.match["other type chars pass the string through"; {.api.i.castScalar["f";"1.5"]}; "1.5"];
.ut.match["a non-string value passes through"; {.api.i.castScalar["d";2026.04.01]}; 2026.04.01];
.ut.match["an empty string passes through"; {.api.i.castScalar["d";""]}; ""];
.ut.err["an unparseable temporal literal is an error, not a silent null (helpers signal; the entry point returns it)"; {.api.i.castScalar["d";"notadate"]}; "Invalid kdb+ literal 'notadate' for type 'd' - produced null"];
.ut.err["a malformed timestamp"; {.api.i.castScalar["p";"yesterday"]}; "Invalid kdb+ literal 'yesterday' for type 'p'*"];
.ut.match["an unparseable guid is a null guid (not temporal: no error)"; {.api.i.castScalar["g";"zz"]}; 0Ng];

.ut.feature ".api.i.castValue / .api.castFilterValues";
.ut.match["a scalar"; {.api.i.castValue["s";"AA"]}; `AA];
.ut.match["a one-char cell is a char atom and passes through uncast (callers send strings)"; {.api.i.castValue["s";"A"]}; "A"];
.ut.match["a list of strings is cast element-wise"; {.api.i.castValue["s";("AA";"BB")]}; `AA`BB];
.ut.match["a tag-dict casts the inner list"; {.api.i.castValue["s";(enlist `in)!enlist ("AA";"BB")]}; (enlist `in)!enlist `AA`BB];
.ut.match["a tag-dict casts inner scalars per op"; {.api.i.castValue["d";`gte`lte!("2026.01.01";"2026.01.31")]}; `gte`lte!(2026.01.01;2026.01.31)];
.ut.match["string op keys (pykx) are folded to symbols"; {key .api.i.castValue["d";("gte";"lte")!("2026.01.01";"2026.01.31")]}; `gte`lte];
.ut.match["a dict whose keys are not ops is left alone"; {.api.i.castValue["s";(enlist `foo)!enlist "x"]}; (enlist `foo)!enlist "x"];
.ut.match["castFilterValues: string column keys fold to symbols, values cast by schema"; {.api.castFilterValues[.api.schema`trade; ("sym";"day")!("AA";"2026.01.02")]}; `sym`day!(`AA;2026.01.02)];
.ut.match["castFilterValues: empty filters pass through"; {.api.castFilterValues[.api.schema`trade; ()!()]}; ()!()];
.ut.match["castFilters: by table"; {.api.castFilters[`trade; (enlist `price)!enlist 10f]}; (enlist `price)!enlist 10f];

.ut.feature ".api.buildWhereClause shapes";
wc:{[f] .api.buildWhereClause[.api.schema`trade; f]};
.ut.match["empty filters -> ()"; {wc ()!()}; ()];
.ut.match["bare symbol -> equality with an enlisted literal"; {wc (enlist `sym)!enlist `A}; enlist (=;`sym;enlist `A)];
.ut.match["bare number -> equality"; {wc (enlist `price)!enlist 10f}; enlist (=;`price;10f)];
.ut.match["bare 2-element list -> within (legacy)"; {wc (enlist `price)!enlist 10 30f}; enlist (within;`price;10 30f)];
.ut.match["in -> enlisted symbol list"; {wc (enlist `sym)!enlist (enlist `in)!enlist `A`B}; enlist (in;`sym;enlist `A`B)];
.ut.match["in with a single symbol is promoted"; {wc (enlist `sym)!enlist (enlist `in)!enlist `A}; enlist (in;`sym;enlist enlist `A)];
.ut.match["within"; {wc (enlist `price)!enlist (enlist `within)!enlist 10 30f}; enlist (within;`price;10 30f)];
.ut.match["gte / lte / gt / lt"; {wc (enlist `price)!enlist `gte`lte`gt`lt!10 30 5 50f}; ((>=;`price;10f);(<=;`price;30f);(>;`price;5f);(<;`price;50f))];
.ut.match["eq with a symbol enlists the literal"; {wc (enlist `sym)!enlist (enlist `eq)!enlist `A}; enlist (=;`sym;enlist `A)];
.ut.match["eq with a number does not"; {wc (enlist `price)!enlist (enlist `eq)!enlist 10f}; enlist (=;`price;10f)];
.ut.match["string op keys from pykx"; {wc (enlist `price)!enlist (enlist "gte")!enlist 10f}; enlist (>=;`price;10f)];
.ut.match["several columns keep their order"; {(wc `sym`price!(`A;10f))[;1]}; `sym`price];
.ut.match["a nested (\" \") column becomes a projected cell-match lambda"; {w:first .api.buildWhereClause[.api.schema`content; (enlist `vectorID)!enlist "v1"]; (type w 0; w 1)}; (104h;`vectorID)];
.ut.match["cellMatchFn over a column of list-of-strings cells: any member matches"; {.api.i.cellMatchFn[(("v1";"v2");enlist "v3";()); enlist "v2"]}; 100b];
.ut.match["cellMatchFn over a column of flat string cells: exact in"; {.api.i.cellMatchFn[("abc";"abd";"x"); ("abd";"x")]}; 011b];
.ut.match["cellMatchFn over an empty column -> empty boolean"; {.api.i.cellMatchFn[(); enlist "x"]}; 0#0b];

.ut.feature "built where clauses execute as intended";
ex:{[f] ?[trade; .api.buildWhereClause[.api.schema`trade; f]; 0b; ()]};
.ut.match["equality"; {exec sym from ex (enlist `sym)!enlist `A}; `A`A];
.ut.match["in"; {exec price from ex (enlist `sym)!enlist (enlist `in)!enlist `A`C}; 10 30 40f];
.ut.match["within (legacy list)"; {exec price from ex (enlist `price)!enlist 20 40f}; 20 30 40f];
.ut.match["gte and lt combined"; {exec price from ex (enlist `price)!enlist `gte`lt!(20f;50f)}; 20 30 40f];
.ut.match["two columns are ANDed"; {exec price from ex `sym`price!(`B;(enlist `gt)!enlist 20f)}; enlist 50f];
.ut.match["a date column from a string literal"; {exec price from ex .api.castFilters[`trade; (enlist `day)!enlist "2026.01.02"]}; 30 40f];
.ut.match["nested column: member match"; {exec content from ?[content; .api.buildWhereClause[.api.schema`content; (enlist `vectorID)!enlist "v2"]; 0b; ()]}; enlist "one"];
.ut.match["nested column: in over several ids"; {exec content from ?[content; .api.buildWhereClause[.api.schema`content; (enlist `vectorID)!enlist (enlist `in)!enlist ("v2";"v3")]; 0b; ()]}; ("one";"two")];
.ut.match["nested column: symbols are stringified for the match"; {exec content from ?[content; .api.buildWhereClause[.api.schema`content; (enlist `vectorID)!enlist `v3]; 0b; ()]}; enlist "two"];

.ut.feature ".api.buildQuery";
.ut.match["shape: (lambda; table; where; by; cols)"; {q:.api.buildQuery[`trade; ()!(); `$(); `$(); ()!()]; (type q 0; q 1; q 2; q 3; q 4)}; (100h; `trade; (); 0b; ())];
.ut.match["a date predicate is floated to the front for partition pruning"; {q:.api.buildQuery[`trade; `sym`date!(`A;2026.01.01); `$(); `$(); ()!()]; q[2][;1]}; `date`sym];
.ut.match["by columns become a name!name dict"; {(.api.buildQuery[`trade; ()!(); `$(); `sym`day; ()!()]) 3}; `sym`day!`sym`day];
.ut.match["a single by column (atom) is promoted"; {(.api.buildQuery[`trade; ()!(); `$(); `sym; ()!()]) 3}; (enlist `sym)!enlist `sym];
.ut.match["select columns project as name!name"; {(.api.buildQuery[`trade; ()!(); `sym`price; `$(); ()!()]) 4}; `sym`price!`sym`price];
.ut.match["aggs resolve to function VALUES, never names"; {(.api.buildQuery[`trade; ()!(); `$(); `$(); `avgPx`n!((`avg;`price);(`count;`i))]) 4}; `avgPx`n!((avg;`price);(count;`i))];
.ut.match["columns and aggs combine"; {key (.api.buildQuery[`trade; ()!(); enlist `sym; `$(); (enlist `n)!enlist (`count;`i)]) 4}; `sym`n];
.ut.match["executes: avg by sym"; {run .api.buildQuery[`trade; ()!(); `$(); `sym; (enlist `avgPx)!enlist (`avg;`price)]}; ([sym:`A`B`C] avgPx:20 35 40f)];
.ut.match["executes: filtered projection"; {run .api.buildQuery[`trade; (enlist `sym)!enlist `B; `sym`price; `$(); ()!()]}; ([] sym:`B`B; price:20 50f)];
.ut.match["executes: count i"; {run .api.buildQuery[`trade; ()!(); `$(); `$(); (enlist `n)!enlist (`count;`i)]}; ([] n:enlist 5)];

.ut.feature ".api.query validation (returned as `error`msg!(text;\"\"), never signalled)";
Q:{[p] LAST::(); .api.query p};
.ut.errDict["params must be a dict"; {Q `trade}; "params must be a dict"];
.ut.errDict["table is required"; {Q (enlist `target)!enlist `rdb}; "Missing required param: table"];
.ut.errDict["target is required"; {Q (enlist `table)!enlist `trade}; "Missing required param: target"];
.ut.errDict["an unknown key is rejected, naming it and the allowed keys"; {Q `table`target`limit!(`trade;`rdb;5)}; "Unknown param(s): limit; allowed: table target where cols by aggs includeHeavy"];
.ut.errDict["every unknown key is named"; {Q `table`target`limit`foo!(`trade;`rdb;5;1)}; "Unknown param(s): limit foo; allowed: *"];
.ut.match["(and nothing was dispatched)"; {Q `table`target`limit!(`trade;`rdb;5); LAST}; ()];
.ut.match["every documented key is accepted"; {Q .api.queryParams!(`trade;`rdb;(enlist `sym)!enlist `A;enlist `price;`sym;(enlist `n)!enlist (`count;`i);0b)}; `dispatched];
.ut.errDict["unknown table"; {Q `table`target!(`nosuch;`rdb)}; "Unknown table: nosuch"];
.ut.errDict["invalid target"; {Q `table`target!(`trade;`idb)}; "Invalid target: must be one of all, rdb, hdb"];
.ut.errDict["placement is enforced (content is hdb-only)"; {Q `table`target!(`content;`rdb)}; "Table is not available on requested target: content"];
.ut.errDict["placement is enforced (weatherHeatIndex is rdb-only)"; {Q `table`target!(`weatherHeatIndex;`hdb)}; "Table is not available on requested target: weatherHeatIndex"];
.ut.errDict["unknown filter column"; {Q `table`target`where!(`trade;`rdb;(enlist `nosuch)!enlist 1)}; "Unknown filter column(s) for trade: nosuch"];
.ut.errDict["unknown filter operator"; {Q `table`target`where!(`trade;`rdb;(enlist `price)!enlist (enlist `approx)!enlist 1f)}; "Unknown filter operator(s): approx"];
.ut.errDict["unknown select column"; {Q `table`target`cols!(`trade;`rdb;`sym`nosuch)}; "Unknown select column(s) for trade: nosuch"];
.ut.errDict["by must be symbols"; {Q `table`target`by!(`trade;`rdb;"sym")}; "by columns must be symbol(s)"];
.ut.errDict["unknown by column"; {Q `table`target`by!(`trade;`rdb;`nosuch)}; "Unknown by column(s) for trade: nosuch"];
.ut.errDict["aggs must be a dict"; {Q `table`target`aggs!(`trade;`rdb;(`avg;`price))}; "aggs must be a dict"];
.ut.errDict["aggs keys must be symbols"; {Q `table`target`aggs!(`trade;`rdb;(enlist "a")!enlist (`avg;`price))}; "aggs keys must be symbols"];
.ut.errDict["each agg is (func;col)"; {Q `table`target`aggs!(`trade;`rdb;(enlist `a)!enlist enlist `avg)}; "each agg value must be (func;col)"];
.ut.errDict["agg parts must be symbols"; {Q `table`target`aggs!(`trade;`rdb;(enlist `a)!enlist (avg;`price))}; "each agg value must be (funcSym;colSym)"];
.ut.errDict["forbidden agg function"; {Q `table`target`aggs!(`trade;`rdb;(enlist `a)!enlist (`value;`price))}; "Forbidden agg function: value"];
.ut.errDict["unknown agg column"; {Q `table`target`aggs!(`trade;`rdb;(enlist `a)!enlist (`avg;`nosuch))}; "Unknown agg column: nosuch"];
.ut.match["`i is an allowed agg column"; {Q `table`target`aggs!(`trade;`rdb;(enlist `n)!enlist (`count;`i))}; `dispatched];
.ut.errDict["an hdb query on a partitioned table needs a date filter"; {Q `table`target!(`trade;`hdb)}; "HDB queries on 'trade' must include a `date` filter*"];
.ut.errDict["so does target `all (it touches the hdb)"; {Q `table`target!(`trade;`all)}; "HDB queries on 'trade' must include a `date` filter*"];
.ut.errDict["a bad date literal is returned with the plain-ASCII message"; {Q `table`target`where!(`trade;`hdb;(enlist `date)!enlist "notadate")}; "Invalid kdb+ literal 'notadate' for type 'd' - produced null"];
.ut.match["the rdb never needs one"; {Q `table`target!(`trade;`rdb)}; `dispatched];
.ut.match["a date filter satisfies the hdb rule"; {Q `table`target`where!(`trade;`hdb;(enlist `date)!enlist 2026.01.01)}; `dispatched];
.ut.match["a string date filter is cast before the rule and the build"; {Q `table`target`where!(`trade;`hdb;(enlist `date)!enlist "2026.01.01"); LAST[1][2]}; enlist (=;`date;2026.01.01)];

.ut.feature ".api.query dispatch";
.ut.match["single tier: (target; (lambda;tab;where;by;cols))"; {Q `table`target!(`trade;`rdb); (LAST 0; type LAST[1] 0; LAST[1] 1)}; (`rdb; 100h; `trade)];
.ut.match["where / by / aggs are passed through to the builder"; {Q `table`target`where`by`aggs!(`trade;`rdb;(enlist `sym)!enlist `A;`sym;(enlist `n)!enlist (`count;`i)); q:LAST 1; (q 2; q 3; q 4)}; (enlist (=;`sym;enlist `A); (enlist `sym)!enlist `sym; (enlist `n)!enlist (count;`i))];
.api.heavyCols[`content]:enlist `content;
.ut.match["heavy columns are dropped from an all-columns projection"; {Q `table`target`where!(`content;`hdb;(enlist `date)!enlist 2026.01.01); key LAST[1] 4}; `time`sym`vectorID`eventTime`date];
.ut.match["includeHeavy keeps them (all columns = empty projection)"; {Q `table`target`where`includeHeavy!(`content;`hdb;(enlist `date)!enlist 2026.01.01;1b); LAST[1] 4}; ()];
.ut.match["explicit cols always win"; {Q `table`target`where`cols!(`content;`hdb;(enlist `date)!enlist 2026.01.01;enlist `content); key LAST[1] 4}; enlist `content];
.ut.match["aggs disable the heavy-column rule"; {Q `table`target`where`aggs!(`content;`hdb;(enlist `date)!enlist 2026.01.01;(enlist `n)!enlist (`count;`i)); key LAST[1] 4}; enlist `n];
.api.heavyCols:(`symbol$())!();
.ut.match["`all fans out one leg per placed tier"; {Q `table`target`where!(`trade;`all;(enlist `date)!enlist 2026.01.01); (LAST 0; key LAST 1)}; (`all; `rdb`hdb)];
.ut.match["the rdb leg drops the date predicate, the hdb leg keeps it"; {Q `table`target`where!(`trade;`all;`date`sym!(2026.01.01;`A)); legs:LAST 1; (legs[`rdb][2][;1]; legs[`hdb][2][;1])}; (enlist `sym; `date`sym)];
.ut.match["the rdb leg drops a date projection too"; {Q `table`target`where`cols!(`trade;`all;(enlist `date)!enlist 2026.01.01;`date`sym); legs:LAST 1; (key legs[`rdb] 4; key legs[`hdb] 4)}; (enlist `sym; `date`sym)];
.ut.match["`all on an hdb-only table has one leg"; {Q `table`target`where!(`content;`all;(enlist `date)!enlist 2026.01.01); key LAST 1}; enlist `hdb];
.ut.match["`all on an rdb-only table has one leg"; {Q `table`target!(`weatherHeatIndex;`all); key LAST 1}; enlist `rdb];
.ut.match["tiersFor follows the catalog"; {(.api.tiersFor`trade; .api.tiersFor`content; .api.tiersFor`weatherHeatIndex)}; (`rdb`hdb; enlist `hdb; enlist `rdb)];

.ut.feature ".api.meta";
.ut.match["no table: the table inventory from the hdb"; {LAST::(); .api.meta ()!(); (LAST 0; type LAST[1] 0; LAST[1] 1)}; (`hdb; 100h; (::))];
// Q3 (fixed): `hasT` is a nested conditional, so (::) — which the docstring and the first
// guard accept — no longer reaches `key (::)` (q's `and` evaluates both sides)
.ut.match["(::) is accepted as no params (Q3)"; {LAST::(); .api.meta (::); (LAST 0; LAST[1] 1)}; (`hdb; (::))];
.ut.match["(::) and ()!() build the same inventory call"; {a:.api.meta (::); l1:LAST; b:.api.meta ()!(); (a~b) and l1~LAST}; 1b];
.ut.match["with a table: (meta lambda; table) to the hdb"; {.api.meta (enlist `table)!enlist `trade; (LAST 0; LAST[1] 1)}; (`hdb; `trade)];
.ut.match["the inventory lambda runs on a database"; {.api.meta ()!(); (LAST[1][0] (::))~([] table:tables`.)}; 1b];
.ut.match["the meta lambda runs on a database"; {.api.meta (enlist `table)!enlist `trade; (LAST[1][0] `trade)~0!meta trade}; 1b];
.ut.match["placement: an rdb-only table's meta comes from the rdb (the hdb has no partition of it)"; {.api.meta (enlist `table)!enlist `weatherHeatIndex; (LAST 0; LAST[1] 1)}; (`rdb; `weatherHeatIndex)];
.ut.match["placement: an hdb-only table's meta comes from the hdb"; {.api.meta (enlist `table)!enlist `content; LAST 0}; `hdb];
.ut.errDict["table must be a symbol"; {.api.meta (enlist `table)!enlist "trade"}; "table must be a symbol"];
.ut.errDict["unknown table"; {.api.meta (enlist `table)!enlist `nosuch}; "Unknown table: nosuch"];
.ut.errDict["unknown table given as enlist[`table]!enlist `x"; {.api.meta enlist[`table]!enlist `x}; "Unknown table: x"];
.ut.errDict["params must be a dict"; {.api.meta `trade}; "params must be a dict"];
.ut.errDict["the staging-style empty table name is unknown too"; {.api.meta (enlist `table)!enlist `}; "Unknown table: "];

.ut.feature "api-cmp: validation";
.ut.match["a (start;end) window of one type passes"; {.api.validateCmpWindow[`current; 2026.01.01 2026.01.07]}; (::)];
.ut.err["a window needs two endpoints"; {.api.validateCmpWindow[`current; enlist 2026.01.01]}; "current window must be (start; end)"];
.ut.err["endpoints must share a type"; {.api.validateCmpWindow[`prior; (2026.01.01; 2026.01.07D00:00)]}; "prior window endpoints must be same type"];
.ut.match["empty having passes"; {.api.validateCmpHaving[`a`b; ()!()]}; ()];
.ut.err["having must be a dict"; {.api.validateCmpHaving[`a; `up]}; "having must be a dict"];
.ut.err["having needs mode and conds"; {.api.validateCmpHaving[`a; (enlist `mode)!enlist `and]}; "having must have keys `mode and `conds"];
.ut.err["mode must be and/or"; {.api.validateCmpHaving[`a; `mode`conds!(`xor;(enlist `a)!enlist `up)]}; "having.mode must be `and or `or"];
.ut.err["conds must be a dict"; {.api.validateCmpHaving[`a; `mode`conds!(`and;`up)]}; "having.conds must be a dict"];
.ut.err["conds keys must be symbols"; {.api.validateCmpHaving[`a; `mode`conds!(`and;(enlist "a")!enlist `up)]}; "having.conds keys must be symbols (agg names)"];
.ut.err["conds must reference declared aggs"; {.api.validateCmpHaving[`a; `mode`conds!(`and;(enlist `b)!enlist `up)]}; "having.conds references unknown aggs: b"];
.ut.err["directions are up/down"; {.api.validateCmpHaving[`a; `mode`conds!(`and;(enlist `a)!enlist `sideways)]}; "having.conds direction must be `up or `down for: a"];
CMP:{[p] LAST::(); .api.compareWindows p};
base:`table`target`dateCol`current`prior`aggs!(`trade;`rdb;`day;2026.01.02 2026.01.03;2026.01.01 2026.01.01;(enlist `tot)!enlist (`sum;`price));
.ut.errDict["params must be a dict"; {CMP `trade}; "params must be a dict"];
.ut.errDict["missing required params are listed"; {CMP `table`target!(`trade;`rdb)}; "compareWindows missing required params: dateCol current prior aggs"];
.ut.errDict["dateCol must be a symbol"; {CMP @[base;`dateCol;:;"day"]}; "dateCol must be a symbol"];
.ut.errDict["dateCol must exist"; {CMP @[base;`dateCol;:;`nosuch]}; "Unknown dateCol for trade: nosuch"];
.ut.errDict["sortDir must be asc/desc"; {CMP base,(enlist `sortDir)!enlist `up}; "sortDir must be `asc or `desc: up"];
.ut.errDict["limit must be a long"; {CMP base,(enlist `limit)!enlist 2f}; "limit must be a long"];
.ut.errDict["limit must be >= 1"; {CMP base,(enlist `limit)!enlist 0}; "limit must be >= 1"];
.ut.errDict["aggs are validated"; {CMP @[base;`aggs;:;(enlist `t)!enlist (`value;`price)]}; "Forbidden agg function: value"];
.ut.errDict["an unknown target"; {CMP @[base;`target;:;`idb]}; "Invalid target: must be one of all, rdb, hdb"];
// Q4 (fixed): compareWindows applies the .catalog.allowed placement check .api.query applies,
// with the same text, so an hdb-only table on the rdb is rejected at validation
cmpContent:@[base;`table`target`dateCol`current`prior`aggs;:;(`content;`rdb;`eventTime;2026.01.02D0 2026.01.03D0;2026.01.01D0 2026.01.01D0;(enlist `n)!enlist (`count;`i))];
.ut.errDict["the table must be placed on the target (Q4): content (hdb-only) on the rdb"; {CMP cmpContent}; "Table is not available on requested target: content"];
.ut.match["(and nothing was dispatched)"; {CMP cmpContent; LAST}; ()];
.ut.errDict["weatherHeatIndex (rdb-only) on the hdb"; {CMP @[base;`table`target`dateCol`aggs;:;(`weatherHeatIndex;`hdb;`time;(enlist `n)!enlist (`count;`i))]}; "Table is not available on requested target: weatherHeatIndex"];
.ut.match["on its placed tier it is dispatched"; {CMP @[base;`table`target`dateCol`current`prior`aggs;:;(`weatherHeatIndex;`rdb;`time;0D 1D;0D 1D;(enlist `n)!enlist (`count;`i))]; LAST 0}; `rdb];
.ut.match["`all on a table placed everywhere sends the plain runner"; {CMP @[base;`target;:;`all]; (LAST 0; type LAST 1)}; (`all; 0h)];
.ut.match["`all on an rdb-only table fans out to the rdb leg only"; {CMP @[base;`table`target`dateCol`current`prior`aggs;:;(`weatherHeatIndex;`all;`time;0D 1D;0D 1D;(enlist `n)!enlist (`count;`i))]; (LAST 0; key LAST 1)}; (`all; enlist `rdb)];

.ut.feature "api-cmp: the runner executes in-process";
.ut.match["dispatch: (target; 9-element runner with a lambda head)"; {CMP base; (LAST 0; count LAST 1; type LAST[1] 0)}; (`rdb; 9; 100h)];
.ut.match["no by: one row with cur / prior / delta"; {CMP base; run LAST 1}; ([] tot_cur:enlist 120f; tot_prior:enlist 30f; d_tot:enlist 90f)];
.ut.match["by sym: full outer join, missing side filled with 0"; {CMP base,(enlist `by)!enlist `sym; `sym xasc run LAST 1}; ([] sym:`A`B`C; tot_cur:30 50 40f; tot_prior:10 20 0f; d_tot:20 30 40f)];
.ut.match["having up (and)"; {CMP base,`by`having!(`sym;`mode`conds!(`and;(enlist `tot)!enlist `up)); exec sym from `sym xasc run LAST 1}; `A`B`C];
.ut.match["having down keeps nothing here"; {CMP base,`by`having!(`sym;`mode`conds!(`and;(enlist `tot)!enlist `down)); count run LAST 1}; 0];
.ut.match["sort desc on the delta and limit"; {CMP base,`by`sort`sortDir`limit!(`sym;`d_tot;`desc;2); exec sym from run LAST 1}; `C`B];
.ut.match["sort asc"; {CMP base,`by`sort`sortDir!(`sym;`d_tot;`asc); exec sym from run LAST 1}; `A`B`C];
.ut.match["user filters apply to both windows"; {CMP base,`by`filters!(`sym;(enlist `sym)!enlist (enlist `in)!enlist `A`B); exec sym from `sym xasc run LAST 1}; `A`B];
.ut.match["two aggs"; {CMP @[base;`aggs;:;`tot`n!((`sum;`price);(`count;`i))]; cols run LAST 1}; `tot_cur`n_cur`tot_prior`n_prior`d_tot`d_n];

.ut.feature "entry-point boundary: no entry point signals";
// .api.i.guard is the single trap every entry point goes through: garbage of every shape comes
// back as the `error`msg dictionary (never a signal), and the body's own reply passes untouched
.ut.match["guard: a signalling body returns `error`msg!(text;\"\")"; {.api.i.guard[{[x] '"boom"}; enlist 1]}; `error`msg!("boom";"")];
.ut.match["guard: a type error on garbage input is returned the same way"; {.api.i.guard[{[x] x+`a}; enlist 1]}; `error`msg!("type";"")];
.ut.match["guard: a completing body's value is untouched (dispatch reply, or the deferred marker)"; {(.api.i.guard[{[x] x}; enlist `dispatched]; .api.i.guard[{[x] x}; enlist enlist[`.kxgw.deferred]!enlist 1b])}; (`dispatched; enlist[`.kxgw.deferred]!enlist 1b)];
.ut.match["guard: a dyadic body takes its two arguments"; {.api.i.guard[{[a;b] a,b}; (`rdb;"q")]}; (`rdb;"q")];
garbage:((::); `sym; 1 2 3; "text"; ()!(); (enlist `nonsense)!enlist 1; ([] a:1 2); 0Nd);
eps:`.api.query`.api.qsql`.api.meta`.api.compareWindows;
// gw-ext.q (not loaded by the stub) registers exactly these four as gateway entry points
.ut.true["gw-ext.q registers the four entry points"; {any (read0 hsym `$.ut.home,"/components/query-api/src/gw-ext.q") like "*.kxgw.addEntryPoint each `.api.query`.api.qsql`.api.meta`.api.compareWindows*"}];
// call each entry point with each garbage value in every argument slot: the reply is the stub's
// `dispatched (the garbage happened to be a valid call, e.g. .api.meta ()!()) or the error
// dictionary; a signal would surface as `SIGNALLED
callWith:{[f;g] fn:value f; n:count (value fn) 1; .[fn; n#enlist g; {[e] `SIGNALLED`e!(1b;e)}]};
okReply:{[r] $[`dispatched~r; 1b; 99h=type r; (`error`msg~key r) and ""~r`msg; 0b]};
.ut.true["no entry point signals on garbage (every shape, every slot): `dispatched or the `error`msg dictionary"; {all raze {[f] okReply each callWith[f] each garbage} each eps}];
.ut.match["which garbage is a valid call: only .api.meta without a `table key (the inventory: (::), ()!(), or a dict of other keys)"; {raze {[f] raze {[f;g] $[`dispatched~callWith[f;g]; enlist (f;g); ()]}[f] each garbage} each eps}; ((`.api.meta;(::)); (`.api.meta;()!()); (`.api.meta;(enlist `nonsense)!enlist 1))];
