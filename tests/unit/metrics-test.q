// tests/unit/metrics-test.q — core/utils/metrics.q: sample construction, Prometheus text
// rendering (escaping, formatting, HELP/TYPE once per name, null drop, failing collectors), the
// /metrics /health /ready routes and the idempotent .z.ph install.
// metrics.q reads CLI_ARGS and env at load and calls .log.warn: all stubbed here.
// Run through: q tests/unit/run-unit.q -suite metrics -q
CLI_ARGS:(enlist `procName)!enlist enlist "UT_0";
WARNS:(); .log.warn:{[m] WARNS,:enlist m}; .log.info:{[m]};
.timer.funcs:()!();
setenv[`METRICS_ENABLED; ""]; setenv[`METRICS_PREFIX; ""];
system"l ",.ut.home,"/core/utils/metrics.q";

.ut.feature "load-time configuration";
.ut.false["METRICS_ENABLED unset -> disabled"; {.metrics.enabled}];
.ut.false["install is a no-op when disabled"; {.metrics.install[]}];
.ut.match["default prefix"; {.metrics.prefix}; "kdbx_tick_"];
.ut.match["the const label proc comes from -procName"; {.metrics.constLabels}; (enlist `proc)!enlist "UT_0"];
.ut.match["the generic process collector is registered"; {key .metrics.collectors}; enlist `process];
.ut.true["readiness defaults to true"; {.metrics.ready[]}];
.ut.match["env parsing: METRICS_ENABLED=1 is parsed, not matched"; {setenv[`METRICS_ENABLED;enlist "1"]; r:1=.metrics.i.envJ[`METRICS_ENABLED;0]; setenv[`METRICS_ENABLED;""]; r}; 1b];
.ut.match["env parsing: unset -> default"; {.metrics.i.envJ[`NO_SUCH_VAR_UT; 7]}; 7];

.ut.feature "sample construction";
.ut.match["g: a one-row gauge without labels"; {.metrics.g[`x;"help";1]}; enlist `mname`mtype`mhelp`mlabels`mval!(`x;`gauge;"help";()!();1)];
.ut.match["gl: gauge with labels"; {first[.metrics.gl[`x;"h";(enlist `t)!enlist "a";2]]`mlabels}; (enlist `t)!enlist "a"];
.ut.match["c: counter"; {first[.metrics.c[`x;"h";3]]`mtype}; `counter];
.ut.match["cl: counter with labels"; {r:first .metrics.cl[`x;"h";(enlist `t)!enlist "a";3]; (r`mtype;r`mlabels)}; (`counter;(enlist `t)!enlist "a")];
.ut.eq["rows raze into one table"; {count raze (.metrics.g[`a;"";1];.metrics.g[`b;"";2])}; 2];
.ut.type["rows are tables"; {.metrics.g[`a;"";1]}; 98h];

.ut.feature "formatting";
.ut.match["boolean -> 1/0"; {.metrics.i.fmt each 1b,0b}; ("1";"0")];
.ut.match["long -> integer text"; {.metrics.i.fmt 42}; "42"];
.ut.match["int / short / byte -> integer text"; {.metrics.i.fmt each (42i;42h;0x2a)}; ("42";"42";"42")];
.ut.match["float -> fixed six decimals"; {.metrics.i.fmt 1.5}; "1.500000"];
.ut.match["real -> fixed six decimals"; {.metrics.i.fmt 2.5e}; "2.500000"];
.ut.match["label value escaping: backslash first, then quote and newline"; {.metrics.i.esc "a\\b\"c\nd"}; "a\\\\b\\\"c\\nd"];
.ut.match["symbol label value"; {.metrics.i.esc `sym}; "sym"];
.ut.match["one-char label value"; {.metrics.i.esc "P"}; enlist "P"];
.ut.match["help escaping leaves quotes alone"; {.metrics.i.escHelp "say \"hi\"\n"}; "say \"hi\"\\n"];
.ut.match["labels: const plus collector, the collector wins on a clash"; {.metrics.i.lbl (`proc`t)!("P";"x")}; "{proc=\"P\",t=\"x\"}"];
.ut.match["labels: const only"; {.metrics.i.lbl ()!()}; "{proc=\"UT_0\"}"];
.ut.match["labels: none at all"; {c:.metrics.constLabels; .metrics.constLabels:()!(); r:.metrics.i.lbl ()!(); .metrics.constLabels:c; r}; ""];
.ut.true["isnull: a null atom"; {.metrics.i.isnull 0N}];
.ut.false["isnull: a non-null atom"; {.metrics.i.isnull 1}];
.ut.true["isnull: a non-atom is malformed and dropped like a null"; {.metrics.i.isnull 1 2}];

.ut.feature ".metrics.render";
.ut.true["the generic process collector renders up / heap / build_info"; {l:"\n" vs .metrics.render[]; all (any .ut.like[;"kdbx_tick_up{*} 1"] each l; any .ut.like[;"kdbx_tick_q_heap_bytes{*"] each l; any .ut.like[;"kdbx_tick_build_info{*qversion=*} 1"] each l; any .ut.like[;"kdbx_tick_timer_funcs{*} 0"] each l)}];
.metrics.collectors:()!();                       / deterministic output from here on
.metrics.collectors[`t1]:{[] raze (.metrics.g[`up;"Up.";1]; .metrics.gl[`rows;"Rows.";(enlist `table)!enlist "trade";10]; .metrics.gl[`rows;"Rows.";(enlist `table)!enlist "quote";20])};
out:.metrics.render[];
lines:"\n" vs out;
.ut.true["HELP once per metric name, prefixed"; {1=sum lines like "# HELP kdbx_tick_rows Rows."}];
.ut.true["TYPE once per metric name"; {1=sum lines like "# TYPE kdbx_tick_rows gauge"}];
.ut.true["one sample per label set, const label first"; {all ("kdbx_tick_rows{proc=\"UT_0\",table=\"trade\"} 10";"kdbx_tick_rows{proc=\"UT_0\",table=\"quote\"} 20") in lines}];
.ut.true["an unlabelled sample still carries the const label"; {"kdbx_tick_up{proc=\"UT_0\"} 1" in lines}];
.ut.true["samples of one name are grouped under its HELP/TYPE"; {i:lines?"# TYPE kdbx_tick_rows gauge"; all lines[i+1 2] like "kdbx_tick_rows{*"}];
.ut.true["the exposition ends with a newline"; {"\n"=last out}];
.ut.match["a custom prefix is applied at render time"; {.metrics.prefix:"x_"; r:first "\n" vs .metrics.render[]; .metrics.prefix:"kdbx_tick_"; r}; "# HELP x_up Up."];
.metrics.collectors[`t2]:{[] .metrics.g[`gone;"Null sample.";0N]};
.ut.false["a null sample is dropped, not rendered as 0"; {any ("\n" vs .metrics.render[]) like "*gone*"}];
.metrics.collectors[`bad]:{[] '"collector exploded"};
.ut.true["a failing collector is skipped; the others still render"; {n:count WARNS; r:.metrics.render[]; (count[WARNS]>n) and any ("\n" vs r) like "kdbx_tick_up*"}];
.ut.true["the warning names the failure"; {any WARNS like "metrics: collector failed: collector exploded"}];
.metrics.collectors[`notatable]:{[] 42};
.ut.true["a collector returning a non-table is ignored"; {any ("\n" vs .metrics.render[]) like "kdbx_tick_up*"}];
.ut.match["no collectors -> empty string"; {c:.metrics.collectors; .metrics.collectors:()!(); r:.metrics.render[]; .metrics.collectors:c; r}; ""];
.ut.match["only null samples -> empty string"; {c:.metrics.collectors; .metrics.collectors:(enlist `n)!enlist {[] .metrics.g[`z;"";0N]}; r:.metrics.render[]; .metrics.collectors:c; r}; ""];

