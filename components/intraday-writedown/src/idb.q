// components/intraday-writedown/src/idb.q - Intraday Database
//
// Serves the `idb query tier: the CURRENT day's flushed int-partitions, loaded into memory
// from <IDB_DIR>/stage/<date>/, and nothing else. The WDB owns the staging: it commits an
// int-partition with one rename and then calls `.idb.load[date;hi]` here, before the query
// RDBs are told to shed those rows. A closed day is not served from here, merged or not: the
// WDB (at end of day) and every query RDB (at end of day and after each replay) call
// `.idb.setDate`, so the day rolls even when the WDB is down. From the roll until the WDB has
// merged the closed day and the HDBs have reloaded, that day's rows are in no query tier.
//
// The WDB never waits on this process: it sends `.idb.loadAck[date;hi;id]` asynchronously and
// reports the flush when the confirmation `(`.wdb.idbAck; id; result)` comes back on the same
// connection (or, after a bounded wait, without it). An IDB that is hung therefore delays a shed
// by that bound; it cannot stop the WDB's heartbeat, flush or merge. The query RDBs do the same
// after every replay (`.idb.loadAckTo`, confirmed with `.rdb.idbAck`): none of them waits either.
//
// Int-partitions are named <seq>_<lo>_<hi>[_end] (see wdb.q) and loaded in the order of the
// PARSED seq. Loading is incremental: only names not loaded yet are read, up to the `hi` the
// WDB names; a loaded name that has gone from disk means a full reload of the date. Builds
// under <IDB_DIR>/wip/ and names that do not parse are never read.
//
// On a cold start the day served is the tickerplant's (-tpPort; asked once, at start), so an
// IDB restarted after a midnight the WDB missed does not serve the closed day; when the TP is
// not up yet (a stack start) it is read from the staging and corrected by the first
// `.idb.setDate`.
//
// q components/intraday-writedown/src/idb.q -p $IDB_PORT -hdbDir $HDB_DIR -idbDir $IDB_DIR \
//     -schemaDir $SCHEMA_DIR [-tpPort $TICK_PORT [-tpHost h]] [-T $QUERY_TIMEOUT] -procName IDB
//
// The unit suite loads this file with .idb.i.lib set to 1b: definitions only, no bootstrap.

.idb.i.lib:@[value; `.idb.i.lib; 0b];
if[not .idb.i.lib;
    .ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
    system"l ",.ra.i.core,"/utils/main.q";
    .log.info["Initializing IDB"]];

// @desc Staging root (hsym): <idbDir>/stage/<date>/<int-partition>/<table>/
.idb.stage:` sv (hsym `$first CLI_ARGS[`idbDir]),`stage;

// @desc HDB root (hsym): the sym enumeration domain
.idb.hdb:hsym `$first CLI_ARGS[`hdbDir];

// @desc The day served (null until the cold start), the int-partition names loaded, in load
// order, and whether the last sym read failed
.idb.date:0Nd;
.idb.loaded:`symbol$();
.idb.symStale:0b;
.idb.i.badNames:`symbol$();

// @desc Tables served: the catalog's persisted tables that exist here
.idb.tables:{[] .catalog.persisted[] inter tables`.};

// @desc Parse an int-partition name into `seq`lo`hi`end`ok (as .wdb.parseName)
.idb.i.parseName:{[nm]
    p:"_" vs string nm;
    bad:`seq`lo`hi`end`ok!(0N;0N;0N;0b;0b);
    if[not count[p] in 3 4; :bad];
    if[not all {(0<count x) and all x in .Q.n} each 3#p; :bad];
    if[(4=count p) and not "end"~p 3; :bad];
    `seq`lo`hi`end`ok!("J"$p 0; "J"$p 1; "J"$p 2; 4=count p; 1b)
 };
.idb.i.noParts:([] name:`symbol$(); seq:`long$(); lo:`long$(); hi:`long$(); end:`boolean$());
// @desc The int-partitions of a date in seq order; names that do not parse are ignored and
// logged once
.idb.parts:{[d]
    ns:@[key; ` sv .idb.stage,`$string d; {()}];
    if[(0=count ns) or not 11h=type ns; :.idb.i.noParts];
    r:.idb.i.parseName each ns;
    if[count bad:(ns where not r[;`ok]) except .idb.i.badNames;
        .idb.i.badNames,:bad;
        .log.warn["Ignoring ",string[count bad]," staging entry(ies) of ",string[d]," that are not int-partitions: "," " sv string bad]];
    ok:where r[;`ok];
    if[0=count ok; :.idb.i.noParts];
    `seq xasc ([] name:ns ok; seq:r[ok;`seq]; lo:r[ok;`lo]; hi:r[ok;`hi]; end:r[ok;`end])
 };

