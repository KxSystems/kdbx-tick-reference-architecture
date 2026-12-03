// End-to-end test — core + batch-ingest
//
// Covers:
//   Phase 1  — load the sample energy CSV (column mapping, constant sym, dropped source column,
//              time backfilled) into an old partition; visible through the GW hdb tier without
//              a restart (reload-hdb.sh); .hdb.lastRefresh set
//   Phase 2  — append doubles the rows; overwrite replaces them; a second table loaded for the
//              same date; the stubs the commit fills do not break queries on other tables; the
//              .owner marker (the persisted tables belong to the end-of-day saver, so a load of
//              a closed date is a delegate's: delegate=1); no build left under stage$
//   Phase 3  — rejections: bad date, unknown table, staging (non-partitioned) table, missing
//              file, wrong delimiter, missing sym; --skip-reload leaves the HDB view stale
//              until reload-hdb.sh runs
//   Phase 3b — ownership: a load of a persisted table for the tickerplant's current day is
//              refused before the file is read (exit 3), nothing written
//   Phase 4  — the batch partition survives the realtime end of day (different date); the day
//              gets its closure record; the calendar's current day stays refused after it
//
// Usage: q components/batch-ingest/tests/e2e-test.q -gwPort P -tpPort P -fhPort P -rtePort P -procName e2e [-envFile ...]
// Reads HDB_DIR from the environment.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort];
TP_PORT:"I"$first CLI_ARGS[`tpPort];
FH_PORT:"I"$first CLI_ARGS[`fhPort];
HDB_DIR:getenv`HDB_DIR;
envArg:$[`envFile in key CLI_ARGS; " -e ",first CLI_ARGS`envFile; ""];
BI:.ra.home,"/components/batch-ingest";
CSV:.ra.home,"/samples/data/structured/KwhConsumptionBlower78_1.csv";
WCSV:.ra.home,"/samples/data/structured/weather_data.csv";
D:2022.01.01;
csvRows:-1+count read0 hsym `$CSV;

