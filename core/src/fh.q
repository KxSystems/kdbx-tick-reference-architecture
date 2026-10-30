// core/src/fh.q - Feedhandler Process
//
// Connects to the Tickerplant with exponential-backoff retry, then on every timer tick runs
// every publisher registered in the .fh.upsert namespace. Publishers are loaded from the
// `.q` files in -fhDir (FH_ANALYTIC_DIR); each is a niladic function that reads its source,
// transforms, and publishes with `neg[TP_H] (".u.upd"; `table; value flip rows)`.
//
//   .fh.upsert.myFeed:{[] rows:...; neg[TP_H] (".u.upd"; `energyRaw; value flip rows)};
//
// q core/src/fh.q -p $FH_PORT -tpPort $TICK_PORT -fhDir $FH_ANALYTIC_DIR -fhTimer $FH_TIMER -procName FH
//
// Extension point: after the publishers are loaded, before the timer starts.

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing FH"];

// @desc Tickerplant handle — null until connected; re-dialled on the next tick after a loss
TP_H:0N;
.fh.tpTarget:.tls.dial[.cli.host`tpHost; first CLI_ARGS[`tpPort]];

// @desc Open a TP connection with exponential backoff + jitter, fatal-exiting after `maxRetries`
.fh.connectTPWithRetry:{[maxRetries]
    i:0;
    h:0N;
    while[(i < maxRetries) and null h;
        h:@[hopen; .fh.tpTarget; {.log.warn[x]; 0N}];
        if[null h;
            delay:(0.1 * 2 xexp i) + 0.1 * first 1?1f;
            .log.warn[("TP connect attempt %d/%d failed, retrying in %s ms";i+1;maxRetries;string`long$1000*delay)];
            system"sleep ",string delay;
        ];
        i+:1;
    ];
    if[null h; .ra.fatal["Failed to connect to TP after ",string[maxRetries]," attempts — exiting"]];
    h
    };

TP_H:.fh.connectTPWithRetry[10];
.log.info[("Connected to TP at port [%s]"; first CLI_ARGS[`tpPort])];

// @desc Clear a disconnected TP handle; the next feed tick retries the connection
.hooks.pc[`fhTp]:{[h] if[h~TP_H; TP_H::0N; .log.warn["Lost connection to TP"]]};

// Publishers: every .q file in -fhDir defines one or more .fh.upsert.* functions
.main.loadDir["FH publishers"; first CLI_ARGS[`fhDir]];
.fh.publishers:{[] 1_key .fh.upsert};
if[0=count .fh.publishers[]; .ra.fatal["No .fh.upsert.* publishers defined by the files in ",first CLI_ARGS[`fhDir]]];
.log.info[("Publishers: %s"; .fh.publishers[])];

// @desc Timer dispatch — reconnect if needed, then run every publisher under protected
// evaluation so one failing publisher neither stops the others nor the timer.
.timer.funcs[`fhUpsert]:{[]
    if[null TP_H; TP_H::@[hopen; .fh.tpTarget; {0N}]; if[not null TP_H; .log.info["Reconnected to TP"]]];
    if[null TP_H; :()];
    {[f] .Q.trp[{[f] .fh.upsert[f] (::)}; f;
        {[f;e;bt] .log.error[("Publisher [%s] failed: %s"; string f; e)]; .log.debug["Backtrace:\n",.Q.sbt bt]}[f]]
     } each .fh.publishers[];
    };

// @desc Timer interval with a default and a warning, so an empty -fhTimer never READS the
// interval instead of setting it (which left the FH connected and publishing nothing).
.fh.i.timerMs:{[raw]
    d:"60000";
    if[0=count raw; .log.warn["No -fhTimer supplied — defaulting to ",d," ms"]; :d];
    s:$[10h=type raw; raw; first raw];
    if[(0=count s) or null "J"$s; .log.warn["Unparseable -fhTimer [",s,"] — defaulting to ",d," ms"]; :d];
    s
 };
.fh.timerMs:.fh.i.timerMs CLI_ARGS[`fhTimer];

// ── Extension point ──────────────────────────────────────────────────────
.ra.extend[];

system"t ",.fh.timerMs;
.log.info[("Timer interval set to every [%s] ms"; .fh.timerMs)];
.log.info["Successfully initialized FH"];

// ── Metrics ──────────────────────────────────────────────────────────────
.metrics.collectors[`fh]:{[]
    raze (
        .metrics.g[`fh_tp_connected;      "1 if TP_H is a live handle.";not null TP_H];
        .metrics.g[`fh_timer_interval_ms; "Configured -fhTimer publish interval, ms.";`long$"J"$.fh.timerMs];
        .metrics.g[`fh_publishers;        "Publishers registered in .fh.upsert.";count .fh.publishers[]]
    )
 };