.idb.i.clear:{[] t:.idb.tables[]; @[`.; t; 0#]; @[; `sym; `g#] each t; .idb.loaded:`symbol$();};

// @desc Ask the tickerplant for its date over a one-shot connection (1 s to connect). The seam
// the unit suite replaces.
.idb.i.tpAsk:{[]
    h:hopen (.tls.dial[.cli.host`tpHost; first CLI_ARGS`tpPort]; 1000);
    r:@[h; (`.u.wdb.date; ::); {[h;e] hclose h; 'e}[h]];
    hclose h;
    r
 };
// @desc The tickerplant's date, 0Nd when there is no -tpPort, the TP is not up (a stack start:
// the IDB is launched before the core) or it does not answer with a date.
.idb.i.tpDate:{[]
    if[not `tpPort in key CLI_ARGS; :0Nd];
    r:@[.idb.i.tpAsk; (::); {[e] .log.info["The tickerplant did not give its date (",e,"): the day served is read from the staging"]; 0Nd}];
    $[-14h=type r; r; 0Nd]
 };

// @desc The day the staging alone suggests: the newest date under stage/ that is not sealed;
// the day after it when it is sealed (its merge is the WDB's business); the calendar when
// nothing is staged
.idb.i.stagedDate:{[]
    ns:@[key; .idb.stage; {()}];
    ds:$[(0=count ns) or not 11h=type ns; `date$(); {x where not null x} "D"$string ns];
    if[0=count ds; :.z.D];
    d:max ds;
    $[any (.idb.parts d)`end; d+1; d]
 };

// @desc The day to serve on a cold start: the tickerplant's date when it can be asked, else
// what the staging suggests (.idb.i.stagedDate). The staging alone is not enough: a day that
// closed while the WDB was down is not sealed, so an IDB restarted after that midnight would
// serve the closed day again until an RDB or the WDB told it otherwise.
.idb.i.coldDate:{[]
    d:.idb.i.stagedDate[];
    t:.idb.i.tpDate[];
    if[null t; :d];
    if[t<>d; .log.info[("The tickerplant is on %s; the staging suggested %s (a day closed while the WDB was down, or nothing flushed yet)"; string t; string d)]];
    t
 };

// @desc Move to day `d`: empty the tables and forget what was loaded. Never moves back.
//
// @return        {symbol}    `ok when the day changed, `same when d is not after the day served
.idb.setDate:{[d]
    if[(not null .idb.date) and d<=.idb.date; :`same];
    .idb.date:d;
    .idb.i.clear[];
    .log.info[("IDB serving %s"; string d)];
    `ok
 };

// @desc Read one table of one int-partition, symbols de-enumerated against the sym just read
.idb.i.read:{[d;nm;t]
    p:` sv .idb.stage,(`$string d),nm,t;
    if[()~key p; :()];
    r:select from get ` sv p,`;
    c:where (type each flip r) within 20 76h;
    $[count c; ![r; (); 0b; c!{(value;x)} each c]; r]
 };

// @desc Load the int-partitions of day `d` that are not loaded yet and end at or below `hi`
// (0W for everything committed), in seq order. A later day moves the IDB to it first; an
// earlier day is refused. A failed sym read keeps the tables as they are.
//
// @param d       {date}
// @param lim     {long}      load partitions whose hi is at or below this index
// @return        {symbol}    `ok | `stale (d is before the day served) | `symStale
.idb.load:{[d;lim]
    if[(null .idb.date) or d>.idb.date; .idb.setDate d];
    if[d<.idb.date; :`stale];
    r:@[{`sym set get x; 1b}; ` sv .idb.hdb,`sym; {[e] e}];
    if[not r~1b;
        .idb.symStale:1b;
        .log.error["IDB: the sym file could not be read, keeping the tables as they are: ",r];
        :`symStale];
    .idb.symStale:0b;
    p:.idb.parts d;
    if[count gone:.idb.loaded except p`name;
        .log.warn["IDB: ",string[count gone]," loaded int-partition(s) are gone from the staging of ",string[d],": reloading the day"];
        .idb.i.clear[]];
    new:select from p where hi<=lim, not name in .idb.loaded;
    if[0=count new; :`ok];
    ts:.idb.tables[];
    {[d;ts;nm] {[d;nm;t] if[count r:.idb.i.read[d;nm;t]; t insert r]}[d;nm] each ts}[d;ts] each new`name;
    @[; `sym; `g#] each ts;
    .idb.loaded,:new`name;
    .log.info[("IDB load: %d new int-partition(s) of %s, %d loaded"; count new; string d; count .idb.loaded)];
    `ok
 };

// @desc Async reply to the caller (the seam the unit suite replaces)
.idb.i.reply:{[m] neg[.z.w] m; neg[.z.w][];};

// @desc `.idb.load[d;lim]`, then tell the caller it is done: `(cb; id; result)`, sent async on
// the caller's connection. A caller sends this asynchronously and never waits on this process:
// the WDB (cb `.wdb.idbAck, through .idb.loadAck) reports the flush to the tickerplant when the
// confirmation arrives; a query RDB (cb `.rdb.idbAck) asks for it after every replay. A load
// that signals is confirmed too, with the error text as a symbol: the caller must not wait for
// a load that will never happen.
//
// @param cb      {symbol}    the function the confirmation calls on the caller
// @param d       {date}
// @param lim     {long}      load partitions whose hi is at or below this index
// @param id      {long}      the caller's token, returned as it came
// @return        {symbol}    what .idb.load returned
.idb.loadAckTo:{[cb;d;lim;id]
    r:.[.idb.load; (d;lim); {[e] .log.error["IDB load failed: ",e]; `$"error: ",e}];
    @[.idb.i.reply; (cb; id; r); {[e] .log.warn["IDB: the load confirmation could not be sent: ",e]}];
    r
 };
// @desc The WDB's form: the confirmation is `(`.wdb.idbAck; id; result)`.
.idb.loadAck:{[d;lim;id] .idb.loadAckTo[`.wdb.idbAck; d; lim; id]};

// @desc Operator: load everything committed for the day served (a full reload when the staging
// was replaced, e.g. after .wdb.resetDay)
.idb.reload:{[] .idb.load[.idb.date; 0W]};

// @desc Async query executor used by scatter-gather callers (see core/src/rdb.q)
.db.execAsync:{[reqID;src;query]
    res:@[value; query; {`error`msg!("Query failed";x)}];
    neg[.z.w] (`.qp.collectResult; reqID; src; res); neg[.z.w][];
 };

.metrics.collectors[`idb]:{[]
    ts:.idb.tables[];
    raze (
        .metrics.g[`idb_date; "The day served, as days since 2000.01.01."; `long$.idb.date];
        .metrics.g[`idb_int_partitions; "Int-partitions loaded for the day served."; count .idb.loaded];
        .metrics.g[`idb_sym_stale; "1 when the last read of the HDB sym file failed (the tables were kept)."; .idb.symStale];
        $[0=count ts; 0#.metrics.i.schema;
            raze .metrics.gl[`idb_rows;"Rows loaded per table."]'[{enlist[`table]!enlist string x} each ts; count each value each ts]]
    )
 };

.idb.main:{[]
    // Schemas, so the tables exist (empty) before the first load; only persisted tables are served
    .main.loadDir["Schema"; $[`schemaDir in key CLI_ARGS; first CLI_ARGS[`schemaDir]; getenv`SCHEMA_DIR]];
    .catalog.checkSchemas[tables`.];
    ![`.; (); 0b; tables[`.] except .catalog.persisted[]];
    @[; `sym; `g#] each tables`.;
    // Cold start: pick the day and load whatever the WDB has committed for it
    .idb.date:.idb.i.coldDate[];
    .idb.load[.idb.date; 0W];
    .timer.funcs[`gc]:{[] .Q.gc[]};
    .ra.extend[];
    if[not system"t"; system"t 60000"];
    .log.info[("IDB successfully initialized on port [%s] | staging=[%s] | serving %s"; `long$first system"p"; 1_string .idb.stage; string .idb.date)];
 };

// @desc Evaluate incoming async messages: `.idb.setDate` from the query RDBs and the WDB,
// `.idb.loadAck` and `.idb.reload` from the WDB, `.idb.loadAckTo` from the query RDBs
.z.ps:{value x};

if[not .idb.i.lib; .idb.main[]];
