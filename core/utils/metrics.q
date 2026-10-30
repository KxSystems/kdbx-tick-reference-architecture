// core/utils/metrics.q - Prometheus exposition + liveness/readiness over each process's EXISTING port.
//
// A q process serves q-IPC (.z.pg/.z.ps) and HTTP GET (.z.ph) on the SAME
// socket, so this adds no listener, no extra Service port and — the actual
// point — no probe that has to spawn q. A kubelet exec probe shelling out to
// `q -c ... hopen` pays licence checkout plus interpreter startup on every
// tick, several times a minute, in every pod; an httpGet against the port the
// process is already listening on costs one GET.
//
// Routes (GET only; anything else falls through to the previous .z.ph):
//   /metrics  Prometheus text exposition, text/plain
//   /health   liveness  — 200 whenever the interpreter answers at all
//   /ready    readiness — 200 when .metrics.ready[] is true, else 503
//
// Opt-in via METRICS_ENABLED=1. Unset ⇒ nothing here installs .z.ph and no
// timer/collector runs, so bare-metal and compose behaviour is byte-for-byte
// unchanged. Loaded by core/utils/main.q, which means it loads BEFORE a process has
// defined its own tables — so only the generic collectors register here. Each
// process adds its own at the foot of its script via `.metrics.collectors[...]`
// (see the block at the end of gw.q for the pattern) and, if it needs a
// non-trivial readiness condition, overrides .metrics.ready.
//
// WHY READINESS IS DELIBERATELY SHALLOW: a k8s readinessProbe removes the pod
// from its Service endpoints. QP and GW dial QR *through* its Service, and QPs
// are what make a worker vectorCapable — so gating QR's readiness on "search is
// routable" deadlocks the stack (QR unready → no endpoints → QP cannot register
// → no capable worker → QR never ready). Index/search state is therefore
// exported as a METRIC to alert on, never as a readiness gate. Only override
// .metrics.ready with a condition that cannot depend on a peer reaching you.

.metrics.i.envJ:{[k;d] v:getenv k; $[0=count v; d; "J"$v]};

// Env booleans are parsed, never matched: getenv returns a char VECTOR, so
// `"1"~getenv`X` compares an atom to a vector and is ALWAYS 0b. That exact bug
// silently disabled the cuVS gate in hdb.q — see its CUVS_ENABLED comment.
.metrics.enabled:1=.metrics.i.envJ[`METRICS_ENABLED; 0];

// Metric-name prefix. Prometheus convention is one prefix per subsystem; every
// name below is registered without it and gets it at render time.
.metrics.prefix:$[0<count getenv`METRICS_PREFIX; getenv`METRICS_PREFIX; "kdbx_tick_"];

// Labels stamped onto every sample. `proc` is not redundant with the scrape
// target's own `instance` label: procName carries the triplet ordinal (HDB_0 vs
// HDB_1), which is the dimension almost every query here groups by, and it
// survives a pod IP change.
.metrics.constLabels:enlist[`proc]!enlist $[`procName in key CLI_ARGS; first CLI_ARGS`procName; "unknown"];

// Registry: name → nullary function returning a metric table (see .metrics.g).
// A collector that signals is caught and skipped, so one broken collector
// degrades its own metrics instead of 500-ing the whole scrape.
.metrics.collectors:()!();

// Readiness predicate. Default is "the interpreter answered", i.e. identical to
// liveness — read the header note before making it anything else.
.metrics.ready:{[] 1b};

.metrics.i.start:.z.p;

// ── Sample construction ──────────────────────────────────────────────────────
// Column names are deliberately m-prefixed: `name`, `type`, `value` and `help`
// are all q reserved words, and a column that shadows one turns every qsql
// clause touching it into a coin flip.
.metrics.i.schema:([] mname:`$(); mtype:`$(); mhelp:(); mlabels:(); mval:());

