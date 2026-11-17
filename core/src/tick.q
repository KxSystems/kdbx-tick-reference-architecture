// core/src/tick.q - Tickerplant Process
//
// Globals used:
//   .u.w - dictionary of tables->(handle;syms)
//   .u.i - msg count in log file
//   .u.j - total msg count (log file plus those held in buffer)
//   .u.t - table names
//   .u.L - tp log filename, e.g. `:./sym2008.09.11
//   .u.l - handle to tp log file
//   .u.d - date
//
// Loads every `.q` schema from -schemaDir, checks them against the deployment catalog, opens
// (or rotates) the TP log under $TPLOG_NAME/-tplogDir, accepts subscriptions from RDB / RTE /
// other clients, fans publishes out, and rolls the day over via `.u.endofday` on midnight.
// On boot the date (and so the log) comes from the newest log for the prefix when that log is
// dated today or later, otherwise from the calendar (`.u.bootDate`): a restart after a forced
// `.u.endofday[]` resumes the post-EOD day instead of reopening the day the RDB already saved.
//
// q core/src/tick.q -p $TICK_PORT -schemaDir $SCHEMA_DIR -tplogDir $TPLOG_DIR [-noPersist 1] -procName TP
//
// Extension point: after u.q is loaded and before .u.tick boots (so an extension can add
// tables, hooks or shed-subscriber relays before the subscription map is built).

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing tickerplant"];

// Ephemeral realtime toggle (-noPersist 1): no tplog is written, so a demo feed never lands
// on disk. The RDB is launched with the same flag and skips its end-of-day save.
NO_PERSIST:(`noPersist in key CLI_ARGS) and 1=first "J"$CLI_ARGS[`noPersist];
if[NO_PERSIST; .log.warn["-noPersist set: tickerplant will NOT write a tplog (ephemeral realtime)"]];

