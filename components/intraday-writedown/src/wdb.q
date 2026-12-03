// components/intraday-writedown/src/wdb.q - Writedown Database (the saver)
//
// The only process that writes the persisted tables when intraday-writedown is attached. It
// subscribes to the tickerplant on its own connection (not through core/utils/sub.q and not as
// an RDB role: it takes no part in the RDB election and serves no queries), holds the rows that
// arrived since the last flush, and
//   - every FLUSH_INTV_MIN minutes asks the TP for a cut and writes everything in memory as one
//     int-partition under <IDB_DIR>/stage/<date>/ (the IDB serves it, the query RDBs shed it);
//   - at end of day seals the day with a final int-partition and merges the day's
//     int-partitions into the HDB date partition, built aside and renamed into place, then
//     writes the per-date closure record <HDB_DIR>/closed$/<date>;
//   - on every start and reconnect finds the days it did not close from disk alone and
//     rebuilds them from their TP logs before it goes live.
//
// Indices, not times. A cut is a message index into the day's TP log, issued by the TP in the
// publish stream ((`.wdb.cut; date; i) arrives after message i-1 and before message i), so
// memory holds exactly the messages W .. i-1 whatever their `time` column says. The watermark W
// of a date is read from the int-partition names, never from a side file: the rename that
// publishes a partition is the one step that moves it.
//
// Int-partition name: <seq>_<lo>_<hi>[_end]
//   seq     ten digits, zero padded, one more than the highest seq of the date; partitions are
//           ordered by the PARSED seq, never by name
//   lo, hi  message indices, half open: the partition holds messages lo .. hi-1
//   _end    the day's final partition (the seal); hi is the day's message count. Committed even
//           when it holds no table
// Per date: W = the largest hi (0 with no partition); sealed = an _end partition exists;
// contiguous = in seq order the first lo is 0 and every lo is the previous hi.
//
// Layout under <IDB_DIR> (the IDB never `\l`s it):
//   stage/<date>/<name>/<table>/     committed int-partitions
//   wip/<op>/<name>/<table>/         a build in progress, renamed into stage/<date>/
//   .saver                           the saver fence (key=value text; state=claimed while the
//                                    holder recovers, state=registered once it is subscribed)
//   quarantine/<date>.<stamp>/       staging moved aside by .wdb.resetDay
//
// One saver. Before it recovers or merges anything this process takes the saver role at the
// tickerplant (.u.wdb.claim, one synchronous call): a second WDB, on this host or another, is
// refused there and never touches the staging or the HDB. Only then does it write .saver,
// recover, and register (.u.wdb.reg, which subscribes it). A process that does not hold the
// role commits and merges nothing (.wdb.i.fence).
//
// The IDB is never waited for. Every message to it is asynchronous on one kept connection
// (opened with a timeout). A flush is reported to the TP when the IDB confirms it has loaded the
// partition (.idb.loadAck -> .wdb.idbAck) or, when it has not answered within a sixth of
// WDB_SAVER_TIMEOUT_MS, without it and with a warning: a hung IDB delays the shed by that long
// and cannot stop the heartbeat, the flush or the merge.
//
// Recovery of STATE is built in (.wdb.connect, .wdb.recoverDay): an unclosed day is found by
// "it has staging or a TP log, and no closure record". Restarting a dead PROCESS is not: that
// is core/scripts/monitor.sh when someone or cron runs it, and the systemd units of a later
// change for unattended bare-metal supervision. See the component README, "Supervision".
//
// -noPersist 1 (no TP log): the flush and the merge still run; what cannot be done is the
// rebuild from a log. Rows that arrive while the WDB is down are lost (one flush interval plus
// the downtime), the indices are a monotone label rather than a log offset, and a gap in the
// names closes the day complete=0 reason=gap.
//
// q components/intraday-writedown/src/wdb.q -p $WDB_PORT -tpPort $TICK_PORT [-tpHost h] \
//    -hdbDir $HDB_DIR -idbDir $IDB_DIR -idbPort $IDB_PORT [-idbHost h] -tplogDir $TPLOG_DIR \
//    -schemaDir $SCHEMA_DIR -hdbPort <p0 p1 ...> [-hdbHost <h0 h1 ...>] -flushIntvMin $FLUSH_INTV_MIN \
//    [-noPersist 1] -procName WDB
//
// Settings (env; each has its default here so a process started by hand behaves the same):
//   WDB_SAVER_TIMEOUT_MS (30000)      the WDB beats the TP at a third of it; a sixth of it bounds
//                                     the connect to the IDB and the wait for its load confirmation
//   WDB_REPLAY_CHUNK_ROWS (1000000)   rows in memory before a replay commits a partition
//   WDB_CLOSED_REPORT_DAYS (10)       days of closed dates a registration reports
//   PART_STAGE_MAX_AGE_HOURS (24)     age at which an abandoned build under wip/ is swept
//   TP_RECONNECT_MS (2000)            reconnect cadence while the TP is unreachable
//   WDB_FAULT (unset)                 a fault point at which the process exits, for the kill tests
//
// Operator entry points: .wdb.status[], .wdb.closeDay[d], .wdb.resetDay[d], .wdb.addHdb[host;port].
//
// The unit suite loads this file with .wdb.i.lib set to 1b: definitions only, no bootstrap
// (main.q, schemas, the fatal checks, the first connect and the timer are all in .wdb.main).

.wdb.i.lib:@[value; `.wdb.i.lib; 0b];
if[not .wdb.i.lib;
    .ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
    system"l ",.ra.i.core,"/utils/main.q";
    // the partition primitives: main.q loads them from core 1.5; the guard covers a standalone load
    if[not `begin in key `.part; system"l ",.ra.i.core,"/utils/part.q"];
    .log.info["Initializing WDB"]];

// ── Settings ─────────────────────────────────────────────────────────────
.wdb.i.envJ:{[n;d] v:"J"$getenv n; $[null v; d; v]};
.wdb.i.arg:{[n;d] $[n in key CLI_ARGS; first CLI_ARGS n; d]};

// @desc -noPersist 1: the TP writes no log, so nothing can be rebuilt from one
.wdb.noPersist:(`noPersist in key CLI_ARGS) and 1=first "J"$CLI_ARGS`noPersist;

// @desc Minutes between marks (floored at 1)
.wdb.flushIntv:1|{$[null x; 5; x]} "J"$.wdb.i.arg[`flushIntvMin; getenv`FLUSH_INTV_MIN];
.wdb.timeoutMs:1000|.wdb.i.envJ[`WDB_SAVER_TIMEOUT_MS; 30000];
// @desc Bound, in ms, on the connect to the IDB and on the wait for its load confirmation
.wdb.idbTimeoutMs:250|.wdb.timeoutMs div 6;
// @desc Bound, in ms, on the connect to the TP and to an HDB
.wdb.connectMs:5000;
.wdb.chunkRows:1|.wdb.i.envJ[`WDB_REPLAY_CHUNK_ROWS; 1000000];
.wdb.closedReportDays:0|.wdb.i.envJ[`WDB_CLOSED_REPORT_DAYS; 10];
.wdb.stageMaxAgeH:1|.wdb.i.envJ[`PART_STAGE_MAX_AGE_HOURS; 24];
.wdb.reconnectMs:250|.wdb.i.envJ[`TP_RECONNECT_MS; 2000];
// @desc Seconds between retries of an unclosed past day (a merge that failed on a full disk)
.wdb.retrySec:300;