.metrics.i.rec:{[nm;ty;hlp;lbl;v]
    enlist `mname`mtype`mhelp`mlabels`mval!(nm;ty;hlp;lbl;v)
 };

// Each returns a ONE-ROW table so a collector can build its result with `raze`
// over a list, and per-row metrics with `raze f'[labels;values]`.
.metrics.g :{[nm;hlp;v]     .metrics.i.rec[nm;`gauge;   hlp; ()!(); v]};   / gauge
.metrics.gl:{[nm;hlp;lbl;v] .metrics.i.rec[nm;`gauge;   hlp; lbl;   v]};   / gauge + labels
.metrics.c :{[nm;hlp;v]     .metrics.i.rec[nm;`counter; hlp; ()!(); v]};   / counter
.metrics.cl:{[nm;hlp;lbl;v] .metrics.i.rec[nm;`counter; hlp; lbl;   v]};   / counter + labels

// ── Formatting ───────────────────────────────────────────────────────────────
// Escape order matters: the backslash rule must run FIRST or it re-escapes the
// backslashes the later rules just introduced.
.metrics.i.esc:{[x]
    s:$[10h=abs type x; (),x; -11h=type x; string x; 11h=type x; " " sv string x; .Q.s1 x];
    ssr/[s; ("\\"; "\""; "\n"); ("\\\\"; "\\\""; "\\n")]
 };

// HELP is single-line and unquoted, so only backslash and newline need care.
.metrics.i.escHelp:{[x]
    s:$[10h=abs type x; (),x; -11h=type x; string x; .Q.s1 x];
    ssr/[s; ("\\"; "\n"); ("\\\\"; "\\n")]
 };

// A non-atom is a malformed sample, not a zero — drop it with the nulls.
.metrics.i.isnull:{[x] $[0>type x; null x; 1b]};

.metrics.i.fmt:{[v]
    t:abs type v;
    $[1h=t;             $[v; "1"; "0"];            / boolean → 1/0
      t in 4 5 6 7h;    string `long$v;            / byte/short/int/long
      t in 8 9h;        .Q.f[6; `float$v];         / real/float, fixed notation
                        .Q.s1 v]                   / shouldn't happen; visible if it does
 };