.t.pass:0; .t.fail:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok; [.log.info["[PASS] ",name]; .t.pass+:1; -1 "PASS ",name];
          [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]];
 };
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
.t.sh:{[cmd] r:@[{(0;system x," 2>&1")}; cmd; {(1;enlist x)}]; r};          / (exitFlag;outputLines)
.t.load:{[extra] .t.sh "env ",BI,"/scripts/batch-load.sh ",extra,envArg};
.t.q:{[target;query] gwh (`.kxgw.query; target; query)};
.t.hdbCount:{[t;d] .t.q[`hdb; "count select from ",string[t]," where date=",string d]};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
// system signals on a non-zero exit, so a FAILED command yields the error branch
ok:{[r] 0=first r};

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW"]; exit 1}];
tph:@[hopen; `$"::",string TP_PORT; {.log.error["Cannot connect to TP"]; exit 1}];
fhh:@[hopen; `$"::",string FH_PORT; {.log.error["Cannot connect to FH"]; exit 1}];
originalTimer:fhh "system\"t\"";
fhh "\\t 1000";
.t.check["RDB has data within 15s"; {x}; .t.waitFor[{0<.t.q[`rdb;"count energy"]}; 15]];

// ── Phase 1: first load ──────────────────────────────────────────────────
.t.section "Phase 1: load the energy CSV into an old partition";
r:.t.load["-f ",CSV," -t energy -d ",string[D]," -C TxnTime:timeWindow,Consumption:consumption -s BLOWER78_1"];
.t.check["batch-load.sh exits 0"; ok; r];
// The loader logs to its own file ($PROCESS_LOG_DIR/BATCH_<ts>.log, LOG_FILE default); the console
// lines batch-load.sh tees into batch.log stop once that file is open
.t.loaderLogs:{[] d:getenv`PROCESS_LOG_DIR; raze {read0 hsym `$x} each (d,"/"),/: string (key hsym `$d) where (string key hsym `$d) like "BATCH_*.log"};
.t.check["loader reported the row count"; {any x like ("*rows=?",string[csvRows],"]*")}; .t.loaderLogs[]];
.t.check["partition directory written"; {not ()~x}; key hsym `$HDB_DIR,"/",string[D],"/energy"];
.t.check["hdb tier sees the partition without a restart"; {x=csvRows}; .t.hdbCount[`energy;D]];
.t.check["sym constant applied"; {all `BLOWER78_1=x}; distinct (.t.q[`hdb; "select sym from energy where date=",string D])`sym];
.t.check["timeWindow mapped and typed as time"; {-19h=type x}; first (.t.q[`hdb; "select timeWindow from energy where date=",string D])`timeWindow];
.t.check["time column backfilled (no nulls)"; {not any null x}; (.t.q[`hdb; "select time from energy where date=",string D])`time];
.t.check["partition sorted by sym with p# attribute on disk"; {`p=x}; attr get hsym `$HDB_DIR,"/",string[D],"/energy/sym"];
// energy is streamed and partitioned: it belongs to the end-of-day saver (the core RDB here), so
// the loader wrote this closed date as a delegate and the commit recorded that
.t.marker:{[d;t] f:hsym `$HDB_DIR,"/",string[d],"/",string[t],"/.owner"; $[()~key f; ()!(); [l:read0 f; l:l where l like "*=*"; (`$(l?\:"=")#'l)!(1+l?\:"=")_'l]]};
.t.builds:{[] count (),@[key; hsym `$HDB_DIR,"/stage$"; {()}]};
.t.check["the .owner marker: owner rdb, written by batch as a delegate"; {(x[`role]~"rdb") and (x[`writer]~"batch") and x[`delegate]~enlist "1"}; .t.marker[D;`energy]];
.t.check["no build left under stage$"; {0=x}; .t.builds[]];
.t.check["HDB recorded the refresh"; {not null x}; (hopen `$"::",string "I"$getenv`HDB_PORT) ".hdb.lastRefresh"];

// ── Phase 2: append, overwrite, second table ─────────────────────────────
.t.section "Phase 2: append, overwrite, second table";
r:.t.load["-f ",CSV," -t energy -d ",string[D]," -C TxnTime:timeWindow,Consumption:consumption -s BLOWER78_1"];
.t.check["append load exits 0"; ok; r];
.t.check["append doubled the rows"; {x=2*csvRows}; .t.hdbCount[`energy;D]];
r:.t.load["-f ",CSV," -t energy -d ",string[D]," -C TxnTime:timeWindow,Consumption:consumption -s BLOWER78_1 -m overwrite"];
.t.check["overwrite load exits 0"; ok; r];
.t.check["overwrite replaced the partition"; {x=csvRows}; .t.hdbCount[`energy;D]];
.t.check["queries on another table for that date still work (stub filled by the commit)"; {0=x}; .t.hdbCount[`weather;D]];
.t.check["still a delegate's directory after append and overwrite"; {x[`delegate]~enlist "1"}; .t.marker[D;`energy]];
.t.check["no build left under stage$ after append and overwrite"; {0=x}; .t.builds[]];
.t.check["energy rows for that date query through the sample REST endpoint"; {x~enlist "200"};
    system "curl -s -o /dev/null -w '%{http_code}' 'http://localhost:",string[GW_PORT],"/energy/hdb?d=",string[D],"'"];

// ── Phase 3: rejections ──────────────────────────────────────────────────
.t.section "Phase 3: rejections and --skip-reload";
.t.check["bad date rejected"; {not ok x}; .t.load["-f ",CSV," -t energy -d 2022-01-01 -s X"]];
.t.check["unknown table rejected"; {not ok x}; .t.load["-f ",CSV," -t nosuch -d ",string[D]," -s X"]];
.t.check["staging table (not partitioned) rejected"; {not ok x}; .t.load["-f ",CSV," -t energyRaw -d ",string[D]," -s X"]];
.t.check["missing file rejected"; {not ok x}; .t.load["-f /nonexistent.csv -t energy -d ",string[D]," -s X"]];
.t.check["wrong delimiter rejected before writing garbage"; {not ok x}; .t.load["-f ",CSV," -t energy -d ",string[D+1]," -D ';' -s X"]];
.t.check["no sym column and no -sym rejected"; {not ok x}; .t.load["-f ",CSV," -t energy -d ",string[D+1]," -C TxnTime:timeWindow,Consumption:consumption"]];
.t.check["nothing written for the rejected date"; {()~x}; key hsym `$HDB_DIR,"/",string[D+1],"/energy"];
r:.t.load["-f ",CSV," -t energy -d ",string[D+2]," -C TxnTime:timeWindow,Consumption:consumption -s BLOWER78_1 --skip-reload"];
.t.check["--skip-reload load exits 0"; ok; r];
.t.check["HDB view is stale until reloaded"; {0=x}; .t.hdbCount[`energy;D+2]];
r:.t.sh "env ",BI,"/scripts/reload-hdb.sh",envArg;
.t.check["reload-hdb.sh exits 0"; ok; r];
.t.check["HDB sees the partition after reload-hdb.sh"; {x=csvRows}; .t.hdbCount[`energy;D+2]];

// ── Phase 3b: ownership — the current day belongs to the saver ───────────
.t.section "Phase 3b: a persisted table is refused for the current day";
today0:tph ".u.d";
// batch-load.sh passes the loader's exit code through; capture it (system signals on non-zero)
.t.rc:{[extra] r:system "env ",BI,"/scripts/batch-load.sh ",extra,envArg," >/dev/null 2>&1; echo $?"; "J"$last r};
.t.check["loading energy for the tickerplant's current day exits 3 (ownership)"; {x=3}; .t.rc["-f ",CSV," -t energy -d ",string[today0]," -C TxnTime:timeWindow,Consumption:consumption -s BLOWER78_1"]];
.t.check["the loader logged the refusal with the owner and the reason"; {any {(0<count ss[x;"ownership: batch may not write energy for ",string today0]) and 0<count ss[x;"owned by rdb (the date is open)"]} each x}; .t.loaderLogs[]];
.t.check["nothing was written for the current day"; {()~x}; key hsym `$HDB_DIR,"/",string[today0],"/energy"];
.t.check["no build left under stage$"; {0=x}; .t.builds[]];
.t.check["a future date is refused too"; {x=3}; .t.rc["-f ",CSV," -t energy -d ",string[today0+7]," -C TxnTime:timeWindow,Consumption:consumption -s BLOWER78_1"]];

// ── Phase 4: EOD leaves the batch partition alone ────────────────────────
.t.section "Phase 4: end of day with a batch partition present";
fhh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 0.5";
closing:.t.q[`rdb; "count energy"];
today:tph ".u.d";                                  / the TP's day (local clock), not UTC .z.d: they differ for part of every evening west of UTC
tph ".u.endofday[]"; system "sleep 3";
.t.check["today's partition written by EOD"; {x=closing}; .t.hdbCount[`energy;today]];
.t.check["batch partition intact after EOD"; {x=csvRows}; .t.hdbCount[`energy;D]];
.t.check["the delegate's directory was not rewritten by the saver"; {x[`delegate]~enlist "1"}; .t.marker[D;`energy]];
.t.check["today's energy was written by its owner (delegate=0)"; {(x[`role]~"rdb") and (x[`writer]~"rdb") and x[`delegate]~enlist "0"}; .t.marker[today;`energy]];
.t.check["the day has its closure record, complete=1"; {any x like "complete=1"}; @[read0; hsym `$HDB_DIR,"/closed$/",string today; {enlist ""}]];
// the tickerplant is now a day ahead of the calendar; the day just closed is still the
// calendar's current day, which the loader never writes for another role's table
.t.check["the calendar's current day stays refused after its end of day"; {x=3}; .t.rc["-f ",CSV," -t energy -d ",string[today]," -C TxnTime:timeWindow,Consumption:consumption -s BLOWER78_1"]];
.t.check["...and the saver's partition is untouched"; {x=closing}; .t.hdbCount[`energy;today]];
.t.check["both dates visible in one hdb query"; {all (D;today) in x}; distinct (.t.q[`hdb; "select date from energy"])`date];
// B1: the batch dates held energy only; the EOD must fill them with every partitioned table
.t.check["EOD filled the batch dates: count weather on hdb answers (B1: ./2022.01.01/weather No such file)"; {-7h=type x}; .t.q[`hdb; "count weather"]];
.t.check["every partitioned table answers on every batch date (empty, no error)"; {all 0=x}; raze {[d] .t.hdbCount[;d] each `weather`weatherHeatIndex} each (D;D+2)];
.t.check["empty stubs written on disk for the batch dates"; {all x}; raze {[d] {[d;t] not ()~key ` sv hsym[`$HDB_DIR],(`$string d),t}[d] each `weather`weatherHeatIndex} each (D;D+2)];
.t.check["the stubs are marked as stubs (.stub), so a later write replaces them by rename"; {all x}; raze {[d] {[d;t] not ()~key ` sv hsym[`$HDB_DIR],(`$string d),t,`.stub}[d] each `weather`weatherHeatIndex} each (D;D+2)];
.t.check["all target: the hdb side answers for weather"; {-7h=type x`hdb}; .t.q[`all; "count weather"]];

fhh (system;"t ",string originalTimer);
.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
