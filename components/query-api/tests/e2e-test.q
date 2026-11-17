// End-to-end test — core + query-api (works unchanged with query-scaling attached as well)
//
// Covers, through the GW's .api.* entry points:
//   Phase 1  — registry: .api.tables / .api.schema (virtual date on partitioned tables) /
//              .api.partitionedTables / .api.heavyCols empty
//   Phase 2  — .api.query: rdb; hdb requires a date filter; all returns tier!result with the
//              date predicate stripped from non-hdb legs; cols, by+aggs, tag-dict where ops;
//              rejections (unknown table/column/target/key/agg function, bad literal), every
//              one RETURNED as `error`msg!(text;"") — no entry point signals (.t.call fails a
//              check when a signal arrives)
//   Phase 3  — .api.qsql: select/exec allowed, side effects rejected, all with string and dict
//   Phase 4  — .api.meta: table list ((::) and ()!()) and column meta
//   Phase 4b — placement on .api.qsql / .api.meta / .api.compareWindows / .api.query for a table
//              the catalog places on rdb only (run_e2e.py starts the stack with such a catalog:
//              weatherHeatIndex on `rdb; skipped when the GW's catalog has no such table)
//   Phase 5  — .api.compareWindows after an end of day (two windows over the hdb tier)
//   Phase 6  — the entry-point boundary: garbage into every entry point comes back as a dict
//
// Usage: q components/query-api/tests/e2e-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile ...]

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort];
TP_PORT:"I"$first CLI_ARGS[`tpPort];
FH_PORT:"I"$first CLI_ARGS[`fhPort];