// Collector-supplied labels win over the const ones, so a collector can
// override `proc` when it reports on a PEER rather than on itself (QR does).
.metrics.i.lbl:{[d]
    m:.metrics.constLabels, $[99h=type d; d; ()!()];
    if[0=count m; :""];
    "{", (","sv {[k;v] (string k),"=\"",.metrics.i.esc[v],"\""}'[key m; value m]), "}"
 };

.metrics.i.safe:{[f]
    r:@[f; ::; {[e] .log.warn["metrics: collector failed: ",e]; 0#.metrics.i.schema}];
    $[98h=type r; r; 0#.metrics.i.schema]
 };

// HELP/TYPE are emitted ONCE per metric name with every sample of that name
// grouped beneath. A repeated TYPE line for the same name makes the entire
// scrape invalid, not just that metric — which is why render groups rather than
// walking the table row by row.
.metrics.i.block:{[t;nm]
    s:select from t where mname=nm;
    full:.metrics.prefix, string nm;
    "\n" sv (
        ("# HELP ",full," ",.metrics.i.escHelp first s`mhelp;
         "# TYPE ",full," ",string first s`mtype),
        {[full;lbl;v] full, .metrics.i.lbl[lbl], " ", .metrics.i.fmt v}[full]'[s`mlabels; s`mval]
        ), enlist ""
 };

.metrics.render:{[]
    t:raze .metrics.i.safe each value .metrics.collectors;
    if[0=count t; :""];
    // Drop null samples rather than emitting a misleading 0. Prometheus has no
    // "unknown", and an absent series is the honest encoding — `absent()` in a
    // rule can alert on it, whereas a fabricated 0 cannot be distinguished from
    // a real zero.
    t:select from t where not .metrics.i.isnull each mval;
    if[0=count t; :""];
    raze .metrics.i.block[t] each distinct t`mname
 };

// ── Generic collectors (every process) ───────────────────────────────────────
.metrics.collectors[`process]:{[]
    w:.Q.w[];
    raze (
        .metrics.g[`up;              "1 while this process is serving.";                            1];
        .metrics.g[`uptime_seconds;  "Seconds since process start.";                                `long$(.z.p - .metrics.i.start) % 1000000000];
        .metrics.g[`start_time_seconds; "Process start time, unix epoch seconds.";                  `long$(.metrics.i.start - 1970.01.01D00:00:00.000000000) % 1000000000];
        // .Q.w[] is the only memory view q exposes; `heap` is what the OS sees
        // as RSS-ish and `used` what q thinks it holds. The GAP between them is
        // the number that matters operationally — it is what .Q.gc[] returns,
        // and a widening gap is the 45GB-RES incident signature.
        .metrics.g[`q_heap_bytes;    "q heap size (.Q.w`heap).";                                    w`heap];
        .metrics.g[`q_used_bytes;    "Bytes q reports as in use (.Q.w`used).";                      w`used];
        .metrics.g[`q_peak_bytes;    "Peak heap since start (.Q.w`peak).";                          w`peak];
        .metrics.g[`q_wmax_bytes;    "Heap limit from -w, 0 if unset (.Q.w`wmax).";                 w`wmax];
        .metrics.g[`q_mmap_bytes;    "Bytes currently memory-mapped (.Q.w`mmap).";                  w`mmap];
        .metrics.g[`q_syms;          "Interned symbol count (.Q.w`syms).";                          w`syms];
        .metrics.g[`q_syms_bytes;    "Bytes held by the symbol table (.Q.w`symw).";                 w`symw];
        .metrics.g[`q_handles;       "Open IPC/file handles (count .z.W).";                         count key .z.W];
        .metrics.g[`timer_funcs;     "Functions registered in .timer.funcs.";                       count key .timer.funcs];
        .metrics.g[`timer_interval_ms; "Timer period from \\t, 0 if the timer is off.";             `long$first system"t"];
        .metrics.gl[`build_info;     "Always 1; carries version labels.";
                    `qversion`qrelease!(string .z.K; string .z.k);                                  1]
    )
 };

// ── HTTP surface ─────────────────────────────────────────────────────────────
// Rank 1 (implicit x) to match the .z.ph contract without naming the request.
.metrics.i.notFound:{.h.hn["404 Not Found"; `txt; "not found\n"]};
.metrics.i.prev:.metrics.i.notFound;

// Match rather than cast: a ready predicate that returns a non-boolean (or
// signals) must read as NOT ready, never as truthy.
.metrics.i.isReady:{[] 1b~@[.metrics.ready; ::; {[e] .log.warn["metrics: ready check failed: ",e]; 0b}]};

.metrics.i.ph:{[x]
    // x is (request; header-dict). q strips the leading "/" before handing it
    // over, so "/metrics?verbose=1" arrives as "metrics?verbose=1" and "/" as "".
    u:$[0h=type x; first x; x];
    p:`$first "?" vs $[10h=abs type u; (),u; string u];
    $[p~`metrics; .h.hn["200 OK";                    `txt; .metrics.render[]];
      p~`health;  .h.hn["200 OK";                    `txt; "ok\n"];
      p~`ready;   $[.metrics.i.isReady[];
                      .h.hn["200 OK";               `txt; "ready\n"];
                      .h.hn["503 Service Unavailable"; `txt; "not ready\n"]];
      // Not ours — hand back to whatever owned .z.ph before us (kx.rest in
      // REST_GW, q's own landing page elsewhere).
      .metrics.i.prev x]
 };

// Idempotent. REST_GW must call this a SECOND time after .rest.register,
// because .rest.init replaces .z.ph wholesale; the identity guard is what makes
// that safe — without it the re-install would capture our own handler as `prev`
// and recurse until the stack blew.
.metrics.install:{[]
    if[not .metrics.enabled; :0b];
    if[not .z.ph~.metrics.i.ph;
        .metrics.i.prev:$[`ph in key `.z; .z.ph; .metrics.i.notFound]];
    .z.ph:.metrics.i.ph;
    1b
 };

if[.metrics.enabled;
    .metrics.install[];
    .log.info[("Metrics enabled on the process port at /metrics, /health, /ready (prefix %s)"; .metrics.prefix)];
 ];