.ut.feature ".metrics.i.ph routes";
req:{[path] .metrics.i.ph (path; ()!())};
.ut.true["/metrics -> 200 text with the exposition"; {.ut.like[req "metrics";"HTTP/1.1 200 OK*kdbx_tick_up*"]}];
.ut.true["/metrics?verbose=1 -> the query string is ignored"; {.ut.like[req "metrics?verbose=1";"HTTP/1.1 200 OK*kdbx_tick_up*"]}];
.ut.true["/health -> 200 ok"; {.ut.like[req "health";"HTTP/1.1 200 OK*ok*"]}];
.ut.true["/ready -> 200 when .metrics.ready is 1b"; {.ut.like[req "ready";"HTTP/1.1 200 OK*ready*"]}];
.ut.true["/ready -> 503 when .metrics.ready is 0b"; {.metrics.ready:{[] 0b}; r:req "ready"; .metrics.ready:{[] 1b}; .ut.like[r;"HTTP/1.1 503*not ready*"]}];
.ut.true["/ready -> 503 when .metrics.ready returns a non-boolean"; {.metrics.ready:{[] 1}; r:req "ready"; .metrics.ready:{[] 1b}; .ut.like[r;"HTTP/1.1 503*"]}];
.ut.true["/ready -> 503 and a warning when .metrics.ready signals"; {.metrics.ready:{[] '"nope"}; n:count WARNS; r:req "ready"; .metrics.ready:{[] 1b}; (.ut.like[r;"HTTP/1.1 503*"]) and count[WARNS]>n}];
.ut.true["an unknown route falls through to the previous owner (404 default)"; {.ut.like[req "other";"HTTP/1.1 404*"]}];
.ut.true["the root route falls through too"; {.ut.like[req "";"HTTP/1.1 404*"]}];
.ut.true["a bare string request (no header dict) is accepted"; {.ut.like[.metrics.i.ph "health";"HTTP/1.1 200 OK*"]}];

.ut.feature ".metrics.install";
.metrics.enabled:1b;
.z.ph:{[x] .h.hn["200 OK";`txt;"owner\n"]};
.ut.true["install returns 1b when enabled"; {.metrics.install[]}];
.ut.true[".z.ph is the metrics handler"; {.z.ph~.metrics.i.ph}];
.ut.true["the previous owner answers unknown routes"; {.ut.like[.z.ph ("whatever";()!());"HTTP/1.1 200 OK*owner*"]}];
.ut.true["metrics routes are answered first"; {.ut.like[.z.ph ("health";()!());"HTTP/1.1 200 OK*ok*"]}];
.ut.true["a re-install keeps the original previous owner (no self-capture)"; {.metrics.install[]; .metrics.install[]; .ut.like[.z.ph ("whatever";()!());"HTTP/1.1 200 OK*owner*"]}];
