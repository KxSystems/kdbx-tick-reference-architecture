// End-to-end test — core + query-api (works unchanged with query-scaling attached as well)
//
// Covers, through the GW's .api.* entry points:
//   Phase 1  — registry: .api.tables / .api.schema (virtual date on partitioned tables) /
//              .api.partitionedTables / .api.heavyCols empty
//   Phase 2  — .api.query: rdb; hdb requires a date filter; all returns tier!result with the
//              date predicate stripped from non-hdb legs; cols, by+aggs, tag-dict where ops;
//              rejections (unknown table/column/target/agg function, bad literal)
//   Phase 3  — .api.qsql: select/exec allowed, side effects rejected, all with string and dict
//   Phase 4  — .api.meta: table list and column meta
//   Phase 5  — .api.compareWindows after an end of day (two windows over the hdb tier)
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
// .api.* signal on validation failure; through IPC that arrives as a thrown string — catch it
.t.call:{[fn;arg] @[gwh; (fn; arg); {`error`msg!(x;"")}]};
.t.call2:{[fn;a;b] @[gwh; (fn; a; b); {`error`msg!(x;"")}]};
.t.waitFor:{[pred;secs] i:0; while[(i<secs*2) and not 1b~@[pred;::;{0b}]; system "sleep 0.5"; i+:1]; i<secs*2};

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
.t.check[".api.partitionedTables is the catalog's list"; {x~`energy`weather`weatherHeatIndex}; gwh ".api.partitionedTables"];
.t.check[".api.heavyCols is empty on the core"; {0=count x}; gwh ".api.heavyCols"];

// ── Phase 2: .api.query ──────────────────────────────────────────────────
.t.section "Phase 2: .api.query";
q1:.t.call[`.api.query; `table`target!(`energy;`rdb)];
.t.check["rdb query returns a table"; {98h=type x}; q1];
.t.check["rdb all-columns projection has no date column"; {not `date in cols x}; q1];
.t.check["hdb query without a date filter is rejected"; {$[.t.isErr x; x[`error] like "*date*"; 0b]}; .t.call[`.api.query; `table`target!(`energy;`hdb)]];
.t.check["hdb query with a date filter is accepted (empty before EOD is fine)"; {98h=type x};
    .t.call[`.api.query; `table`target`where!(`energy;`hdb;(enlist `date)!enlist .z.d)]];
qa:.t.call[`.api.query; `table`target`where!(`energy;`all;(enlist `date)!enlist (enlist `gte)!enlist .z.d-1)];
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
.t.check["unknown table rejected"; .t.isErr; .t.call[`.api.query; `table`target!(`nosuch;`rdb)]];
.t.check["unknown column rejected"; .t.isErr; .t.call[`.api.query; `table`target`cols!(`energy;`rdb;enlist `nosuch)]];
.t.check["unknown target rejected"; .t.isErr; .t.call[`.api.query; `table`target!(`energy;`both)]];
.t.check["staging table is on no tier"; .t.isErr; .t.call[`.api.query; `table`target!(`energyRaw;`rdb)]];
.t.check["forbidden aggregation function rejected"; .t.isErr; .t.call[`.api.query; `table`target`aggs!(`energy;`rdb;(enlist `x)!enlist (`value;`consumption))]];
.t.check["bad date literal rejected"; .t.isErr; .t.call[`.api.query; `table`target`where!(`energy;`hdb;(enlist `date)!enlist "not-a-date")]];

// ── Phase 3: .api.qsql ───────────────────────────────────────────────────
.t.section "Phase 3: .api.qsql";
.t.check["select passes"; {98h=type x}; .t.call2[`.api.qsql; `rdb; "select from energy"]];
.t.check["exec of a bare column passes"; {0h<type x}; .t.call2[`.api.qsql; `rdb; "exec sym from energy"]];
.t.check["side effect rejected"; .t.isErr; .t.call2[`.api.qsql; `rdb; "select b:{system\"id\"}[] from energy"]];
.t.check["non-select rejected"; .t.isErr; .t.call2[`.api.qsql; `rdb; "delete from energy"]];
.t.check["named dispatch rejected"; .t.isErr; .t.call2[`.api.qsql; `rdb; "select `.q.value each sym from energy"]];
.t.check["all with one string fans out"; {(99h=type x) and (key x)~tiers}; .t.call2[`.api.qsql; `all; "select count i from energy"]];
.t.check["all with a tier!query dictionary"; {(99h=type x) and (key x)~`rdb`hdb}; .t.call2[`.api.qsql; `all; `rdb`hdb!("select count i from energy";"select count i from weather")]];
.t.check["dictionary with a non-all target rejected"; .t.isErr; .t.call2[`.api.qsql; `rdb; `rdb`hdb!("1";"1")]];

// ── Phase 4: .api.meta ───────────────────────────────────────────────────
.t.section "Phase 4: .api.meta";
.t.check["meta without a table lists the hdb tables"; {(98h=type x) and `energy in x`table}; .t.call[`.api.meta; ()!()]];
.t.check["meta of energy includes the date and consumption columns"; {all `date`consumption in x`c}; .t.call[`.api.meta; (enlist `table)!enlist `energy]];
.t.check["meta of the staging table is refused like any unknown table (consistent with .api.tables)"; {.t.isErr[x] and (x`error) like "Unknown table: energyRaw*"}; .t.call[`.api.meta; (enlist `table)!enlist `energyRaw]];

// ── Phase 5: compareWindows after EOD ────────────────────────────────────
.t.section "Phase 5: .api.compareWindows";
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 0.5";
tph ".u.endofday[]"; system "sleep 3";
today:.z.d;
cw:.t.call[`.api.compareWindows; `table`target`dateCol`current`prior`aggs!(`energy;`hdb;`date;(today;today);(today-7;today-1);(enlist `tot)!enlist (`sum;`consumption))];
.t.check["compareWindows returns a table with cur/prior/delta columns"; {(98h=type x) and all `tot_cur`tot_prior`d_tot in cols x}; cw];
.t.check["compareWindows: current window has today's total, prior is zero"; {(0<first x`tot_cur) and 0=first x`tot_prior}; cw];
.t.check["compareWindows rejects a missing required param"; .t.isErr; .t.call[`.api.compareWindows; `table`target!(`energy;`hdb)]];

fhh (system;"t ",string originalTimer);
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