// @desc Roots (hsym). `.wdb.tplogDir` is a string, "" when there is no -tplogDir.
.wdb.hdb:hsym `$.wdb.i.arg[`hdbDir; ""];
.wdb.idbRoot:hsym `$.wdb.i.arg[`idbDir; ""];
.wdb.stage:` sv .wdb.idbRoot,`stage;
.wdb.wip:` sv .wdb.idbRoot,`wip;
.wdb.saverFile:` sv .wdb.idbRoot,`.saver;
.wdb.tplogDir:.wdb.i.arg[`tplogDir; ""];
.wdb.tpTarget:.tls.dial[.wdb.i.arg[`tpHost; "localhost"]; .wdb.i.arg[`tpPort; "0"]];
.wdb.idbTarget:.tls.dial[.wdb.i.arg[`idbHost; "localhost"]; .wdb.i.arg[`idbPort; "0"]];

// ── State ────────────────────────────────────────────────────────────────
.wdb.tables:`symbol$();          / .catalog.owned[`wdb] inter tables`. (set in .wdb.main)
.wdb.h:0Ni;                      / TP handle; null while not connected
.wdb.registered:0b;              / 1b between a successful registration and the disconnect
.wdb.held:0b;                    / 1b between a claim the TP accepted and the disconnect (it holds the saver role)
.wdb.idbH:0Ni;                   / the kept connection to the IDB; null while there is none
.wdb.epoch:0;                    / the epoch the TP gave this registration
.wdb.instance:`$"-" sv (.ra.procName; string .z.h; string .z.i; string "j"$.z.p);
.wdb.date:0Nd;                   / the TP's date this process is flushing
.wdb.W:0;                        / index of the first message held in memory (the next partition's lo)
.wdb.state:`starting;            / `starting`idle`recovering`merging
.wdb.markSent:0Np;               / when the outstanding mark was sent; null when none is
.wdb.lastMark:0Np;               / when the last mark was sent
.wdb.lastFlush:0Np;              / when the last int-partition was committed
.wdb.m:0;                        / -noPersist only: messages received since the last cut
.wdb.enumMs:0f;                  / duration of the last int-partition build
.wdb.i.aheadReg:0b;              / the last registration was refused with 'wdb-ahead
.wdb.i.aheadDays:`date$();       / past days whose staging is beyond their TP log
// @desc 1b while some staging is beyond its TP log (needs .wdb.resetDay)
.wdb.ahead:{[] .wdb.i.aheadReg or 0<count .wdb.i.aheadDays};
.wdb.eodFailed:0Nd;              / the last day whose merge failed, null when none
.wdb.hdbReloadFailures:0;
.wdb.i.migrated:0b;
.wdb.i.claimed:0b;               / 1b once this process wrote .saver (it held the role at least once)
// @desc Flushes committed and not yet reported to the TP: each waits for the IDB to confirm the
// load (.wdb.idbAck) or for its deadline
.wdb.i.idbWait:([] id:`long$(); date:`date$(); idx:`long$(); epoch:`long$(); deadline:`timestamp$());
.wdb.i.idbSeq:0;
.wdb.i.idbStale:0b;              / 1b when a message to the IDB was not delivered or not confirmed: it is told again (.wdb.i.idbResync)
.wdb.i.idbTried:0Np;
.wdb.i.lastSent:0Np;
.wdb.i.lastTry:0Np;
.wdb.i.lastRetry:0Np;
// @desc Past days whose recovery ran and left them unclosed (`failed or `ahead) -> when that
// attempt started. Such a day is not attempted again before .wdb.retrySec has passed
// (.wdb.i.recoverAll), whoever asks: the timer, or a connect that is repeated every
// TP_RECONNECT_MS because the registration after the recovery keeps being refused.
.wdb.i.tried:(`date$())!`timestamp$();
.wdb.i.seq:0;
.wdb.i.badNames:`symbol$();

// @desc The HDB reload list ([] host; port), strings: -hdbHost / -hdbPort, widened by .wdb.addHdb
.wdb.hdbs:{[]
    p:$[`hdbPort in key CLI_ARGS; CLI_ARGS`hdbPort; ()];
    h:$[`hdbHost in key CLI_ARGS; CLI_ARGS`hdbHost; count[p]#enlist "localhost"];
    ([] host:count[p]#h,count[p]#enlist "localhost"; port:p)
 }[];

// ── Seams (the unit suite replaces these) ────────────────────────────────
.wdb.i.now:{[] .z.p};
// @desc Async to the TP, flushed. A send on a dead handle is the close hook's business.
.wdb.i.tpSend:{[m] if[null .wdb.h; :()]; .wdb.i.lastSent:.wdb.i.now[]; @[{neg[.wdb.h] x; neg[.wdb.h][]}; m; {[e] .log.warn["Send to the TP failed: ",e]}];};
.wdb.i.tpSync:{[m] .wdb.h m};
.wdb.i.tpOpen:{[] hopen (.wdb.tpTarget; .wdb.connectMs)};
.wdb.i.tpClose:{[h] @[hclose; h; {}];};
// @desc The kept connection to the IDB, opened with a timeout when there is none
.wdb.i.idbOpen:{[] hopen (.wdb.idbTarget; .wdb.idbTimeoutMs)};        / the timeout is a long (an int is a type error)
.wdb.i.idbDrop:{[] if[not null .wdb.idbH; @[hclose; .wdb.idbH; {}]]; .wdb.idbH:0Ni;};
// @desc One ASYNC message to the IDB, handed to the kernel before this returns. Never a
// synchronous call: an IDB that is hung (not down) accepts the connection and the bytes and
// answers nothing, and a sync call would wait for it for ever. Signals when the IDB cannot be
// reached within the timeout or the send fails (the connection is then forgotten).
.wdb.i.idbSend:{[m]
    if[null .wdb.idbH; .wdb.idbH:.wdb.i.idbOpen[]];
    r:@[{neg[.wdb.idbH] x; neg[.wdb.idbH][]; 1b}; m; {[e] e}];
    if[not r~1b; .wdb.i.idbDrop[]; 'r];
 };
// @desc One-shot synchronous call to an HDB (`target` is a .tls.dial symbol); the connect is bounded
.wdb.i.hdbSync:{[target;m] h:hopen (target; .wdb.connectMs); r:@[h; m; {[h;e] hclose h; 'e}[h]]; hclose h; r};
// @desc Fault points for the live kill tests: when WDB_FAULT names `point` the process exits.
// Points: beforeRename, afterRename, beforeSeal, midMerge:<table>, afterClose, beforeAck.
.wdb.i.fault:{[point] if[(count point) and point~getenv`WDB_FAULT; .log.error["WDB_FAULT=",point,": exiting at the fault point"]; exit 1];};
.wdb.i.pidAlive:{[pid] (enlist "0")~first @[system; "kill -0 ",string[pid]," 2>/dev/null; echo $?"; {enlist enlist "1"}]};
// @desc The command line of `pid` on this host, "" when there is no such process
// (no "|| true" in the command: q's system captures nothing of a command list joined by ||, so the
// earlier ps|grep guard never saw a process; a pid that is gone makes ps fail, which is trapped)
.wdb.i.cmdOf:{[pid] r:@[system; "ps -p ",string[pid]," -o command= 2>/dev/null"; {()}]; $[count r; first r; ""]};
// @desc The port this process listens on
.wdb.i.myPort:{[] `long$system "p"};

// ── Paths and small files ────────────────────────────────────────────────
.wdb.i.s:{[p] 1_string p};
.wdb.i.rmrf:{[p] s:.wdb.i.s p; if[(count[s]>count .wdb.i.s .wdb.idbRoot) and s like (.wdb.i.s .wdb.idbRoot),"/*"; @[system; "rm -rf '",s,"'"; {[e] .log.warn["rm failed: ",e]}]];};
.wdb.i.mkdir:{[p] system "mkdir -p '",.wdb.i.s[p],"'";};
.wdb.i.exists:{[p] not ()~key p};
// @desc <procName>-<host tag>-<pid>-<seq>-<nanos>: unique within a host and across restarts
.wdb.i.op:{[] .wdb.i.seq+:1; `$"-" sv (.ra.procName; .part.hostTag[]; string .z.i; string .wdb.i.seq; string "j"$.z.p)};
.wdb.i.stageOf:{[d] ` sv .wdb.stage,`$string d};
.wdb.i.stamp:{[] ssr[ssr[16#string .wdb.i.now[]; "[.:]"; ""]; "D"; "T"]};

// @desc key=value lines of a small text file as a dictionary of strings (()!() when absent)
.wdb.i.readKv:{[f]
    ls:@[read0; f; {()}];
    ls:ls where ls like "*=*";
    if[0=count ls; :(`symbol$())!()];
    i:ls?\:"=";
    (`$i#'ls)!(i+1)_'ls
 };
// @desc Write key=value lines to <f>.<op> and rename over `f`
.wdb.i.writeKv:{[f;d]
    tmp:`$string[f],".",string .wdb.i.op[];
    tmp 0: {[k;v] string[k],"=",$[10h=type v; v; -10h=type v; enlist v; string v]}'[key d; value d];
    system "mv '",.wdb.i.s[tmp],"' '",.wdb.i.s[f],"'";
 };

// ── Int-partition names ──────────────────────────────────────────────────
// @desc The name of an int-partition
.wdb.partName:{[seq;lo;hi;final] `$("_" sv ((-10#"0000000000",string seq); string lo; string hi)),$[final; "_end"; ""]};

// @desc Parse a name into `seq`lo`hi`end`ok (ok is 0b for anything that is not three longs,
// optionally followed by "end")
.wdb.parseName:{[nm]
    p:"_" vs string nm;
    bad:`seq`lo`hi`end`ok!(0N;0N;0N;0b;0b);
    if[not count[p] in 3 4; :bad];
    if[not all {(0<count x) and all x in .Q.n} each 3#p; :bad];
    if[(4=count p) and not "end"~p 3; :bad];
    `seq`lo`hi`end`ok!("J"$p 0; "J"$p 1; "J"$p 2; 4=count p; 1b)
 };

.wdb.i.noParts:([] name:`symbol$(); seq:`long$(); lo:`long$(); hi:`long$(); end:`boolean$());
// @desc The int-partitions under a directory, in seq order. Entries that do not parse are
// ignored and logged once.
.wdb.i.partsIn:{[dir]
    ns:@[key; dir; {()}];
    if[(0=count ns) or not 11h=type ns; :.wdb.i.noParts];
    r:.wdb.parseName each ns;
    if[count bad:(ns where not r[;`ok]) except .wdb.i.badNames;
        .wdb.i.badNames,:bad;
        .log.warn["Ignoring ",string[count bad]," entry(ies) under ",.wdb.i.s[dir]," that are not int-partitions: "," " sv string bad]];
    ok:where r[;`ok];
    if[0=count ok; :.wdb.i.noParts];
    `seq xasc ([] name:ns ok; seq:r[ok;`seq]; lo:r[ok;`lo]; hi:r[ok;`hi]; end:r[ok;`end])
 };
// @desc The committed int-partitions of a date: ([] name; seq; lo; hi; end) in seq order
.wdb.parts:{[d] .wdb.i.partsIn .wdb.i.stageOf d};
.wdb.i.wmark:{[p] $[count p; max p`hi; 0]};
.wdb.i.contig:{[p] $[count p; (0=first p`lo) and all (1_p`lo)=-1_p`hi; 1b]};
// @desc Watermark of a date: the largest hi, 0 when the date has no partition
.wdb.wmark:{[d] .wdb.i.wmark .wdb.parts d};
// @desc 1b when the date has its final (_end) partition
.wdb.sealed:{[d] any (.wdb.parts d)`end};
// @desc 1b when the date's partitions start at 0 and each begins where the previous one ended
.wdb.contiguous:{[d] .wdb.i.contig .wdb.parts d};

// ── TP logs and unclosed days ────────────────────────────────────────────
// @desc The TP log of date `d` (hsym), or ` when there is no -tplogDir or no such file
.wdb.i.tplogOf:{[d]
    if[0=count .wdb.tplogDir; :`];
    f:hsym `$.wdb.tplogDir,"/",getenv[`TPLOG_NAME],string d;
    $[()~key f; `; f]
 };
.wdb.i.logDates:{[]
    if[(0=count .wdb.tplogDir) or .wdb.noPersist; :`date$()];
    fs:@[key; hsym `$.wdb.tplogDir; {()}];
    if[(0=count fs) or not 11h=type fs; :`date$()];
    n:count pre:getenv`TPLOG_NAME;
    fs:string fs;
    fs:fs where (fs like pre,"????.??.??") and (n+10)=count each fs;
    ds:"D"$n _/:fs;
    ds where not null ds
 };
.wdb.i.stagedDates:{[]
    ns:@[key; .wdb.stage; {()}];
    if[(0=count ns) or not 11h=type ns; :`date$()];
    ds:"D"$string ns;
    asc ds where not null ds
 };
// @desc Dates before `before` that have staging or a TP log and no closure record, ascending
.wdb.unclosed:{[before]
    ds:asc distinct .wdb.i.stagedDates[],.wdb.i.logDates[];
    ds:ds where ds<before;
    ds where not .part.closed[.wdb.hdb] each ds
 };

// ── The saver fence ──────────────────────────────────────────────────────
.wdb.i.readSaver:{[] .wdb.i.readKv .wdb.saverFile};
// @desc The epoch on record in .saver (0 when there is none): a registration asks for one above it
.wdb.i.saverEpoch:{[] s:.wdb.i.readSaver[]; $[`epoch in key s; 0^"J"$s`epoch; 0]};
// @desc Write the fence. `state` is `claimed (the role is held, the days found unclosed are being
// closed, nothing is subscribed yet) or `registered (the scripts wait for this one: hooks.sh).
.wdb.i.writeSaver:{[state]
    .wdb.i.writeKv[.wdb.saverFile; `epoch`instance`procName`host`hostTag`pid`port`state`at!(.wdb.epoch; .wdb.instance; .ra.procName; .z.h; .part.hostTag[]; .z.i; .wdb.i.myPort[]; state; .wdb.i.now[])];
    .wdb.i.claimed:1b;
 };
// @desc Called before every commit and every merge. A process that never held the saver role
// writes nothing (the claim at the tickerplant comes first: .wdb.i.connected). Once it has, a
// .saver naming another instance means it was replaced: fatal.
.wdb.i.fence:{[]
    if[not .wdb.i.claimed;
        '"saver: this WDB (",string[.wdb.instance],") does not hold the saver role (the tickerplant has accepted no claim from it): nothing is written"];
    s:.wdb.i.readSaver[];
    if[0=count s; .log.warn["The saver fence ",.wdb.i.s[.wdb.saverFile]," is gone: writing it again"]; .wdb.i.writeSaver $[.wdb.registered; `registered; `claimed]; :()];
    if[not (s`instance)~string .wdb.instance;
        .ra.fatal["This WDB (",string[.wdb.instance],") was replaced as the saver by ",(s`instance),": stopping before it writes"]];
 };

// @desc Is the saver on record in .saver (`s`, as .wdb.i.readSaver gives it) ANOTHER WDB that is
// alive on this host? Judged by what the record says of it, not by "some wdb.q has that pid":
// another instance; this host and pid namespace; a port that is not this process's (a WDB
// started in place of a dead one listens on its port, so the one on record cannot be alive);
// the pid alive; and its command line a wdb.q listening on the recorded port. A record with no
// port (written by an earlier build) is judged by the pid and the wdb.q alone. This is the one
// check that does not need the tickerplant: it covers a TP that restarted and forgot a saver
// that is still merging. Every other case is the claim's.
.wdb.i.rival:{[s]
    if[not all `host`instance`pid in key s; :0b];
    if[(s`instance)~string .wdb.instance; :0b];
    if[not $[`hostTag in key s; (s`hostTag)~.part.hostTag[]; (s`host)~string .z.h]; :0b];
    pid:"J"$s`pid;
    if[(null pid) or pid=.z.i; :0b];
    port:$[`port in key s; "J"$s`port; 0N];
    if[(not null port) and port=.wdb.i.myPort[]; :0b];
    if[not .wdb.i.pidAlive pid; :0b];
    cmd:" ",.wdb.i.cmdOf[pid]," ";
    if[not cmd like "*wdb.q *"; :0b];
    $[(null port) or port=0; 1b; cmd like "* -p ",string[port]," *"]
 };

// ── Sweep of abandoned builds under wip/ ─────────────────────────────────
// @desc Remove an <op> directory under wip/ when its process is this host's, in this pid
// namespace, and no longer alive (.part.i.dead: a WDB in another container is never judged by
// its pid), or when it is older than PART_STAGE_MAX_AGE_HOURS. Never by name pattern alone.
// Returns the number removed.
.wdb.i.sweepWip:{[]
    ns:@[key; .wdb.wip; {()}];
    if[(0=count ns) or not 11h=type ns; :0];
    old:`$last each "/" vs/: @[system; "find '",.wdb.i.s[.wdb.wip],"' -mindepth 1 -maxdepth 1 -type d -mmin +",string[60*.wdb.stageMaxAgeH]," 2>/dev/null"; {()}];
    dead:ns where .part.i.dead each ns;      / this host AND this pid namespace only: see .part.hostTag
    rm:distinct dead,ns inter old;
    {.wdb.i.rmrf ` sv .wdb.wip,x} each rm;
    if[count rm; .log.info["Swept ",string[count rm]," abandoned build(s) under ",.wdb.i.s .wdb.wip]];
    count rm
 };
.wdb.i.sweep:{[]
    @[.wdb.i.sweepWip; (::); {[e] .log.warn["Sweep of wip/ failed: ",e]}];
    @[{.part.sweep[.wdb.hdb; .part.staleMin]}; (::); {[e] .log.warn["Sweep of the HDB build area failed: ",e]}];
 };

// ── Live tables ──────────────────────────────────────────────────────────
// @desc Subscriber upd: keep the rows of the tables this process owns. Under -noPersist count
// the message (the label of a partition committed at a disconnect).
upd:{[t;x]
    if[.wdb.noPersist; .wdb.m+:1];
    if[t in .wdb.tables;
        @[t insert; x; {[t;e] .log.warn[("Insert failed for [%s]: %s"; string t; e)]}[t]]];
 };
.wdb.i.live:{[] .wdb.tables!{0!value x} each .wdb.tables};
.wdb.i.clearLive:{[] @[`.; .wdb.tables; 0#]; @[; `sym; `g#] each .wdb.tables;};
.wdb.i.rowsInMemory:{[] $[count .wdb.tables; sum count each value each .wdb.tables; 0]};

// ── Commit of one int-partition ──────────────────────────────────────────
// @desc Write `data` (table -> rows) as the int-partition of messages lo .. hi-1 of `date`:
// built under wip/<op>/<name>/ and renamed into stage/<date>/ in one step. Tables with no rows
// are not written; with no rows at all nothing is committed unless `final` (the seal is
// committed even when empty). Signals when the build or the rename fails: the caller keeps its
// rows. Returns the partition name, or ` when nothing was committed.
//
// @param date    {date}
// @param lo      {long}      index of the first message held
// @param hi      {long}      one past the last message held
// @param final   {boolean}   1b for the day's last partition (_end)
// @param data    {dict}      table name -> unkeyed table
.wdb.commitPart:{[date;lo;hi;final;data]
    .wdb.i.fence[];
    data:(where 0<count each data)#data;
    if[(0=count data) and not final; :`];
    p:.wdb.parts date;
    name:.wdb.partName[$[count p; 1+max p`seq; 0]; lo; hi; final];
    opd:` sv .wdb.wip,.wdb.i.op[];
    build:` sv opd,name;
    t0:.wdb.i.now[];
    r:.[{[build;data]
            .wdb.i.mkdir build;
            {[build;t;rows] (` sv build,t,`) set .Q.en[.wdb.hdb] @[0!rows; `sym; `#]}[build]'[key data; value data];
            1b}; (build;data); {[e] e}];
    if[not r~1b; .wdb.i.rmrf opd; '"commit of ",string[name]," for ",string[date]," failed while building: ",r];
    .wdb.enumMs:(`long$.wdb.i.now[]-t0)%1e6;
    if[final; .wdb.i.fault "beforeSeal"];
    .wdb.i.fault "beforeRename";
    dst:` sv .wdb.i.stageOf[date],name;
    r:@[{[x] .wdb.i.mkdir x 0; system "r ",.wdb.i.s[x 1]," ",.wdb.i.s x 2; 1b}; (.wdb.i.stageOf date; build; dst); {[e] e}];
    / .part.i.osWhy: the reason without the build's full path (q cuts a signal at about 250 characters); the path is logged
    if[not r~1b;
        .log.error[("Commit of %s for %s: rename of %s to %s failed: %s"; string name; string date; .wdb.i.s build; .wdb.i.s dst; r)];
        .wdb.i.rmrf opd;
        '"commit of ",string[name]," for ",string[date]," failed at the rename: ",.part.i.osWhy r];
    .wdb.i.fault "afterRename";
    .wdb.i.rmrf opd;
    .wdb.lastFlush:.wdb.i.now[];
    .log.info[("Int-partition committed | date=%s name=%s rows=%d"; string date; string name; sum count each data)];
    name
 };

// ── TP messages ──────────────────────────────────────────────────────────
.wdb.i.beat:{[] if[.wdb.held; .wdb.i.tpSend (`.u.wdb.beat; .wdb.epoch; .wdb.state; .wdb.date)];};
// @desc Change the state and tell the TP at once. The TP knows the state from the beats alone
// and picks the silence limit by it (tp-ext.q, .u.wdb.i.limitMs): a busy state (`recovering,
// `merging) must be said before the work starts, and the END of one as soon as it ends, or a
// saver that hangs right after a merge, a recovery or a replay is held to the busy limit (30
// minutes) instead of WDB_SAVER_TIMEOUT_MS until its next periodic beat, a third of that later.
// Leaving a busy state is not said by a process that only holds the role (the claim, before the
// registration): the TP goes on applying the busy limit until it registers, as it did.
.wdb.i.setState:{[s]
    if[s~.wdb.state; :()];
    .wdb.state:s;
    if[(s in `recovering`merging) or .wdb.registered; .wdb.i.beat[]];
 };
.wdb.i.mark:{[] .wdb.markSent:.wdb.lastMark:.wdb.i.now[]; .wdb.i.tpSend (`.u.wdb.mark; .wdb.epoch);};
.wdb.i.ack:{[d;ok;info] if[.wdb.registered; .wdb.i.tpSend (`.u.wdb.eodAck; .wdb.epoch; d; ok; info)];};

// @desc The cut the TP issues for a mark, in the publish stream: memory holds exactly the
// messages W .. i-1. Write them as one int-partition, load it into the IDB, then report the
// flush so the TP relays the shed: a row may be in both tiers for the length of the relay and
// is never in neither.
//
// @param date    {date}      the TP's date at the cut
// @param i       {long}      the cut index
.wdb.cut:{[date;i]
    .wdb.markSent:0Np;
    if[(not date=.wdb.date) or i<.wdb.W;
        .log.warn[("Ignoring a cut for %s at %d: this WDB is on %s at %d"; string date; i; string .wdb.date; .wdb.W)];
        :()];
    if[(i>.wdb.W) and 0<.wdb.i.rowsInMemory[];
        r:.[.wdb.commitPart; (date; .wdb.W; i; 0b; .wdb.i.live[]); {[e] (`failed;e)}];
        if[`failed~first r;
            .log.error["Flush failed, the rows stay in memory and the next cut covers them: ",last r];
            :()];
        .wdb.i.clearLive[];
        .wdb.W:i; .wdb.m:0;
        :.wdb.i.loadThen[date; i]];
    // nothing committed: report the index at once, unless an earlier flush still waits for the
    // IDB (a later index reported first would shed the rows of the earlier one too soon)
    $[count .wdb.i.idbWait; .wdb.i.loadThen[date; i]; .wdb.i.flushed[date; i]];
 };

// ── The IDB: load, then report ───────────────────────────────────────────
.wdb.i.flushed:{[date;i] .wdb.i.tpSend (`.u.wdb.flushed; .wdb.epoch; date; i);};

// @desc A fire-and-forget message to the IDB (.idb.setDate, .idb.load, .idb.reload). 1b when it
// was handed over; an IDB that cannot be reached is a warning (it finds the day and loads what
// is committed when it starts).
.wdb.i.idbTell:{[m]
    r:@[{.wdb.i.idbSend x; 1b}; m; {[e] e}];
    if[not r~1b;
        .wdb.i.idbStale:1b; .wdb.i.idbTried:.wdb.i.now[];
        .log.warn[("IDB signal %s failed (it loads what is committed when it starts, and is told again when it answers): %s"; string first m; r)]];
    r~1b
 };

// @desc From the timer, while the IDB missed something (a message that could not be sent, a load
// it did not confirm): once per WDB_SAVER_TIMEOUT_MS tell it the day and have it load what is
// committed. An IDB that was hung across a flush or an end of day catches up within that time
// of answering again, without waiting for the next cut. Both messages are idempotent there.
.wdb.i.idbResync:{[now]
    if[(not .wdb.i.idbStale) or (not .wdb.registered) or null .wdb.date; :()];
    if[(not null .wdb.i.idbTried) and now<.wdb.i.idbTried+1000000*.wdb.timeoutMs; :()];
    .wdb.i.idbTried:now;
    r:@[{.wdb.i.idbSend (`.idb.setDate; .wdb.date); .wdb.i.idbSend (`.idb.load; .wdb.date; .wdb.wmark .wdb.date); 1b}; (::); {[e] e}];
    if[r~1b; .wdb.i.idbStale:0b; .log.info["The IDB was told the day and what is committed again"]];
 };

// @desc Have the IDB load every committed int-partition of `date` that ends at or below `i`,
// and report the flush to the TP (which relays the shed) when the IDB confirms it — or, when
// the IDB cannot be reached, at once, and when it does not answer within .wdb.idbTimeoutMs,
// from the timer. Never blocks.
.wdb.i.loadThen:{[date;i]
    id:.wdb.i.idbSeq+:1;
    `.wdb.i.idbWait insert (id; date; i; .wdb.epoch; .wdb.i.now[]+1000000*.wdb.idbTimeoutMs);
    r:@[{.wdb.i.idbSend x; 1b}; (`.idb.loadAck; date; i; id); {[e] e}];
    if[not r~1b;
        .wdb.i.idbStale:1b; .wdb.i.idbTried:.wdb.i.now[];
        .log.warn["IDB load signal failed (it loads on start): ",r];
        .wdb.i.release id];
 };

// @desc Report every waiting flush up to and including `id`, oldest first. One that belongs to
// an earlier registration or to a day this WDB has left is dropped: the registration reported
// the watermark, and the TP ignores a flush of a closed day.
.wdb.i.release:{[id]
    m:.wdb.i.idbWait[`id]<=id;
    w:.wdb.i.idbWait where m;
    .wdb.i.idbWait:.wdb.i.idbWait where not m;
    {[x] if[.wdb.registered and (x[`epoch]=.wdb.epoch) and x[`date]=.wdb.date; .wdb.i.flushed[x`date; x`idx]]} each w;
 };

// @desc The IDB's confirmation of a load (async, from .idb.loadAck): `r` is what .idb.load
// returned there. A confirmation that is not waited for any more (its deadline passed) is ignored.
.wdb.idbAck:{[id;r]
    if[not id in .wdb.i.idbWait`id; :()];
    if[not r~`ok; .log.warn[("The IDB answered %s to a load: the flush is reported all the same, the idb tier is behind until its next load"; .Q.s1 r)]];
    .wdb.i.release id;
 };

// @desc From the timer: a load the IDB has not confirmed within .wdb.idbTimeoutMs is not waited
// for any longer. Every waiting flush is reported (they queue behind the same IDB) and the
// connection is dropped, so the next message opens a fresh one.
.wdb.i.idbExpire:{[now]
    if[0=count .wdb.i.idbWait; :()];
    if[now<min .wdb.i.idbWait`deadline; :()];
    .log.warn[("The IDB has not confirmed a load within %d ms (hung, or busy): reporting %d flush(es) to the TP without it. Rows the query RDBs shed now are on no tier until the IDB answers"; .wdb.idbTimeoutMs; count .wdb.i.idbWait)];
    .wdb.i.idbDrop[];
    .wdb.i.idbStale:1b; .wdb.i.idbTried:now;
    .wdb.i.release max .wdb.i.idbWait`id;
 };

// @desc End of day from the TP: `n` is the day's message count. Seal the day, move on to the
// next one (new-day messages queue behind the merge), merge.
//
// @param date    {date}      the day that closed
// @param n       {long}      its message count
.wdb.end:{[date;n]
    if[not date=.wdb.date;
        .log.warn[("Ignoring an end of day for %s: this WDB is on %s"; string date; string .wdb.date)];
        :()];
    .log.info[("End of day %s at message %d (watermark %d)"; string date; n; .wdb.W)];
    // the TP applies the busy silence limit from here: the seal is part of the merge
    was:.wdb.state; .wdb.i.setState `merging;
    .wdb.i.idbWait:0#.wdb.i.idbWait;                  / flushes of the closed day: the TP ignores them now
    .wdb.i.idbTell (`.idb.setDate; date+1);
    r:.[.wdb.commitPart; (date; .wdb.W; n|.wdb.W; 1b; .wdb.i.live[]); {[e] (`failed;e)}];
    .wdb.i.clearLive[];
    .wdb.date:date+1; .wdb.W:0; .wdb.m:0; .wdb.markSent:0Np;
    if[`failed~first r;
        .wdb.i.setState was;
        .wdb.eodFailed:date;
        .log.error[("The seal of %s failed (%s): the day stays unclosed and is %s"; string date; last r;
            $[.wdb.noPersist; "merged from what is staged (its tail is lost: no TP log)"; "rebuilt from its TP log on the next retry"])];
        .wdb.i.ack[date; 0b; "seal failed: ",last r];
        :()];
    .wdb.mergeDay[date; 1b; ""];
    .wdb.i.setState was;                              / the TP is back on the idle silence limit at once
    if[.wdb.registered and .wdb.state=`idle; .wdb.i.mark[]];
 };

// ── The merge ────────────────────────────────────────────────────────────
.wdb.i.loadSym:{[] `sym set get ` sv .wdb.hdb,`sym;};
.wdb.i.fmtRows:{[rows] "," sv {string[x],":",string y}'[key rows; value rows]};

// @desc Remove the HDB build a failed merge leaves behind (<HDB_DIR>/stage$/<op>, the parent of
// what .part.begin returned). A process that dies instead leaves it to the sweep.
.wdb.i.dropBuild:{[staged]
    s:"/" sv -1_"/" vs .wdb.i.s staged;
    if[(s like (.wdb.i.s .wdb.hdb),"/stage$/?*") and not any s in " \t'"; @[system; "rm -rf '",s,"'"; {[e]}]];
 };

// @desc Steps 4 to 9 of the end of day for date `d`; signals on any failure. Returns
// `complete`reason`rows`skipped`msgs.
.wdb.i.merge:{[d;complete;reason]
    .wdb.i.fence[];
    p:.wdb.parts d;
    if[not .wdb.i.contig p;
        if[not .wdb.noPersist;
            '"the int-partitions of ",string[d]," are not contiguous (",(" " sv string p`name),"): not merged. Another WDB wrote here, or a partition was removed; .wdb.resetDay[",string[d],"] rebuilds the day from its TP log"];
        complete:0b; if[0=count reason; reason:"gap"]];
    .wdb.i.loadSym[];
    dirs:{[d;p;t] ds:{[d;t;n] ` sv .wdb.i.stageOf[d],n,t}[d;t] each p`name; ds where .wdb.i.exists each ds}[d;p] each .wdb.tables;
    have:.wdb.tables where 0<count each dirs;
    rows:.wdb.tables!count[.wdb.tables]#0;
    res:`committed`skipped!(`symbol$();`symbol$());
    if[count have;
        staged:.part.begin[.wdb.hdb; d];
        n:.[{[staged;have;dirs] {[staged;t;ds]
                raw:raze {select from get ` sv x,`} each ds;
                if[count raw; (` sv staged,t,`) set @[`sym xasc raw; `sym; `p#]];
                .wdb.i.fault "midMerge:",string t;
                .part.touch staged;
                .wdb.i.beat[];
                count raw
             }[staged]'[have; dirs]}; (staged; have; dirs .wdb.tables?have);
            {[staged;e] .wdb.i.dropBuild staged; 'e}[staged]];
        rows[have]:n;
        res:.part.end[.wdb.hdb; d; staged; `complete`force!(complete;0b)]];
    msgs:$[any p`end; first exec hi from p where end; -1];
    info:`complete`reason`by`proc`epoch`msgs`rows`skipped!(complete; reason; `wdb; .ra.procName; .wdb.epoch; msgs; rows; res`skipped);
    .part.close[.wdb.hdb; d; info];
    .wdb.i.fault "afterClose";
    .wdb.reloadHdbs[];
    if[complete; .wdb.i.rmrf .wdb.i.stageOf d];
    `complete`reason`rows`skipped`msgs!(complete; reason; rows; res`skipped; msgs)
 };

// @desc Merge the int-partitions of `d` into the HDB date partition and close the day: each
// table razed in seq order, sorted `p#sym, built aside (.part.begin) and committed with the
// rest of the date (.part.end); then the closure record, the HDB reload, the staging removed
// (kept when complete=0, so .wdb.closeDay can run again) and the acknowledgement to the TP.
// A failure leaves the day unclosed (retried every .wdb.retrySec) and acks ok=0b.
//
// @param d         {date}
// @param complete  {boolean}  0b for a partial day
// @param reason    {string}   "" | missing-log | corrupt-log | gap | no-log
// @return          {symbol}   `closed | `incomplete | `failed
.wdb.mergeDay:{[d;complete;reason]
    was:.wdb.state; .wdb.i.setState `merging;         / no beat when .wdb.end has said so already
    r:.[.wdb.i.merge; (d;complete;reason); {[e] (`failed;e)}];
    .wdb.i.setState was;
    if[`failed~first r;
        .wdb.eodFailed:d;
        .log.error[("END OF DAY MERGE FAILED for %s, the day stays unclosed and is retried: %s"; string d; last r)];
        .wdb.i.ack[d; 0b; "merge failed: ",last r];
        :`failed];
    if[d~.wdb.eodFailed; .wdb.eodFailed:0Nd];
    .wdb.i.aheadDays:.wdb.i.aheadDays except d;
    info:"rows ",.wdb.i.fmtRows[r`rows],$[count r`skipped; "; skipped (rewritten by a delegate): ","," sv string r`skipped; ""];
    $[r`complete;
        .log.info[("EOD complete for %s | %s"; string d; info)];
        .log.error[("EOD for %s closed INCOMPLETE (complete=0 reason=%s) | %s | the staging is kept; .wdb.closeDay[%s] once the cause is fixed"; string d; r`reason; info; string d)]];
    .wdb.i.fault "beforeAck";
    .wdb.i.ack[d; r`complete; $[r`complete; info; "complete=0 reason=",(r`reason),"; ",info]];
    $[r`complete; `closed; `incomplete]
 };

// ── Replay of a TP log by message index ──────────────────────────────────
// The accumulator: one table per owned table under .wdb.acc, never the live tables.
.wdb.i.accInit:{[] {(` sv `.wdb.acc,x) set 0#0!value x} each .wdb.tables; .wdb.i.accRows:0;};
.wdb.i.accTake:{[] r:.wdb.tables!{value ` sv `.wdb.acc,x} each .wdb.tables; .wdb.i.accInit[]; r};
// @desc The counting upd installed while a log is replayed: every logged message counts,
// whatever its table; a message below `from` is not kept; rows arrive as the TP logged them (a
// list of column vectors, one row of atoms, or a table). When the rows kept reach
// WDB_REPLAY_CHUNK_ROWS the chunk is committed as a partition ending at the count reached.
.wdb.i.replayUpd:{[t;x]
    k:.wdb.i.rk; .wdb.i.rk+:1;
    if[0=k mod 100000; .wdb.i.beat[]];
    if[(k<.wdb.i.rfrom) or not t in .wdb.tables; :()];
    c:cols ` sv `.wdb.acc,t;
    d:@[{[c;x] $[98h=type x; x; 0>type first x; enlist c!x; flip c!x]}[c]; x;
        {[t;e] .log.warn[("Skipping a malformed [%s] record in the TP log: %s"; string t; e)]; ()}[t]];
    if[0=count d; :()];
    r:.[{[t;d] (` sv `.wdb.acc,t) insert d; 1b}; (t;d); {[t;e] .log.warn[("Skipping a [%s] record of the TP log that does not fit the schema: %s"; string t; e)]; 0b}[t]];
    if[not r; :()];
    .wdb.i.accRows+:count d;
    if[.wdb.i.accRows>=.wdb.chunkRows;
        .wdb.commitPart[.wdb.i.rdate; .wdb.i.rlo; k+1; 0b; .wdb.i.accTake[]];
        .wdb.i.rlo:k+1;
        .wdb.i.beat[]];
 };
// @desc Replay the first `n` messages of log `f` for date `d`, keeping those from index `from`
// on and committing a partition per chunk. Returns (lo; rows): the index the rows left in the
// accumulator start at, and those rows (table -> rows). Signals when the replay fails; chunks
// committed before the failure stay (they are complete partitions).
.wdb.i.replay:{[d;f;n;from]
    .wdb.i.accInit[];
    .wdb.i.rk:0; .wdb.i.rfrom:from; .wdb.i.rlo:from; .wdb.i.rdate:d;
    saved:upd;
    upd::.wdb.i.replayUpd;
    r:@[{-11!x; 1b}; (n;f); {[e] e}];
    upd::saved;
    rows:.wdb.i.accTake[];
    / the log's file name, not its path: the reason must survive q's cut of a signal at about 250 characters
    if[not r~1b; '"replay of the TP log ",(last "/" vs .wdb.i.s f)," failed: ",.part.i.osWhy r];
    (.wdb.i.rlo; rows)
 };

// ── Recovery of a day this process did not close ─────────────────────────
// @desc Close date `d` from disk: a sealed day is merged; an unsealed day with its TP log is
// replayed from the watermark, sealed and merged; an unsealed day whose log is missing is
// merged as it stands with complete=0 (reason missing-log, or no-log under -noPersist); a
// corrupt log gives its valid prefix and complete=0 reason=corrupt-log; staging beyond the log
// is refused (the day stays unclosed until .wdb.resetDay). The live tables are not touched.
//
// @return        {symbol}    `closed | `incomplete | `failed | `ahead
.wdb.recoverDay:{[d]
    if[.wdb.sealed d; .log.warn[("Recovering %s: sealed, merging its int-partitions"; string d)]; :.wdb.mergeDay[d;1b;""]];
    w:.wdb.wmark d;
    if[.wdb.noPersist;
        .log.error[("Recovering %s without a TP log (-noPersist): merging the %d message(s) staged; whatever arrived after them is lost"; string d; w)];
        :.wdb.mergeDay[d;0b;"no-log"]];
    f:.wdb.i.tplogOf d;
    if[null f;
        .log.error[("Recovering %s: its TP log is missing under [%s] (prefix TPLOG_NAME). Merging what is staged (up to message %d) as a PARTIAL day"; string d; .wdb.tplogDir; w)];
        :.wdb.mergeDay[d;0b;"missing-log"]];
    n:@[{-11!(-2;x)}; f; {[e] e}];
    if[10h=type n; .log.error[("Recovering %s: the TP log %s cannot be read: %s"; string d; .wdb.i.s f; n)]; :`failed];
    corrupt:0<=type n;
    if[corrupt; .log.error[("Recovering %s: the TP log %s is corrupt after %d message(s): replaying the valid prefix, the day closes complete=0"; string d; .wdb.i.s f; first n)]];
    n:first n;
    if[w>n;
        .wdb.i.aheadDays:distinct .wdb.i.aheadDays,d;
        .log.error[("Recovering %s: the staging holds messages up to %d but the TP log %s has %d: refused, the day stays unclosed. .wdb.resetDay[%s] moves the staging aside so the day is rebuilt from the log"; string d; w; .wdb.i.s f; n; string d)];
        :`ahead];
    .log.warn[("Recovering %s from its TP log %s: messages %d to %d"; string d; .wdb.i.s f; w; n-1)];
    r:.[{[d;f;n;w;final]
            x:.wdb.i.replay[d;f;n;w];
            .wdb.commitPart[d; x 0; n; final; x 1];
            1b}; (d;f;n;w;not corrupt); {[e] e}];
    if[not r~1b; .log.error[("Recovering %s failed, the day stays unclosed and is retried: %s"; string d; r)]; :`failed];
    $[corrupt; .wdb.mergeDay[d;0b;"corrupt-log"]; .wdb.mergeDay[d;1b;""]]
 };

// @desc Recover every unclosed day before `before`, oldest first. A day whose last attempt
// left it unclosed (`failed: a merge on a full disk, an unreadable log; `ahead: staging beyond
// its log) is attempted again only once .wdb.retrySec has passed since that attempt started:
// an attempt is a full replay of the day's log, and this runs on every connect, which the timer
// repeats every TP_RECONNECT_MS for as long as the registration that follows is refused
// ('wdb-ahead until the operator calls .wdb.resetDay) or fails. .wdb.resetDay and a successful
// .wdb.closeDay clear the day's gate; a restart starts with none. Returns the outcome of each
// day attempted.
.wdb.i.recoverAll:{[before]
    ds:.wdb.unclosed before;
    .wdb.i.tried:(key[.wdb.i.tried] inter ds)#.wdb.i.tried;         / a day that is closed by now is forgotten
    if[0=count ds; :`symbol$()];
    now:.wdb.i.now[];
    due:ds where {[now;d] $[d in key .wdb.i.tried; now>=.wdb.i.tried[d]+1000000000*.wdb.retrySec; 1b]}[now] each ds;
    if[0=count due; :`symbol$()];
    was:.wdb.state; .wdb.i.setState `recovering;
    r:{[now;d]
        .wdb.i.beat[];
        o:@[.wdb.recoverDay; d; {[d;e] .log.error[("Recovery of %s failed: %s"; string d; e)]; `failed}[d]];
        .wdb.i.tried:enlist[d] _ .wdb.i.tried;
        if[o in `failed`ahead;
            .wdb.i.tried[d]:now;
            .log.warn[("%s stays unclosed (%s): the next attempt is in %d s, or at once after .wdb.resetDay[%s] or with .wdb.closeDay[%s]"; string d; string o; .wdb.retrySec; string d; string d)]];
        o}[now] each due;
    .wdb.i.setState was;
    r
 };
// @desc A complete closed date that still has staging (the process died between the closure
// record and the cleanup): delete the staging; reload the HDBs once if any was found.
.wdb.i.dropClosedStaging:{[]
    ds:.wdb.i.stagedDates[];
    ds:ds where .part.complete[.wdb.hdb] each ds;
    if[0=count ds; :ds];
    .log.warn["Removing the staging of day(s) already closed complete: "," " sv string ds];
    {.wdb.i.rmrf .wdb.i.stageOf x} each ds;
    .wdb.reloadHdbs[];
    ds
 };

// @desc Operator: run the recovery again for a date that is unclosed, or closed complete=0
// (its TP log is back, or the cause of the failure is fixed).
.wdb.closeDay:{[d]
    if[(not null .wdb.date) and d>=.wdb.date; '"closeDay: ",string[d]," is not a past day (the current day is ",string[.wdb.date],")"];
    if[.part.complete[.wdb.hdb; d]; '"closeDay: ",string[d]," is already closed complete"];
    r:.wdb.recoverDay d;
    if[not r in `failed`ahead; .wdb.i.tried:enlist[d] _ .wdb.i.tried];
    r
 };

// @desc Operator, after 'wdb-ahead (or non-contiguous staging): move the staging of `d` to
// <IDB_DIR>/quarantine/<d>.<stamp>, so the next recovery (a past day) or the next connect (the
// current day: the TP connection is dropped and re-made) replays the date's log from 0.
// Returns the quarantine path, or ` when the date had no staging.
.wdb.resetDay:{[d]
    src:.wdb.i.stageOf d;
    dst:`;
    if[.wdb.i.exists src;
        q:` sv .wdb.idbRoot,`quarantine;
        .wdb.i.mkdir q;
        dst:` sv q,`$string[d],".",.wdb.i.stamp[];
        system "mv '",.wdb.i.s[src],"' '",.wdb.i.s[dst],"'";
        .log.warn[("Staging of %s moved to %s: the day is rebuilt from its TP log"; string d; .wdb.i.s dst)]];
    .wdb.i.aheadDays:.wdb.i.aheadDays except d;
    .wdb.i.tried:enlist[d] _ .wdb.i.tried;            / the next recovery of the day runs at once
    if[(null .wdb.date) or d>=.wdb.date; .wdb.i.aheadReg:0b];
    .wdb.i.idbTell (`.idb.reload; ::);
    if[d~.wdb.date; .wdb.i.drop[]];
    dst
 };

// ── The HDB reload list ──────────────────────────────────────────────────
// @desc Add an HDB to the reload list without a restart (scale.sh up). Strings or symbols.
// Returns `ok, or `exists when it is already listed.
.wdb.addHdb:{[host;port]
    s:{$[10h=abs type x; (),x; string x]};
    host:s host; port:s port;
    if[0=count host; host:"localhost"];
    if[any (.wdb.hdbs[`host]~\:host) and .wdb.hdbs[`port]~\:port; :`exists];
    `.wdb.hdbs insert (enlist host; enlist port);
    .log.info[("HDB [%s:%s] added to the reload list (%d in all)"; host; port; count .wdb.hdbs)];
    `ok
 };
// @desc Tell every HDB of the list to reload its root. A failure is a warning and a count:
// that HDB loads the date when it starts or at the next reload.
.wdb.reloadHdbs:{[]
    {[h;p] .[.wdb.i.hdbSync; (.tls.dial[h;p]; "system \"l .\"");
        {[h;p;e] .wdb.hdbReloadFailures+:1; .log.warn[("HDB reload failed for [%s:%s]: %s"; h; p; e)]}[h;p]]}'[.wdb.hdbs`host; .wdb.hdbs`port];
 };

// ── Connect, recover, register, replay ───────────────────────────────────
// @desc Forget the TP connection (closing it when still open) and whatever depended on it.
// Under -noPersist the rows in memory are committed first, labelled [W, W+m): there is no log
// to bring them back from.
.wdb.i.onDisconnect:{[]
    if[.wdb.noPersist and .wdb.registered and 0<.wdb.i.rowsInMemory[];
        r:.[.wdb.commitPart; (.wdb.date; .wdb.W; .wdb.W+1|.wdb.m; 0b; .wdb.i.live[]); {[e] (`failed;e)}];
        $[`failed~first r;
            .log.error["TP lost under -noPersist and the rows in memory could not be committed (lost): ",last r];
            .wdb.i.idbTell (`.idb.load; .wdb.date; .wdb.W+1|.wdb.m)]];
    .wdb.h:0Ni; .wdb.registered:0b; .wdb.held:0b; .wdb.markSent:0Np; .wdb.m:0;
    .wdb.i.idbWait:0#.wdb.i.idbWait;                  / the next registration reports the watermark
    if[not .wdb.state=`starting; .wdb.state:`idle];
 };
.wdb.i.drop:{[] if[not null .wdb.h; .wdb.i.tpClose .wdb.h]; .wdb.i.onDisconnect[];};

// @desc Who this is, for the claim: the TP hands out an epoch above `lastEpoch`
.wdb.i.who:{[] `procName`instance`host`pid`lastEpoch!(`$.ra.procName; .wdb.instance; .z.h; `long$.z.i; .wdb.epoch|.wdb.i.saverEpoch[])};

// @desc The registration spec: who this is, what is staged and unclosed (date -> W), and the
// complete closed dates of the last WDB_CLOSED_REPORT_DAYS (the TP relays the confirmation for
// each, which is how a day closed just before a crash still releases the holds). `deferShed`:
// the TP does not relay the shed for W itself; this process reports the flush once the IDB has
// loaded everything below W (.wdb.i.loadThen).
.wdb.i.spec:{[D]
    sd:.wdb.i.stagedDates[];
    sd:sd where not .part.closed[.wdb.hdb] each sd;
    cd:.part.closedDates .wdb.hdb;
    cd:cd where (cd>=D-.wdb.closedReportDays) and .part.complete[.wdb.hdb] each cd;
    .wdb.i.who[],`tables`staged`closed`deferShed!(.wdb.tables; (`date$sd)!`long$.wdb.wmark each sd; `date$cd; 1b)
 };

// @desc Start-up and every reconnect: disk sweep, connect, the CLAIM of the saver role, the
// fence, migration (first connect), recovery of every unclosed past day, registration, replay of
// the current day from the watermark, go live. Nothing is recovered, merged or committed before
// the tickerplant has accepted the claim. Returns `ok, or why not: `unreachable (no TP), `noext
// (the TP has no .u.wdb.claim / .u.wdb.reg), `refused ('saver: another WDB holds the role, or
// the saver on record is alive on this host), `ahead ('wdb-ahead) or `failed. Every outcome but
// `ok leaves the process unconnected; the timer tries again.
.wdb.connect:{[]
    .wdb.i.lastTry:.wdb.i.now[];
    .wdb.i.sweep[];
    h:@[.wdb.i.tpOpen; (::); {[e] .log.warn["Failed to connect to the TP: ",e]; 0Ni}];
    if[null h; :`unreachable];
    .wdb.h:h;
    r:@[.wdb.i.connected; (::); {[e] (`failed;e)}];
    if[`ok~r; :`ok];
    if[`failed~first r; .log.error["Connect to the TP failed: ",last r]; r:`failed];
    .wdb.i.drop[];
    r
 };
.wdb.i.connected:{[]
    if[not 1b~@[.wdb.i.tpSync; "@[{all `claim`reg in key .u.wdb}; ::; 0b]"; 0b];
        .log.error["The tickerplant has no .u.wdb.claim / .u.wdb.reg: it was started without intraday-writedown's tp-ext.q (or with an older one). Retrying"];
        :`noext];
    // 1. Exclusivity, before anything is recovered or merged. The record on disk first (a TP
    // that restarted has forgotten a saver that is still merging), then the claim: one holder
    // at a time, on whatever host.
    s:.wdb.i.readSaver[];
    if[.wdb.i.rival s;
        .log.warn[("The saver on record, %s (pid %s), is alive on this host: leaving the saver role and the recovery to it. Retrying"; s`instance; s`pid)];
        :`refused];
    r:@[{(`ok; .wdb.i.tpSync (`.u.wdb.claim; x))}; .wdb.i.who[]; {[e] (`err;e)}];
    if[`err~first r;
        e:last r;
        if[e like "saver*"; .log.warn["Claim refused, another WDB is the saver (nothing was recovered or merged here): ",e]; :`refused];
        'e];
    r:last r;
    .wdb.epoch:r`epoch; .wdb.held:1b;
    D:r`date;
    .wdb.i.writeSaver `claimed;
    // 2. Recovery: this process holds the role; it is not subscribed yet, so nothing queues behind it
    if[not .wdb.i.migrated;
        .part.migrate[.wdb.hdb; .wdb.idbRoot; D];
        .wdb.i.migrated:1b];
    .wdb.i.recoverAll D;
    .wdb.i.dropClosedStaging[];
    // 3. Registration (the subscription and the message index in one call)
    r:@[{(`ok; .wdb.i.tpSync (`.u.wdb.reg; x))}; .wdb.i.spec D; {[e] (`err;e)}];
    if[`err~first r;
        e:last r;
        if[e like "saver*"; .log.warn["Registration refused, another WDB is the saver: ",e]; :`refused];
        if[e like "wdb-ahead*";
            .wdb.i.aheadReg:1b;
            .log.error["Registration refused: ",e,". Nothing is flushed until the staging is behind the log again: .wdb.resetDay[<date>] moves it aside and the day is rebuilt from its TP log"];
            :`ahead];
        'e];
    r:last r;
    .wdb.i.aheadReg:0b;
    .wdb.epoch:r`epoch; .wdb.registered:1b;
    if[r[`date]>D; .wdb.i.recoverAll r`date; .wdb.i.dropClosedStaging[]];
    .wdb.i.writeSaver `registered;
    (.[;();:;].) each r`schemas;
    .wdb.i.clearLive[];
    .wdb.date:r`date; .wdb.W:.wdb.wmark .wdb.date; .wdb.m:0; .wdb.markSent:0Np;
    .wdb.i.idbWait:0#.wdb.i.idbWait;
    // The -noPersist warning also fires when nothing is staged yet (W=0): a publisher reached the
    // TP before this process registered. The launcher starts the WDB ahead of the feed for this
    // reason (scripts/hooks.sh, post_tp).
    $[(null r`L) or r`noPersist;
        [if[r[`i]>.wdb.W; .log.warn[("-noPersist: messages %d to %d of %s were published while no WDB was registered and are not saved: the day will close complete=0 reason=gap"; .wdb.W; r[`i]-1; string .wdb.date)]];
         .wdb.W:.wdb.W|r`i];
        [.wdb.i.setState `recovering;                  / the TP applies the busy silence limit from here
         x:.wdb.i.replay[.wdb.date; r`L; r`i; .wdb.W];
         .wdb.W:x 0;
         {[t;rows] if[count rows; t insert rows]}'[key x 1; value x 1];
         .log.info[("Replayed the TP log of %s from message %d to %d: %d row(s) in memory"; string .wdb.date; .wdb.W; r[`i]-1; .wdb.i.rowsInMemory[])]]];
    .wdb.i.setState `idle;                            / ... and the idle one again from here
    .wdb.i.idbTell (`.idb.setDate; .wdb.date);
    // Everything committed for the day — by an earlier process (a flush it did not report, a
    // partition it wrote when it lost the TP under -noPersist) and by the replay just above, a
    // partition per chunk — goes to the IDB and is then reported as flushed: the TP relays the
    // shed and the query RDBs drop those rows by the partitions' row counts (rdb-query.q), so
    // they are not served by both tiers until the next cut.
    if[0<w:.wdb.wmark .wdb.date; .wdb.i.loadThen[.wdb.date; w]];
    .wdb.i.lastRetry:.wdb.i.now[];
    .log.info[("Registered as the saver | epoch=%d date=%s watermark=%d"; .wdb.epoch; string .wdb.date; .wdb.W)];
    .wdb.i.mark[];
    `ok
 };

// @desc The first connect, with exponential backoff while the TP is unreachable; any other
// outcome is left to the timer
.wdb.connectWithRetry:{[maxRetries]
    i:0; r:`unreachable;
    while[(i<maxRetries) and r~`unreachable;
        r:.wdb.connect[];
        if[r~`unreachable;
            delay:(0.1 * 2 xexp i) + 0.1 * first 1?1f;
            .log.warn[("TP connect attempt %d/%d failed, retrying in %s ms"; i+1; maxRetries; string `long$1000*delay)];
            system "sleep ",string delay];
        i+:1];
    r
 };

// ── Timer ────────────────────────────────────────────────────────────────
// @desc Every tick: reconnect while there is no TP; otherwise, when idle, send the mark that
// is due (one outstanding at a time; re-sent after two intervals without a cut), beat when
// nothing was sent for a third of WDB_SAVER_TIMEOUT_MS, and every .wdb.retrySec retry the
// unclosed past days. First of all, a flush whose load the IDB has not confirmed in time is
// reported without it (.wdb.i.idbExpire); and an IDB that missed something is told again once
// per WDB_SAVER_TIMEOUT_MS (.wdb.i.idbResync).
.wdb.i.tick:{[]
    now:.wdb.i.now[];
    .wdb.i.idbExpire now;
    if[null .wdb.h;
        if[(null .wdb.i.lastTry) or now>=.wdb.i.lastTry+1000000*.wdb.reconnectMs; .wdb.connect[]];
        :()];
    if[not .wdb.registered and .wdb.state=`idle; :()];
    intv:.wdb.flushIntv*0D00:01;
    $[null .wdb.markSent;
        if[(null .wdb.lastMark) or now>=.wdb.lastMark+intv; .wdb.i.mark[]];
      now>=.wdb.markSent+2*intv;
        [.log.warn[("No cut from the TP for the mark sent at %s: sending it again"; string .wdb.markSent)]; .wdb.i.mark[]];
      ::];
    if[(null .wdb.i.lastSent) or now>=.wdb.i.lastSent+1000000*.wdb.timeoutMs div 3; .wdb.i.beat[]];
    .wdb.i.idbResync now;
    if[(null .wdb.i.lastRetry) or now>=.wdb.i.lastRetry+1000000000*.wdb.retrySec;
        .wdb.i.lastRetry:now;
        if[count .wdb.unclosed .wdb.date; .wdb.i.recoverAll .wdb.date; .wdb.i.dropClosedStaging[]];
        .wdb.i.lastRetry:.wdb.i.now[]];               / from the end of the attempt: the per-day gate in .wdb.i.recoverAll counts from its start
 };

// ── Status and metrics ───────────────────────────────────────────────────
// @desc What an operator asks first
.wdb.status:{[]
    d:$[null .wdb.date; .z.D; .wdb.date];
    `procName`instance`registered`held`epoch`state`date`watermark`rowsInMemory`markSent`lastFlush`noPersist`ahead`eodFailed`unclosed`hdbs!(
        .ra.procName; .wdb.instance; .wdb.registered; .wdb.held; .wdb.epoch; .wdb.state; .wdb.date; .wdb.W; .wdb.i.rowsInMemory[];
        .wdb.markSent; .wdb.lastFlush; .wdb.noPersist; .wdb.ahead[]; .wdb.eodFailed; @[.wdb.unclosed; d; `date$()]; .wdb.hdbs)
 };

.wdb.i.incompleteDays:{[] ds:@[.part.closedDates; .wdb.hdb; `date$()]; sum not .part.complete[.wdb.hdb] each ds};
.metrics.collectors[`wdb]:{[]
    d:$[null .wdb.date; .z.D; .wdb.date];
    raze (
        .metrics.g[`wdb_registered;        "1 while registered with the TP as the saver."; .wdb.registered];
        .metrics.g[`wdb_epoch;             "Saver epoch of the current registration."; .wdb.epoch];
        .metrics.g[`wdb_state;             "0 idle, 1 recovering, 2 merging, 3 starting."; `idle`recovering`merging`starting?.wdb.state];
        .metrics.g[`wdb_watermark_index;   "Index of the first message of the current day not yet flushed."; .wdb.W];
        .metrics.g[`wdb_int_partitions;    "Int-partitions staged for the current day."; count @[.wdb.parts; d; .wdb.i.noParts]];
        .metrics.g[`wdb_rows_in_memory;    "Rows held since the last flush."; .wdb.i.rowsInMemory[]];
        .metrics.g[`wdb_last_flush_age_seconds; "Seconds since the last int-partition was committed; null before the first."; $[null .wdb.lastFlush; 0n; (`long$.wdb.i.now[]-.wdb.lastFlush)%1e9]];
        .metrics.g[`wdb_enum_ms;           "Duration of the last int-partition build (enumeration and write), ms."; .wdb.enumMs];
        .metrics.g[`wdb_unclosed_days;     "Past days with staging or a TP log and no closure record."; count @[.wdb.unclosed; d; `date$()]];
        .metrics.g[`wdb_incomplete_days;   "Days closed complete=0."; @[.wdb.i.incompleteDays; (::); 0]];
        .metrics.g[`wdb_ahead;             "1 when the staging is beyond the TP log (needs .wdb.resetDay)."; .wdb.ahead[]];
        .metrics.g[`wdb_eod_failed;        "1 when the last end-of-day seal or merge failed and its day is still unclosed."; not null .wdb.eodFailed];
        .metrics.c[`wdb_hdb_reload_failures_total; "HDB reload signals that failed."; .wdb.hdbReloadFailures];
        .metrics.g[`wdb_flush_interval_minutes; "Configured -flushIntvMin."; .wdb.flushIntv]
    )
 };

// ── Bootstrap ────────────────────────────────────────────────────────────
.wdb.main:{[]
    {if[not x in key CLI_ARGS; .ra.fatal["wdb.q requires -",string x]]} each `tpPort`hdbDir`idbDir`idbPort;
    .main.loadDir["Schema"; $[`schemaDir in key CLI_ARGS; first CLI_ARGS`schemaDir; getenv`SCHEMA_DIR]];
    .catalog.checkSchemas[tables`.];
    .wdb.tables:.catalog.owned[`wdb] inter tables`.;
    if[0=count .wdb.tables;
        .ra.fatal["wdb.q owns no table: the catalog gives the role `wdb nothing (is intraday-writedown's catalog-ext.q loaded? a second claim on the persisted tables?)"]];
    {if[()~key x; .ra.fatal["wdb.q: directory not found: ",.wdb.i.s x]]} each (.wdb.hdb; .wdb.idbRoot);
    if[not ()~key ` sv .wdb.hdb,`par.txt; .ra.fatal["wdb.q does not support a segmented HDB root (par.txt found under ",.wdb.i.s[.wdb.hdb],")"]];
    if[any (.wdb.i.s each (.wdb.hdb; .wdb.idbRoot)) like\: "*[ \t']*"; .ra.fatal["wdb.q: -hdbDir and -idbDir must not hold whitespace or a quote"]];
    @[; `sym; `g#] each .wdb.tables;
    .part.setRole `wdb;
    .part.ensureSym .wdb.hdb;
    .wdb.epoch:.wdb.i.saverEpoch[];
    if[.wdb.noPersist; .log.warn["-noPersist: no TP log. The flush and the merge run; rows that arrive while this process is down are lost and cannot be rebuilt"]];
    .hooks.pc[`wdbTp]:{[h] if[h~.wdb.h; .log.warn["Lost connection to the TP"]; .wdb.i.onDisconnect[]]};
    .hooks.pc[`wdbIdb]:{[h] if[h~.wdb.idbH; .wdb.idbH:0Ni]};
    .timer.funcs[`wdb]:.wdb.i.tick;
    .timer.funcs[`gc]:{[] .Q.gc[]};
    .ra.extend[];
    r:.wdb.connectWithRetry 10;
    if[.wdb.state=`starting; .wdb.state:`idle];
    system "t 1000";
    .log.info[("WDB initialized on port [%s] | flush every [%d] min | staging=[%s] | HDB=[%s] | %d HDB(s) to reload | first connect: %s";
        `long$first system "p"; .wdb.flushIntv; .wdb.i.s .wdb.stage; .wdb.i.s .wdb.hdb; count .wdb.hdbs; string r)];
 };

// @desc Evaluate incoming async messages: the TP's upd, .wdb.cut and .wdb.end, and the IDB's
// .wdb.idbAck
.z.ps:{value x};

if[not .wdb.i.lib; .wdb.main[]];