.t.pass:0; .t.fail:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok; [.log.info["[PASS] ",name]; .t.pass+:1; -1 "PASS ",name];
          [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]];
 };
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
.t.isErr:{$[99h=type x; `error in key x; 0b]};
// The entry-point contract: a validation failure is RETURNED as `error`msg!(text;""), never
// signalled. A signal through IPC is therefore a contract violation: the trap records it under
// a different key, so .t.isErr is false and the check FAILS (and shows the signal text).
.t.call:{[fn;arg] @[gwh; (fn; arg); {`signalled`msg!(1b;x)}]};
.t.call2:{[fn;a;b] @[gwh; (fn; a; b); {`signalled`msg!(1b;x)}]};
.t.isRej:{[x;pat] $[.t.isErr x; (x[`error] like pat) and ""~x`msg; 0b]};    / the validation shape, text matching the glob
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP"]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH"]; exit 1}];
originalTimer:fhh "system\"t\"";
fhh "\\t 1000";
tiers:gwh ".kxgw.tiers[]";
.t.check["RDB has data within 15s"; {x}; .t.waitFor[{0<gwh (`.kxgw.query;`rdb;"count energy")}; 15]];

// ── Phase 1: registry ────────────────────────────────────────────────────
.t.section "Phase 1: API registry";
.t.check[".api.tables is the catalog placement keys minus the staging table (no tier serves energyRaw)"; {x~`energy`weather`weatherHeatIndex}; gwh ".api.tables"];
.t.check["energy schema carries the virtual date column"; {`date in key x}; gwh ".api.schema`energy"];
.t.check["energyRaw (staging) is not in the schema registry either"; {not `energyRaw in key x}; gwh ".api.schema"];
.t.check[".api.partitionedTables is the catalog's list"; {x~gwh ".catalog.partitioned"}; gwh ".api.partitionedTables"];
placement:gwh ".catalog.placement";
rdbOnly:first (key placement) where (value placement)~\:enlist `rdb;          / the table run_e2e.py's catalog places on rdb only (null when none)
.t.check[".api.heavyCols is empty on the core"; {0=count x}; gwh ".api.heavyCols"];

// ── Phase 2: .api.query ──────────────────────────────────────────────────
.t.section "Phase 2: .api.query";
q1:.t.call[`.api.query; `table`target!(`energy;`rdb)];
.t.check["rdb query returns a table"; {98h=type x}; q1];
.t.check["rdb all-columns projection has no date column"; {not `date in cols x}; q1];
.t.check["hdb query without a date filter is rejected"; {$[.t.isErr x; x[`error] like "*date*"; 0b]}; .t.call[`.api.query; `table`target!(`energy;`hdb)]];
.t.check["hdb query with a date filter is accepted (empty before EOD is fine)"; {98h=type x};
    .t.call[`.api.query; `table`target`where!(`energy;`hdb;(enlist `date)!enlist .z.D)]];
qa:.t.call[`.api.query; `table`target`where!(`energy;`all;(enlist `date)!enlist (enlist `gte)!enlist .z.D-1)];
.t.check["all returns tier!result keyed by the placed tiers"; {(99h=type x) and (key x)~tiers}; qa];
.t.check["all: rdb leg ignores the date predicate and returns rows"; {0<count x`rdb}; qa];
.t.check["cols projection"; {(cols x)~`time`consumption}; .t.call[`.api.query; `table`target`cols!(`energy;`rdb;`time`consumption)]];
qb:.t.call[`.api.query; `table`target`by`aggs!(`energy;`rdb;`sym;`avgC`n!((`avg;`consumption);(`count;`i)))];
.t.check["by + aggs returns a keyed table with the agg columns"; {(99h=type x) and `avgC`n~cols value x}; qb];
.t.check["tag-dict where: sym in"; {all `BLOWER78_1=x`sym};
    .t.call[`.api.query; `table`target`where!(`energy;`rdb;(enlist `sym)!enlist (enlist `in)!enlist enlist `BLOWER78_1)]];
.t.check["tag-dict where: consumption gte 0"; {98h=type x};
    .t.call[`.api.query; `table`target`where!(`energy;`rdb;(enlist `consumption)!enlist (enlist `gte)!enlist 0f)]];
.t.check["string literal is cast by the column type"; {98h=type x};
    .t.call[`.api.query; `table`target`where!(`energy;`rdb;(enlist `sym)!enlist "BLOWER78_1")]];
.t.check["unknown table rejected as `error`msg!(text;\"\")"; .t.isRej[;"Unknown table: nosuch"]; .t.call[`.api.query; `table`target!(`nosuch;`rdb)]];
.t.check["unknown column rejected"; .t.isRej[;"Unknown select column(s) for energy: nosuch"]; .t.call[`.api.query; `table`target`cols!(`energy;`rdb;enlist `nosuch)]];
.t.check["unknown target rejected"; .t.isRej[;"Invalid target: must be one of *"]; .t.call[`.api.query; `table`target!(`energy;`both)]];
.t.check["unknown key rejected, naming it and the allowed keys"; .t.isRej[;"Unknown param(s): limit; allowed: table target where cols by aggs includeHeavy"]; .t.call[`.api.query; `table`target`limit!(`energy;`rdb;5)]];
.t.check["missing table rejected"; .t.isRej[;"Missing required param: table"]; .t.call[`.api.query; (enlist `target)!enlist `rdb]];
.t.check["staging table is on no tier"; .t.isRej[;"Unknown table: energyRaw"]; .t.call[`.api.query; `table`target!(`energyRaw;`rdb)]];
.t.check["forbidden aggregation function rejected"; .t.isRej[;"Forbidden agg function: value"]; .t.call[`.api.query; `table`target`aggs!(`energy;`rdb;(enlist `x)!enlist (`value;`consumption))]];
.t.check["bad date literal rejected (plain-ASCII text)"; .t.isRej[;"Invalid kdb+ literal 'not-a-date' for type 'd' - produced null"]; .t.call[`.api.query; `table`target`where!(`energy;`hdb;(enlist `date)!enlist "not-a-date")]];

// ── Phase 3: .api.qsql ───────────────────────────────────────────────────
.t.section "Phase 3: .api.qsql";
.t.check["select passes"; {98h=type x}; .t.call2[`.api.qsql; `rdb; "select from energy"]];
.t.check["exec of a bare column passes"; {0h<type x}; .t.call2[`.api.qsql; `rdb; "exec sym from energy"]];
.t.check["side effect rejected as `error`msg!(text;\"\")"; .t.isRej[;"Forbidden inline function in query: *"]; .t.call2[`.api.qsql; `rdb; "select b:{system\"id\"}[] from energy"]];
.t.check["non-select rejected"; .t.isRej[;"Only select/exec queries allowed; got head: !"]; .t.call2[`.api.qsql; `rdb; "delete from energy"]];
.t.check["named dispatch rejected"; .t.isRej[;"Forbidden dynamic dispatch in query: *"]; .t.call2[`.api.qsql; `rdb; "select `.q.value each sym from energy"]];
.t.check["parse error rejected"; .t.isRej[;"Parse error: *"]; .t.call2[`.api.qsql; `rdb; "select from"]];
.t.check["unknown table in a q-SQL query rejected on the gateway, not the tier"; .t.isRej[;"Unknown table: nosuch"]; .t.call2[`.api.qsql; `rdb; "select from nosuch"]];
.t.check["staging table in a q-SQL query rejected"; .t.isRej[;"Unknown table: energyRaw"]; .t.call2[`.api.qsql; `rdb; "select from energyRaw"]];
.t.check["all with one string fans out"; {(99h=type x) and (key x)~tiers}; .t.call2[`.api.qsql; `all; "select count i from energy"]];
.t.check["all with a tier!query dictionary"; {(99h=type x) and (key x)~`rdb`hdb}; .t.call2[`.api.qsql; `all; `rdb`hdb!("select count i from energy";"select count i from weather")]];
.t.check["dictionary with a non-all target rejected"; .t.isRej[;"A tier!query dictionary is only valid with target `all"]; .t.call2[`.api.qsql; `rdb; `rdb`hdb!("1";"1")]];

// ── Phase 4: .api.meta ───────────────────────────────────────────────────
.t.section "Phase 4: .api.meta";
.t.check["meta without a table lists the hdb tables"; {(98h=type x) and `energy in x`table}; .t.call[`.api.meta; ()!()]];
.t.check["meta with (::) is the same inventory (Q3)"; {x~.t.call[`.api.meta; ()!()]}; .t.call[`.api.meta; (::)]];
.t.check["meta of energy includes the date and consumption columns"; {all `date`consumption in x`c}; .t.call[`.api.meta; (enlist `table)!enlist `energy]];
.t.check["meta of the staging table is refused like any unknown table (consistent with .api.tables)"; .t.isRej[;"Unknown table: energyRaw"]; .t.call[`.api.meta; (enlist `table)!enlist `energyRaw]];
.t.check["meta of an unknown table"; .t.isRej[;"Unknown table: x"]; .t.call[`.api.meta; enlist[`table]!enlist `x]];
.t.check["meta with a non-dict"; .t.isRej[;"params must be a dict"]; .t.call[`.api.meta; `energy]];

// ── Phase 4b: placement (a table the catalog places on rdb only) ─────────
.t.section "Phase 4b: placement on qsql / meta / compareWindows";
$[null rdbOnly;
    -1 "SKIP placement: the GW's catalog places no table on rdb only (run through run_e2e.py for the rdb-only catalog)";
  [
    t:rdbOnly; ts:string t;
    .t.check["the rdb-only table is advertised"; {x}; t in gwh ".api.tables"];
    .t.check[".api.query on the hdb is rejected by placement"; .t.isRej[;"Table is not available on requested target: ",ts]; .t.call[`.api.query; `table`target!(t;`hdb)]];
    .t.check[".api.query on the rdb is served"; {98h=type x}; .t.call[`.api.query; `table`target!(t;`rdb)]];
    .t.check[".api.query on all fans out to the rdb leg only"; {(99h=type x) and (key x)~enlist `rdb}; .t.call[`.api.query; `table`target!(t;`all)]];
    .t.check[".api.qsql on the hdb is rejected with the same text"; .t.isRej[;"Table is not available on requested target: ",ts]; .t.call2[`.api.qsql; `hdb; "select from ",ts]];
    .t.check[".api.qsql on the rdb is served"; {98h=type x}; .t.call2[`.api.qsql; `rdb; "select from ",ts]];
    .t.check[".api.qsql: a nested exec from the rdb-only table is checked too"; .t.isRej[;"Table is not available on requested target: ",ts]; .t.call2[`.api.qsql; `hdb; "select from energy where sym in exec sym from ",ts]];
    .t.check[".api.qsql on all fans out to the rdb leg only"; {(99h=type x) and (key x)~enlist `rdb}; .t.call2[`.api.qsql; `all; "select count i from ",ts]];
    .t.check[".api.qsql tier!query dictionary naming it on the hdb is rejected"; .t.isRej[;"Table is not available on requested target: ",ts]; .t.call2[`.api.qsql; `all; `rdb`hdb!("select count i from energy";"select count i from ",ts)]];
    .t.check[".api.meta of the rdb-only table comes from the rdb (the hdb holds no partition of it)"; {(98h=type x) and `heatIndex in x`c}; .t.call[`.api.meta; (enlist `table)!enlist t]];
    .t.check[".api.compareWindows on the hdb is rejected with the same text (Q4)"; .t.isRej[;"Table is not available on requested target: ",ts];
        .t.call[`.api.compareWindows; `table`target`dateCol`current`prior`aggs!(t;`hdb;`time;(0D;1D);(0D;1D);(enlist `n)!enlist (`count;`i))]];
    .t.check[".api.compareWindows on the rdb is served"; {(98h=type x) and all `n_cur`n_prior`d_n in cols x};
        .t.call[`.api.compareWindows; `table`target`dateCol`current`prior`aggs!(t;`rdb;`time;(0D;1D);(0D;1D);(enlist `n)!enlist (`count;`i))]];
    .t.check[".api.compareWindows on all runs on the rdb leg only"; {(99h=type x) and (key x)~enlist `rdb};
        .t.call[`.api.compareWindows; `table`target`dateCol`current`prior`aggs!(t;`all;`time;(0D;1D);(0D;1D);(enlist `n)!enlist (`count;`i))]]
  ]];

// ── Phase 5: compareWindows after EOD ────────────────────────────────────
.t.section "Phase 5: .api.compareWindows";
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 0.5";
today:tph ".u.d";                                  / the TP's day (local clock), not UTC .z.d: they differ for part of every evening west of UTC
tph ".u.endofday[]"; system "sleep 3";
cw:.t.call[`.api.compareWindows; `table`target`dateCol`current`prior`aggs!(`energy;`hdb;`date;(today;today);(today-7;today-1);(enlist `tot)!enlist (`sum;`consumption))];
.t.check["compareWindows returns a table with cur/prior/delta columns"; {(98h=type x) and all `tot_cur`tot_prior`d_tot in cols x}; cw];
.t.check["compareWindows: current window has today's total, prior is zero"; {(0<first x`tot_cur) and 0=first x`tot_prior}; cw];
.t.check["compareWindows rejects a missing required param"; .t.isRej[;"compareWindows missing required params: dateCol current prior aggs"]; .t.call[`.api.compareWindows; `table`target!(`energy;`hdb)]];

// ── Phase 6: the entry-point boundary ────────────────────────────────────
.t.section "Phase 6: no entry point signals";
garbage:((::); `sym; 1 2 3; "text"; ()!(); (enlist `nonsense)!enlist 1; ([] a:1 2));
isReply:{[x] (type[x] in 98 99h) and not $[99h=type x; `signalled in key x; 0b]};
.t.check[".api.query returns a dict or table for garbage of every shape"; {all isReply each x}; .t.call[`.api.query;] each garbage];
.t.check[".api.qsql does too (garbage in both slots)"; {all isReply each x}; {.t.call2[`.api.qsql; x; x]} each garbage];
.t.check[".api.meta does too"; {all isReply each x}; .t.call[`.api.meta;] each garbage];
.t.check[".api.compareWindows does too"; {all isReply each x}; .t.call[`.api.compareWindows;] each garbage];
.t.check["a garbage rejection carries the validation shape"; .t.isRej[;"params must be a dict"]; .t.call[`.api.query; `sym]];

fhh (system;"t ",string originalTimer);
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