// Load every schema file so every table this TP publishes is defined locally, then check the
// catalog names exactly these tables.
.main.loadDir["Schema"; first CLI_ARGS[`schemaDir]];
.catalog.checkSchemas[tables`.];
.log.info[("Successfully loaded schemas:\t %s"; tables[])];

if[not system"p";system"p 5010"];

system"l ",.ra.corePath"src/u.q";
\d .u

// @desc Open or rotate the tickerplant log for date `x`
// Creates the log if missing, replays it via `-11!(-2;L)` to recover counts, aborts on corruption.
ld:{if[not type key L::`$(-10_string L),string x;.[L;();:;()]];
    i::j::-11!(-2;L);
    if[0<=type i;-2 (string L)," is a corrupt log. Truncate to length ",(string last i)," and restart";exit 1];
    hopen L
    };

// @desc The date to boot on: the newest `<prefix><yyyy.mm.dd>` log among file names `y`
// when it is dated today (`z`) or later, otherwise today.
// The date a TP is on is durable state, not the wall clock: after a forced `.u.endofday[]` the
// TP is a day ahead of the calendar with a fresh log, and the RDB has saved the previous day to
// the HDB. A restart that took `.z.D` would reopen the saved day's log, the RDB would replay a
// day already on disk and the post-EOD rows would fall out of its memory (N1). Yesterday's log
// (a restart after midnight) does not count: today starts a new log as before. Files that are
// not exactly `<prefix><yyyy.mm.dd>` (a `.bak`, another prefix) are ignored.
//
// @param x       {string}    TP log file prefix (e.g. "sym")
// @param y       {symbol[]}  File names in the log directory (`key` of it; () when missing)
// @param z       {date}      Today
// @return        {date}
bootDate:{[x;y;z] if[0=count y:(),y; :z]; n:count x; f:string y where (y like x,"????.??.??") and (n+10)=count each string y; max z,ds where not null ds:"D"$n _/:f};

// @desc Bootstrap the tickerplant — initialize pub/sub state, validate schema, open log
// Validates that every published table starts with `time,sym (else throws 'timesym),
// applies `g#sym` to in-memory tables, sets the date (see `bootDate`; today when logging is
// off), and opens the TP log when y is non-empty.
//
// Clock: the TP's day is the LOCAL date (.z.D), it rolls at local midnight (`ts`, from .z.P),
// and a row that arrives without a time is stamped with the local time of day ("n"$.z.P).
// Everything downstream that stamps or cuts by time of day (the feeds' .z.N, the
// intraday-writedown cutoff and watermark) uses the same local clock, never .z.n / .z.p.
//
// @param x       {string}    TP log file prefix (e.g. "sym")
// @param y       {string}    Log directory ("" disables on-disk logging)
tick:{init[];
    if[not min(`time`sym~2#key flip value@)each t;'`timesym];
    @[;`sym;`g#]each t;
    d::$[count y;bootDate[x;key hsym`$":",y;.z.D];.z.D];
    if[l::count y;L::`$":",y,"/",x,10#".";l::ld d]
    };

// @desc End-of-day procedure — broadcast `.u.end` to subscribers, advance the date, rotate log
endofday:{end d;d+:1;if[l;hclose l;l::0(`.u.ld;d)]};

// @desc Date-rollover guard — fires `endofday` when a new wall-clock day begins
ts:{if[d<x;if[d<x-1;system"t 0";'"more than one day?"];endofday[]]};

// Two timer / upd shapes depending on whether the system timer was already running at load.
// Variant A (system timer pre-set): publish-then-clear loop, zero-latency upd.
if[system"t";
    .timer.funcs[`tick]:{pub'[t;value each t];@[`.;t;@[;`sym;`g#]0#];i::j;ts .z.D};
    upd:{[t;x]
        .log.debug[("[FLOW TP] upd received | table=%s rows=%d subs=%d"; string t; $[98h=type x;count x;count first x]; count .u.w t)];
        if[not -16=type first first x;if[d<"d"$a:.z.P;.z.ts[]];a:"n"$a;x:$[0>type first x;a,x;(enlist(count first x)#a),x]];
        t insert x;if[l;l enlist (`upd;t;x);j+:1];
        }
    ];

// Variant B (no system timer set): start a 1s timer and publish on upd (latency-first).
if[not system"t";system"t 1000";
    .timer.funcs[`tick]:{ts .z.D};
    upd:{[t;x]ts"d"$a:.z.P;
        .log.debug[("[FLOW TP] upd received | table=%s rows=%d subs=%d"; string t; $[98h=type x;count x;count first x]; count .u.w t)];
        if[not -16=type first first x;a:"n"$a;x:$[0>type first x;a,x;(enlist(count first x)#a),x]];
        f:key flip value t;pub[t;$[0>type first x;enlist f!x;flip f!x]];if[l;l enlist (`upd;t;x);i+:1];
        }
    ];

\d .

// ── Extension point ──────────────────────────────────────────────────────
.ra.extend[];

// Boot the tickerplant: log-file prefix from $TPLOG_NAME, log directory from -tplogDir
// (empty in ephemeral mode, so .u.tick keeps l::0 and never opens a log).
.u.tick[getenv[`TPLOG_NAME]; $[NO_PERSIST; ""; first CLI_ARGS[`tplogDir]]];
.log.info[$[NO_PERSIST;
    "Tickerplant successfully initialized. Ephemeral mode (-noPersist 1): no tplog written";
    ("Tickerplant successfully initialized. Logging to:\t %r"; .u.L)]];

// ── Metrics ──────────────────────────────────────────────────────────────
.metrics.collectors[`tp]:{[]
    msgsTotal :$[`j in key `.u; .u.j; 0N];
    msgsLogged:$[`i in key `.u; .u.i; 0N];
    logBytes  :$[`L in key `.u; @[hcount; .u.L; 0N]; 0N];
    rdbLbl:{enlist[`peer]!enlist string x} each exec procName from .u.RDB_CONNECTIONS;
    raze (
        .metrics.c[`tp_msgs_total;         "Total messages received (.u.j); null in ephemeral -noPersist mode.";msgsTotal];
        .metrics.c[`tp_msgs_logged_total;  "Messages written to the tplog (.u.i); null in ephemeral -noPersist mode.";msgsLogged];
        .metrics.g[`tp_log_bytes;          "Tplog file size in bytes; null when there is no tplog.";logBytes];
        .metrics.g[`tp_subscribers;        "Distinct subscriber handles across all tables (.u.w).";
            count distinct raze {x[;0]} each value .u.w];
        .metrics.g[`tp_rdb_connections;    "RDBs registered (.u.RDB_CONNECTIONS).";count .u.RDB_CONNECTIONS];
        .metrics.g[`tp_persist_enabled;    "1 unless launched with -noPersist 1.";not NO_PERSIST];
        $[0=count .u.RDB_CONNECTIONS; 0#.metrics.i.schema;
            raze .metrics.gl[`tp_rdb_connection_alive;"Per-peer RDB connection alive flag."]'[rdbLbl; exec alive from .u.RDB_CONNECTIONS]]
    )
 };
