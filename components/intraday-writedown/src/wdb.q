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
// and under <HDB_DIR>:
//   lease$/wdb.<epoch>               the saver LEASE (core/utils/part.q, .part.lease.*): one file
//                                    per generation, the generation is the epoch of the claim
//
// One saver. Before it recovers or merges anything this process takes the saver role twice over:
//   - at the tickerplant (.u.wdb.claim, one synchronous call): a second WDB, on this host or
//     another, is refused there while the first is heard. The tickerplant holds this in memory
//     only: one that restarted has forgotten a saver that is still merging.
//   - on disk, with the lease under the HDB root, which every WDB that could write this HDB
//     shares whatever host it runs on: a new generation is created with link(2), so exactly one
//     WDB gets it, and the holder rewrites it (a `seq`, its state) from its heartbeat and from
//     its timer for as long as the process lives, with or without a tickerplant (a tickerplant
//     outage is not the holder's death: .wdb.i.leaseKeep). Another WDB's lease is taken over
//     only when its holder is known to be gone: it ran on this host and its process is dead; or
//     the tickerplant that accepts the claim handed that very generation to that very WDB and
//     has since lost or evicted it (.u.wdb.standing[]`issued: it did not restart; its epoch
//     alone says nothing, a claim it accepted that was not followed by the lease raises it
//     too); or the lease text did not change while this process watched it for the holder's
//     own limit (WDB_SAVER_TIMEOUT_MS when idle, WDB_SAVER_BUSY_TIMEOUT_MS while it merges or
//     recovers: the limits the tickerplant applies); or its holder released it when it stopped
//     (exit or SIGTERM; a SIGKILL releases nothing). Until then this process claims nothing
//     and touches nothing (.wdb.i.leaseDecide). .wdb.breakLease[] is the operator's override
//     for a holder known to be dead on another host — or alive there and cut off from the
//     tickerplant, which keeps its lease live for as long as it runs: such a holder is never
//     taken over by a timeout (a tickerplant outage or a partition is not its death); the
//     standby says so in its log, with the call, for as long as it waits. The override is
//     bound to the lease (generation, instance) and the .saver record it was called against:
//     if another WDB takes the role before this process gets as far as a claim, it lapses
//     and is never turned on that WDB (.wdb.i.forced).
//     "Its process is dead" needs positive evidence: the kernel says there is no such pid
//     (ESRCH), or ps shows that pid running something that is not a wdb.q. A pid that cannot be
//     examined (kill -0 refused: another user's process; ps absent or restricted: a minimal
//     image, hidepid) is NOT dead: its lease is watched like one on another host.
//     The same holds for the saver on record in .saver: one that cannot be examined is judged
//     by a lease only when the lease names that same instance. With no lease, or with the
//     lease of another instance (released, stale or dead: it says nothing about the saver on
//     record), nothing is claimed and .wdb.resetDay is refused until .wdb.breakLease[] — or
//     until that record has shown no lease of its own for WDB_SAVER_BUSY_TIMEOUT_MS, which a
//     live saver of this build cannot do (.wdb.i.rivalWatch): the refusal has an end without an
//     operator, and says when (wdb_refused_unknown is 1 meanwhile). ps on the host makes the
//     same-host failover immediate; without it it is this slow.
//     A lease that cannot be created for any reason other than "that generation exists" (no
//     hard links on the HDB's filesystem, a read-only mount, no permission) is not "another
//     WDB has it": the process refuses the saver role with an error (.wdb.leaseError; fatal at
//     start-up, .wdb.main) and claims nothing. There is no mode that saves without a lease.
// Only then does it write .saver, recover, and register (.u.wdb.reg, which subscribes it).
// The holder checks the lease before EVERY step that changes a live path — the rename that
// publishes an int-partition, each table placed in the HDB, the closure record, the removal of
// a day's staging (.wdb.i.guard, also core/utils/part.q's .part.guard) — and a WDB that finds a
// higher generation there exits at once, mid-merge included: the disk is then as a crash at
// that point leaves it, which the new holder's recovery handles. That is what fences a saver
// that hung, was evicted and resumes. What no file can close is the instant between a check and
// its rename, so a WDB that takes a lease from a holder that may be alive waits
// WDB_LEASE_SETTLE_MS before it touches anything. A process that holds neither commits and
// merges nothing (.wdb.i.fence).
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
//   WDB_SAVER_TIMEOUT_MS (30000)      the WDB beats the TP and rewrites its lease at a third of
//                                     it (the lease also while it has no TP); a sixth of it bounds the connect to the IDB and the wait
//                                     for its load confirmation; an idle holder's lease that does
//                                     not change for this long may be taken over
//   WDB_SAVER_BUSY_TIMEOUT_MS (1800000) the same limit for the lease of a holder that reports
//                                     merging or recovering (it rewrites it between tables and chunks);
//                                     also how long a saver on record that cannot be examined and
//                                     shows no lease of its own keeps this WDB from the role
//   WDB_LEASE_SETTLE_MS (2000)        wait after taking the lease from a holder that may be alive
//   WDB_REPLAY_CHUNK_ROWS (1000000)   rows in memory before a replay commits a partition
//   WDB_CLOSED_REPORT_DAYS (10)       days of closed dates a registration reports
//   PART_STAGE_MAX_AGE_HOURS (24)     age at which an abandoned build under wip/ is swept
//   TP_RECONNECT_MS (2000)            reconnect cadence while the TP is unreachable
//   WDB_FAULT (unset)                 a fault point at which the process exits, for the kill tests
//
// Operator entry points: .wdb.status[], .wdb.closeDay[d], .wdb.resetDay[d], .wdb.addHdb[host;port],
// .wdb.breakLease[], and .wdb.resetDayUnfenced[d] (the override of .wdb.resetDay's saver check).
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
// @desc The limit, in ms, for a holder that merges or recovers (the tickerplant's busy limit)
.wdb.busyTimeoutMs:1000|.wdb.i.envJ[`WDB_SAVER_BUSY_TIMEOUT_MS; 1800000];
// @desc Wait, in ms, after taking the lease from a holder that may still be alive
.wdb.leaseSettleMs:0|.wdb.i.envJ[`WDB_LEASE_SETTLE_MS; 2000];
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
.wdb.leaseGen:0N;                / the lease generation this process holds (the epoch of the claim that took it); null: none
.wdb.leaseWaiting:0b;            / 1b while another WDB's lease keeps this process from claiming
.wdb.i.leaseSeq:0;               / incremented at every rewrite of the lease
.wdb.i.leaseAt:0Np;              / when the lease was last written
.wdb.i.leaseState:`;             / the state it then carried
.wdb.i.leaseForce:0b;            / .wdb.breakLease[] was called and has not been used up or lapsed (.wdb.i.forced)
// @desc What .wdb.breakLease[] was called against: the lease then on disk (generation, instance;
// 0N and "" when there was none) and the instance then on record in .saver ("" when none). The
// override holds for exactly that and nothing else.
.wdb.i.forceFor:`gen`instance`saver!(0N; ""; "");
.wdb.leaseError:"";              / why no lease can be created under the HDB root ("" when one can): the saver role is refused while it lasts
.wdb.i.leaseErrSaid:0Np;         / when that was last logged
.wdb.i.obsAlive:0b;              / the lease being watched was REWRITTEN by its holder while this process watched: that WDB is alive
.wdb.i.rivalSaid:0Np;            / when "the saver on record cannot be examined" was last logged
// @desc The saver on record that cannot be examined and that no lease speaks for, as last seen:
// the record itself, and since when this process has found it so at every connect (its clock).
// (.wdb.i.rivalWatch)
.wdb.i.rivalObs:`key`since!((); 0Np);
.wdb.refusedUnknown:0b;          / 1b while the saver role is not claimed because the saver on record cannot be examined and no lease speaks for it
// @desc The lease of another WDB as last seen: its token (generation; instance; seq), since
// when that token has not changed (this process's clock), and when the wait was last logged
.wdb.i.obs:`token`since`said!((); 0Np; 0Np);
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
// @desc What the kernel says of `pid` on this host: `alive, `gone or `unknown. kill -0 fails for
// two different reasons and only one of them means the process is not there: ESRCH ("No such
// process") is `gone; EPERM ("Operation not permitted": the process exists and belongs to
// another user) is `alive. Anything else — the command could not be run, a message that is
// neither — is `unknown, which is never "dead". (LC_ALL=C: the wording is the C locale's; the
// command list is grouped because q captures the output of the last command of a list.)
.wdb.i.pidState:{[pid]
    if[(null pid) or pid<1; :`unknown];
    r:@[system; "(LC_ALL=C kill -0 ",string[pid]," 2>&1; echo \"rc=$?\")"; {[e] ()}];
    if[0=count r; :`unknown];
    if[(last r)~"rc=0"; :`alive];
    m:lower " " sv -1_r;
    $[m like "*no such process*"; `gone; m like "*not permitted*"; `alive; `unknown]
 };
// @desc The command line of `pid` on this host; "" when ps says nothing — the pid is gone, or ps
// is absent or may not look (a minimal image, hidepid): "" is "not known", never "not a wdb.q".
// (no "|| true" in the command: q's system captures nothing of a command list joined by ||, so the
// earlier ps|grep guard never saw a process; a pid that is gone makes ps fail, which is trapped.
// -ww: the whole command line whatever COLUMNS says)
.wdb.i.cmdOf:{[pid] r:@[system; "ps -ww -p ",string[pid]," -o command= 2>/dev/null"; {()}]; $[count r; trim first r; ""]};
// @desc What runs under `pid` on this host, as (kind; command line):
//   `gone     no such process (ESRCH)
//   `wdb      a wdb.q
//   `other    ps shows something that is not a wdb.q (the pid was reused)
//   `unknown  it cannot be told: kill -0 was refused or gave nothing usable and ps says nothing,
//             or the process exists (EPERM, or the signal was allowed) and ps says nothing
// `gone and `other are the only positive evidence that a WDB on record under that pid is dead.
.wdb.i.procOf:{[pid]
    if[`gone~.wdb.i.pidState pid; :(`gone; "")];
    cmd:.wdb.i.cmdOf pid;
    if[0=count cmd; :(`unknown; "")];
    ($[(" ",cmd," ") like "*wdb.q *"; `wdb; `other]; cmd)
 };
// @desc The port this process listens on
.wdb.i.myPort:{[] `long$system "p"};
// @desc The settle wait after a lease was taken from a holder that may be alive
.wdb.i.settle:{[ms] if[ms>0; system "sleep ",string ms%1000];};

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
    .wdb.i.guard[];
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
.wdb.i.rival:{[s] `yes~.wdb.i.rivalState s};
// @desc The same, with the third answer: `yes, `no, or `unknown when the record names another
// instance on this host under another port and its pid cannot be examined (.wdb.i.procOf).
// `unknown is not "no": .wdb.i.connected and .wdb.i.resetCheck leave it to the lease when the
// lease names that same instance, and refuse when there is none or it is another instance's.
.wdb.i.rivalState:{[s]
    if[not all `host`instance`pid in key s; :`no];
    if[(s`instance)~string .wdb.instance; :`no];
    if[not $[`hostTag in key s; (s`hostTag)~.part.hostTag[]; (s`host)~string .z.h]; :`no];
    pid:"J"$s`pid;
    if[(null pid) or pid=.z.i; :`no];
    port:$[`port in key s; "J"$s`port; 0N];
    if[(not null port) and port=.wdb.i.myPort[]; :`no];
    x:.wdb.i.procOf pid;
    if[(first x) in `gone`other; :`no];
    if[`unknown~first x; :`unknown];
    $[(null port) or port=0; `yes; (" ",last[x]," ") like "* -p ",string[port]," *"; `yes; `no]
 };

// ── The saver lease ──────────────────────────────────────────────────────
// See the header ("One saver") and core/utils/part.q ("The writer lease").
.wdb.i.leaseTtl:{[st] $[st in `recovering`merging; .wdb.busyTimeoutMs; .wdb.timeoutMs]};
.wdb.i.leaseInfo:{[]
    `instance`procName`host`hostTag`pid`port`epoch`state`ttlMs`seq`at!(.wdb.instance; .ra.procName; .z.h; .part.hostTag[]; .z.i; .wdb.i.myPort[];
        .wdb.leaseGen; .wdb.state; .wdb.i.leaseTtl .wdb.state; .wdb.i.leaseSeq; .wdb.i.now[])
 };
// @desc The current lease: symbol!string plus `gen (long); ()!() when there is none
.wdb.i.leaseRead:{[] .part.lease.read[.wdb.hdb; `wdb]};
// @desc The highest lease generation on disk, 0 when there is none
.wdb.i.leaseTop:{[] 0|max 0,.part.lease.gens[.wdb.hdb; `wdb]};

// @desc This process found a higher lease generation than its own: another WDB is the saver.
// It stops here, whatever it was doing.
.wdb.i.leaseLost:{[L]
    .ra.fatal["This WDB (",string[.wdb.instance],", lease generation ",string[.wdb.leaseGen],") was replaced as the saver by ",
        $[`instance in key L; L`instance; "another WDB"]," (lease generation ",$[`gen in key L; string L`gen; "?"],"): stopping before it writes"];
 };

// @desc The check before every step that changes a live path: this process holds the lease and
// no higher generation exists. A higher one is fatal (.wdb.i.leaseLost); a lease file that was
// removed by hand is taken again at the same generation (and when the filesystem refuses that,
// for a reason other than "another WDB has it", the check signals: the step is not taken). Also .part.guard (set below), so
// core/utils/part.q asks it before each table it places and before the closure record.
.wdb.i.guard:{[]
    if[null .wdb.leaseGen;
        '"saver: this WDB (",string[.wdb.instance],") holds no saver lease: nothing is written"];
    h:.part.lease.held[.wdb.hdb; `wdb; .wdb.leaseGen];
    if[h~`held; :()];
    if[h~`lost; .wdb.i.leaseLost .wdb.i.leaseRead[]];
    .log.warn["The saver lease of generation ",string[.wdb.leaseGen]," is gone from ",.wdb.i.s[.wdb.hdb],"/lease$: taking it again"];
    r:@[{.part.lease.take[.wdb.hdb; `wdb; .wdb.leaseGen; .wdb.i.leaseInfo[]]}; (::); {[e] "lease: ",e}];
    if[r~1b; :()];
    if[r~0b; .wdb.i.leaseLost .wdb.i.leaseRead[]];    / that generation, or a higher one, is another WDB's
    // the file could not be made, and not because another WDB has it: the step is not taken
    // (the reason in full in the log: a signal is cut at about 250 characters)
    .log.error[("The saver lease of generation %d is gone and cannot be written again: %s. Nothing is written until it can"; .wdb.leaseGen; r except "%")];
    '"saver: the saver lease of generation ",string[.wdb.leaseGen]," is gone and cannot be written again, nothing is written: ",r
 };
.part.guard:{[] .wdb.i.guard[]};

// @desc Rewrite the lease (a new seq, the state, the limit that goes with the state) so that a
// WDB watching it sees a live holder. Called with every beat, at every change of state and from
// the timer; at most once a second unless the state changed or `force`. The check comes first:
// a holder that was replaced stops here too.
.wdb.i.leaseBeat:{[force]
    if[null .wdb.leaseGen; :()];
    now:.wdb.i.now[];
    if[(not force) and (.wdb.state~.wdb.i.leaseState) and (not null .wdb.i.leaseAt) and now<.wdb.i.leaseAt+1000000*1000&.wdb.timeoutMs div 6; :()];
    .wdb.i.guard[];
    .wdb.i.leaseSeq+:1; .wdb.i.leaseAt:now; .wdb.i.leaseState:.wdb.state;
    @[{.part.lease.refresh[.wdb.hdb; `wdb; .wdb.leaseGen; .wdb.i.leaseInfo[]]}; (::); {[e] .log.warn["The saver lease could not be rewritten: ",e]}];
 };

// @desc From the timer, connected or not: the lease is rewritten at a third of
// WDB_SAVER_TIMEOUT_MS for as long as this process lives and holds it. A holder that has lost
// the tickerplant is not dead: were its lease left alone, a WDB on another host that a
// restarted tickerplant cannot vouch to would find it unchanged for the idle limit and take it,
// and a tickerplant outage would become a failover on shared storage.
// With the role (.wdb.held) this is the beat's check: a higher generation is fatal. Without it
// (no tickerplant, nothing in flight: the timer runs between two pieces of work) a higher
// generation means another WDB was let in meanwhile — by the tickerplant, which had lost this
// one, or by the operator: this process gives the lease up and stays, a standby that claims
// again when it may. Nothing it could write passes .wdb.i.guard without a lease.
.wdb.i.leaseKeep:{[now]
    if[null .wdb.leaseGen; :()];
    if[(not null .wdb.i.leaseAt) and now<.wdb.i.leaseAt+1000000*.wdb.timeoutMs div 3; :()];
    if[.wdb.held; :.wdb.i.leaseBeat 1b];
    h:@[{.part.lease.held[.wdb.hdb; `wdb; .wdb.leaseGen]}; (::); {[e] `unknown}];
    if[h~`lost;
        L:@[.wdb.i.leaseRead; (::); {[e] ()!()}];
        .log.warn[("While this WDB (%s, lease generation %d) had no tickerplant the saver lease was taken by %s (generation %s): giving it up. Nothing is written here until a claim is accepted again";
            string .wdb.instance; .wdb.leaseGen; $[`instance in key L; L`instance; "another WDB"]; $[`gen in key L; string L`gen; "?"])];
        .wdb.leaseGen:0N;
        :()];
    .wdb.i.leaseAt:now;
    if[not h~`held; :()];                             / removed by hand, or unreadable now: the next claim takes a new generation
    .wdb.i.leaseSeq+:1; .wdb.i.leaseState:.wdb.state;
    @[{.part.lease.refresh[.wdb.hdb; `wdb; .wdb.leaseGen; .wdb.i.leaseInfo[]]}; (::); {[e] .log.warn["The saver lease could not be rewritten: ",e]}];
 };

// @desc Take lease generation `gen` (link(2)). 1b when this process created it; 0b when another
// WDB has that generation, or a higher one exists; a STRING when the file could not be created
// for any other reason (core/utils/part.q, .part.lease.take: no hard links, read-only, no
// permission) — that is not a rival, and the caller must not go on without a lease
// (.wdb.i.leaseFail).
.wdb.i.leaseTake:{[gen]
    old:.wdb.leaseGen;
    .wdb.leaseGen:gen; .wdb.i.leaseSeq:0;
    r:@[{.part.lease.take[.wdb.hdb; `wdb; x; .wdb.i.leaseInfo[]]}; gen; {[e] "lease: ",e}];
    if[not r~1b; .wdb.leaseGen:old; :r];
    .wdb.i.leaseAt:.wdb.i.now[]; .wdb.i.leaseState:.wdb.state;
    .wdb.leaseError:"";
    1b
 };
// @desc "" when a lease can be created under the HDB root, otherwise why not (.part.lease.probe:
// a temp file and a hard link in <HDB_DIR>/lease$, removed again). Asked before every claim, so
// that a root that cannot carry a lease costs no epoch at the tickerplant.
.wdb.i.leaseCan:{[] @[{.part.lease.probe[.wdb.hdb; `wdb]}; (::); {[e] "lease: ",e}]};
// @desc No lease can be created (`e` says why, never "another WDB has it"): this process does
// not take the saver role, and says so — an error at once and then once a minute, the reason
// in .wdb.leaseError (.wdb.status[]`leaseError, metric wdb_lease_error). There is no fallback
// that saves without a lease. Returns `nolease, the outcome of the connect.
.wdb.i.leaseFail:{[e]
    e:e except "%";
    now:.wdb.i.now[];
    // the first time, then once a minute (by the clock alone: the text carries a temp file's name and differs at every attempt)
    if[(null .wdb.i.leaseErrSaid) or now>=.wdb.i.leaseErrSaid+0D00:01;
        .wdb.i.leaseErrSaid:now;
        .log.error[("The saver lease cannot be created under %s: %s. This is NOT another WDB holding it. This WDB does not take the saver role and nothing is flushed, merged or recovered here while this lasts%s. Trying again every %d ms; .wdb.status[] shows it as leaseError";
            .wdb.i.s .wdb.hdb; e;
            $[.wdb.noPersist; "; under -noPersist the rows published meanwhile are LOST"; "; the rows stay in the TP log and are replayed once a lease can be taken"];
            .wdb.reconnectMs)]];
    .wdb.leaseError:e;
    `nolease
 };

// @desc On a clean exit (exit, SIGTERM; not SIGKILL) say so in the lease: state=released. A WDB
// that finds a released lease takes it at once, on whatever host: its holder wrote that while
// stopping and writes nothing after it. Installed over .z.exit by .wdb.main.
.wdb.i.leaseRelease:{[]
    if[null .wdb.leaseGen; :()];
    if[not `held~.part.lease.held[.wdb.hdb; `wdb; .wdb.leaseGen]; :()];
    .part.lease.refresh[.wdb.hdb; `wdb; .wdb.leaseGen; @[.wdb.i.leaseInfo[]; `state`ttlMs`seq; :; (`released; 0; 1+.wdb.i.leaseSeq)]];
 };

// @desc The holder on record in lease `L`, as far as this process can see it:
//   `remote   it ran on another host or in another pid namespace (or the record carries no
//             usable pid): never judged by its pid
//   `dead     it ran here and is positively gone: its pid is this process's (a reused pid), it
//             listened on the port this process holds, the kernel has no such pid (ESRCH), or
//             ps shows that pid running something that is not a wdb.q
//   `alive    it ran here and a wdb.q runs under its pid
//   `unknown  it ran here and its pid cannot be examined (.wdb.i.procOf: kill -0 refused for
//             another user's process and ps silent, ps absent or restricted). NOT dead: the
//             lease is watched like a remote one.
.wdb.i.leaseHolder:{[L]
    if[not all `hostTag`pid in key L; :`remote];
    if[not (L`hostTag)~.part.hostTag[]; :`remote];
    pid:"J"$L`pid;
    if[null pid; :`remote];
    if[pid=.z.i; :`dead];
    if[`port in key L; if[.wdb.i.myPort[]="J"$L`port; :`dead]];
    k:first .wdb.i.procOf pid;
    $[k in `gone`other; `dead; k~`wdb; `alive; `unknown]
 };
// @desc Did the holder on record in lease `L` run on this host, in this pid namespace, and is
// it positively gone (.wdb.i.leaseHolder)? "Could not be examined" is not gone.
.wdb.i.leaseDead:{[L] `dead~.wdb.i.leaseHolder L};

// @desc Did the tickerplant that answered `st` (.u.wdb.standing[]) hand lease `L` out itself:
// that generation, to that instance? Its epoch being at or above the generation does not say
// so: an epoch is one above the claimer's `lastEpoch`, which is at or above every lease on
// disk, so a claim it accepted from a WDB that then did NOT take the lease (the holder turned
// out to be alive, or another WDB linked the generation first) leaves its epoch above a lease
// it never handed out. A tickerplant that does not say what it issued (an older tp-ext.q)
// vouches for nothing.
.wdb.i.vouches:{[st;L]
    if[not `issued in key st; :0b];
    iss:st`issued;
    if[(not 99h=type iss) or 0=count iss; :0b];
    if[not (L`gen) in key iss; :0b];
    (L`instance)~string iss L`gen
 };

// @desc What an operator's override is bound to: lease `L` (.wdb.i.leaseRead[]) and the saver
// record `s` (.wdb.i.readSaver[]) as they are now
.wdb.i.forceKey:{[L;s] `gen`instance`saver!($[count L; L`gen; 0N]; $[count L; L`instance; ""]; $[`instance in key s; s`instance; ""])};
// @desc Is the operator's override (.wdb.breakLease[]) in force against lease `L` and saver
// record `s`? Only against what was on disk when it was called: that generation of that
// instance, that saver on record. The operator declared THAT holder dead (or to be overridden),
// not whichever WDB holds the lease when this process next gets as far as a claim. When the
// lease or the record has changed since — another WDB took the role meanwhile, or the holder
// came back under a new generation — the override has lapsed: it is dropped here, with a
// warning, and the ordinary rules decide. It does not expire by time: a lease that is still the
// one the operator named is still the one the statement was about.
.wdb.i.forced:{[L;s]
    if[not .wdb.i.leaseForce; :0b];
    k:.wdb.i.forceKey[L; s];
    if[k~.wdb.i.forceFor; :1b];
    .wdb.i.leaseForce:0b;
    d:{[k] $[null k`gen; "no lease"; "the lease of ",(k`instance)," (generation ",string[k`gen],")"],", saver on record ",$[count k`saver; k`saver; "none"]};
    .log.warn[("Operator override lapsed: .wdb.breakLease[] was called against %s, and what is on disk now is %s. Another WDB took the saver role or wrote its record since, and the override was not about that one: it is dropped and nothing is taken by it. If the WDB there now must be overridden too, call .wdb.breakLease[] again on this process (port %d)";
        d .wdb.i.forceFor; d k; .wdb.i.myPort[])];
    0b
 };
// @desc Does lease `L` name the saver on record `s` (the same instance)? Then what is known of
// that saver is what the lease says of it, and the lease rules judge it.
.wdb.i.leaseNames:{[L;s] $[(0=count L) or not `instance in key s; 0b; (L`instance)~s`instance]};

// @desc The saver on record `s` ran on this host, its pid cannot be examined, and lease `L`
// (.wdb.i.leaseRead[]) does not name it. May this process go on to the lease rules and the
// claim (1b), or is nothing claimed yet (0b)?
// A saver of this build that is alive ALWAYS shows a lease that names it: it takes the lease
// before it writes .saver, rewrites it for as long as it lives, and takes it again at its next
// check when the file was removed by hand (.wdb.i.guard), which is at most one step of a merge
// away: the busy limit, WDB_SAVER_BUSY_TIMEOUT_MS, is the bound of such a step. A lease of
// another instance above its generation stops it at that same check. So a record that this
// process has found unchanged, unexaminable and without a lease of its own at every connect for
// the busy limit is not a live saver's: it is the record of a WDB that died between the lease
// and .saver, or of a build that kept no lease, under a pid that something else now has. The
// watch then runs out and the lease rules decide (.wdb.i.leaseDecide), with the settle wait
// after the claim. Before that nothing is claimed; the refusal used to have no end but
// .wdb.breakLease[], and a host where ps cannot look had no saver until someone noticed.
// Said at once (a warning), then once a minute as an ERROR with how long there has been no
// saver and when the watch runs out; .wdb.refusedUnknown, .wdb.status[]`refusedUnknown and the
// metric wdb_refused_unknown are 1 while it lasts. The watch is this process's own: a restart
// starts it again.
.wdb.i.rivalWatch:{[s;L]
    now:.wdb.i.now[];
    if[not s~.wdb.i.rivalObs`key; .wdb.i.rivalObs:`key`since!(s; now); .wdb.i.rivalSaid:0Np];
    since:.wdb.i.rivalObs`since;
    lim:.wdb.busyTimeoutMs;
    say:(null .wdb.i.rivalSaid) or now>=.wdb.i.rivalSaid+0D00:01;
    if[say; .wdb.i.rivalSaid:now];
    waited:(`long$now-since) div 1000000000;
    if[now>=since+1000000*lim;
        .wdb.refusedUnknown:0b;
        if[say;
            .log.warn[("The saver on record, %s (pid %s), could not be examined and has shown no saver lease of its own for %d s (the busy limit, WDB_SAVER_BUSY_TIMEOUT_MS, is %d ms): a live WDB holds one for as long as it runs, so that record is not a live saver's. It no longer keeps this WDB from the saver role: the lease rules decide";
                s`instance; s`pid; waited; lim)]];
        :1b];
    .wdb.refusedUnknown:1b;
    if[say;
        m:("The saver on record, %s (pid %s), ran on this host and its process cannot be examined from here (kill -0 is refused for another user's process, or ps is absent or restricted), and %s: it is NOT taken for dead and nothing is claimed. If that WDB is known to be dead, call .wdb.breakLease[] on this process (port %d). Retrying. There has been NO SAVER here for %d s; without the operator this WDB takes the role in %d s, when that record has shown no lease of its own for the busy limit (%d ms). ps on this host makes this immediate";
            s`instance; s`pid;
            $[count L; "the saver lease on disk (generation ",string[L`gen],$[`state in key L; ", state ",L`state; ""],") is ",(L`instance),"'s, not its own, and says nothing about it"; "there is no saver lease to judge it by"];
            .wdb.i.myPort[]; waited; 0|((`long$(since+1000000*lim)-now) div 1000000000); lim);
        // a warning the first time; an error from then on: this is a stack with no saver
        $[waited>0; .log.error m; .log.warn m]];
    0b
 };

// @desc May this process take the saver lease now? `st` is what the tickerplant says of itself
// (.u.wdb.standing[]: its epoch, and the epochs it issued with the instance each went to), read
// before the claim. Returns (verdict; the lease read):
//   `free     there is no lease, or its holder released it when it stopped (state=released)
//   `mine     this process holds it (a reconnect)
//   `dead     its holder ran on this host and is positively gone (.wdb.i.leaseHolder: no such
//             pid, or the pid runs something that is not a wdb.q). A holder here whose pid
//             cannot be examined is not `dead: it falls through to the rules below
//   `forced   the operator said so of THIS lease (.wdb.breakLease[], called while this very
//             generation of this very instance was on disk: .wdb.i.forced). An override given
//             against an earlier lease does not count: it lapses
//   `vouched  the tickerplant handed that generation to that holder itself (.wdb.i.vouches: it
//             has not restarted since) — its own rule decides, and it refuses the claim while
//             that holder is heard
//   `stale    the lease text did not change while this process watched it for the holder's
//             limit (the `ttlMs` it wrote: the busy limit while it merges or recovers)
//   `wait     none of these: the holder may be alive (a tickerplant that restarted cannot say).
//             Nothing is claimed and nothing is touched; the watch goes on at the next connect.
//             A holder that IS alive — it rewrites its lease while this process watches — and
//             is not heard by this tickerplant stays here for as long as it runs: there is no
//             timeout for it, only .wdb.breakLease[], and the log says so with the call.
.wdb.i.leaseDecide:{[st]
    tpEpoch:st`epoch;
    L:.wdb.i.leaseRead[];
    if[0=count L; :(`free; L)];
    if[(L`instance)~string .wdb.instance; :(`mine; L)];
    if[$[`state in key L; (L`state)~"released"; 0b]; :(`free; L)];
    hk:.wdb.i.leaseHolder L;
    if[hk~`dead; :(`dead; L)];
    if[.wdb.i.leaseForce; if[.wdb.i.forced[L; .wdb.i.readSaver[]]; :(`forced; L)]];
    if[.wdb.i.vouches[st; L]; :(`vouched; L)];
    tok:(L`gen; L`instance; $[`seq in key L; L`seq; ""]);
    now:.wdb.i.now[];
    hst:$[`state in key L; `$L`state; `idle];
    ttl:{[st;v] $[null v; .wdb.i.leaseTtl st; v]}[hst] $[`ttlMs in key L; "J"$L`ttlMs; 0N];
    if[not tok~.wdb.i.obs`token;
        fresh:not (2#tok)~2#.wdb.i.obs`token;
        // the same generation of the same WDB with another seq: it rewrote its lease while this
        // process watched. That WDB is alive, and silent only towards this tickerplant.
        seen:(not fresh) and not .wdb.i.obsAlive;
        .wdb.i.obsAlive:not fresh;
        .wdb.i.obs[`token`since]:(tok; now);
        if[fresh or seen or (null .wdb.i.obs`said) or now>=.wdb.i.obs[`said]+0D00:01;
            .wdb.i.obs[`said]:now;
            why:$[tpEpoch<L`gen; "it restarted"; "it did not hand that generation to that WDB"];
            $[.wdb.i.obsAlive;
                .log.warn[("The saver lease (generation %d) is held by %s on %s and that WDB is ALIVE: it rewrote its lease while this WDB watched (seq %s). The tickerplant cannot vouch for it (its epoch is %d: %s), so that WDB is cut off from this tickerplant or attached to another. It keeps the lease for as long as it runs and this WDB claims nothing: no timeout takes a live holder's lease. To hand the saver role over, stop that WDB (a clean stop releases the lease). To override it while it runs, call .wdb.breakLease[] on THIS process (port %d): q) h:hopen %d; h\".wdb.breakLease[]\"";
                    L`gen; L`instance; $[`host in key L; L`host; "?"]; $[`seq in key L; L`seq; "?"]; tpEpoch; why; .wdb.i.myPort[]; .wdb.i.myPort[])];
                .log.warn[("The saver lease (generation %d) is held by %s on %s (state %s) and the tickerplant cannot vouch for it (its epoch is %d: %s): claiming nothing. The lease is taken over when it has not changed for %d ms, or at once with .wdb.breakLease[] if that WDB is known to be dead";
                    L`gen; L`instance; $[`host in key L; L`host; "?"]; string hst; tpEpoch; why; ttl)]];
            if[hk~`unknown;
                .log.warn[("The holder of that lease ran on this host as pid %s and its process cannot be examined from here (kill -0 is refused for another user's process, or ps is absent or restricted): it is NOT taken for dead. Its lease is watched like one held on another host; if that WDB is known to be dead, .wdb.breakLease[] on this process (port %d) takes the lease at once";
                    L`pid; .wdb.i.myPort[])]]];
        :(`wait; L)];
    if[now>=.wdb.i.obs[`since]+1000000*ttl; :(`stale; L)];
    (`wait; L)
 };

// @desc Operator: take the saver lease that is on disk NOW at the next connect without watching
// it, whoever holds it. For a holder known to be dead where this process cannot see that for itself (another
// host, another container, a pid it may not examine) after the tickerplant restarted; and for a
// holder that is ALIVE but cut off from this tickerplant, which keeps its lease for as long as
// it runs and is never taken over by a timeout. The takeover still waits WDB_LEASE_SETTLE_MS;
// a live holder finds the higher generation at its next check and stops writing (it exits if it
// holds the role at a tickerplant, and stands down if it has none). The call does not by
// itself let .wdb.resetDay through on this process: that holder may still be writing its
// staging until the takeover, so the reset is let through by the lease once this process holds
// it (.wdb.i.resetCheck). A WDB whose registration would be refused 'wdb-ahead takes the lease
// over at its next connect all the same while the override is in force.
// The override is bound to what it was called against (.wdb.i.forceFor: that generation of that
// instance, and the saver then on record in .saver) and to nothing else. This process may not
// get as far as a claim for a while (no tickerplant, 'wdb-ahead, no lease can be created); if
// another WDB takes the saver role meanwhile, the override is not turned on that WDB: it lapses
// (.wdb.i.forced), with a warning, at the next connect or .wdb.resetDay. It is used up by the
// takeover. Call it again to override the new holder. A saver on record that is positively
// alive on this host (a wdb.q under its pid, on its port) is not overridden: stop that process.
// Returns the instance on record ("" when there is no lease).
.wdb.breakLease:{[]
    L:.wdb.i.leaseRead[];
    .wdb.i.forceFor:.wdb.i.forceKey[L; .wdb.i.readSaver[]];
    .wdb.i.leaseForce:1b;
    .log.warn["Operator: the saver lease ",$[count L; "of ",(L`instance)," (generation ",string[L`gen],")"; "(none on record)"]," is taken at the next connect without waiting",
        $[.wdb.i.obsAlive; ". That WDB was seen rewriting its lease: it is alive, and stops writing at its next check once the higher generation is there"; ""],
        ". The override is for that lease",$[count .wdb.i.forceFor`saver; " and the saver on record (",(.wdb.i.forceFor`saver),")"; ""]," only: if another WDB takes the role first it lapses"];
    $[count L; L`instance; ""]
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
    .wdb.i.guard[];                                   / the build may have taken long: still the saver?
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
.wdb.i.beat:{[] .wdb.i.leaseBeat 0b; if[.wdb.held; .wdb.i.tpSend (`.u.wdb.beat; .wdb.epoch; .wdb.state; .wdb.date)];};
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
    .wdb.i.leaseBeat 0b;                              / the lease carries the state: its limit changes with it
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
    if[complete; .wdb.i.guard[]; .wdb.i.rmrf .wdb.i.stageOf d];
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

// @desc The unclosed days before `before` whose recovery may run now: never attempted, or last
// attempted .wdb.retrySec ago or longer. A day that is closed by now is forgotten.
.wdb.i.dueDays:{[before]
    ds:.wdb.unclosed before;
    .wdb.i.tried:(key[.wdb.i.tried] inter ds)#.wdb.i.tried;
    if[0=count ds; :ds];
    now:.wdb.i.now[];
    ds where {[now;d] $[d in key .wdb.i.tried; now>=.wdb.i.tried[d]+1000000000*.wdb.retrySec; 1b]}[now] each ds
 };

// @desc Would the tickerplant refuse this process's registration with 'wdb-ahead? `st` is what
// it says of itself before the claim (.u.wdb.standing[]: `epoch`date`idx`logging`held).
// The rule is tp-ext.q's (.u.wdb.reg, step 2): with a log, an unclosed staged date after the
// TP's, or the TP date's watermark beyond its index. Returns the refusal text, "" when it would
// not. The TP's index only grows, so a "would be refused" that the next message cures is
// found cured at the next attempt.
.wdb.i.aheadOf:{[st]
    if[not 1b~st`logging; :""];
    sd:.wdb.i.stagedDates[];
    sd:sd where not .part.closed[.wdb.hdb] each sd;
    f:{[st;d;w] "wdb-ahead: staged index ",string[w]," of ",string[d]," is beyond the tickerplant's ",string[st`idx]," (date ",string[st`date],")"}[st];
    if[count a:sd where sd>st`date; :f[first a; .wdb.wmark first a]];
    if[(st`date) in sd; if[(w:.wdb.wmark st`date)>st`idx; :f[st`date; w]]];
    ""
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
    now:.wdb.i.now[];
    due:.wdb.i.dueDays before;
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
    {.wdb.i.guard[]; .wdb.i.rmrf .wdb.i.stageOf x} each ds;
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

// @desc May this process move a day's staging aside (.wdb.resetDay)? The staging is the
// saver's, and on shared storage the saver may be another WDB: moving it under a live saver
// breaks "the lease is checked before every removal of staging". Signals unless
//   - this process holds the lease (.wdb.i.guard: a higher generation on disk is fatal, as at
//     every other check); or
//   - it holds none and nobody else can be the saver: there is no lease on disk, or the one
//     there was released, is this process's own, or its holder ran on this host and is
//     positively gone (.wdb.i.leaseHolder), and the saver on record in .saver is not alive on
//     this host. A saver on record here that cannot be examined is not known to be dead: a
//     lease that names that same instance speaks for it (so its release, or its being held,
//     decides); no lease, or a lease of ANOTHER instance — released, stale, dead — says
//     nothing about it, and the reset is refused. That is the WDB whose registration is
//     refused 'wdb-ahead before it claims anything — the case .wdb.resetDay exists for.
// The operator's override (.wdb.breakLease[]) does NOT let the reset through by itself. It is
// documented for a holder that is ALIVE and cut off from the tickerplant, and between the call
// and the takeover (the next connect, which can wait: no tickerplant, the settle wait) that
// holder still has the lease and still flushes and merges: moving its staging then takes its
// flushed rows away (for good under -noPersist or without the day's log) and leaves its next
// commit in an empty directory. The override is used up by the TAKEOVER, and the reset is let
// through by the lease this process then holds (the first rule), behind which the old holder
// has stopped. Until then the override changes one thing here: a saver on record that cannot be
// examined, declared dead by the operator, no longer refuses the reset by itself — the lease
// rules above still must hold (no lease, a released one, a holder positively gone). A saver on
// record that is positively alive on this host is refused whatever the operator said, as at
// the connect. A WDB refused 'wdb-ahead takes the lease over at its next connect all the same
// when the override is in force (.wdb.i.connected), so "breakLease, then resetDay" works there
// one TP_RECONNECT_MS and one settle wait later.
.wdb.i.resetCheck:{[d]
    if[not null .wdb.leaseGen; .wdb.i.guard[]; :()];
    s:.wdb.i.readSaver[];
    L:.wdb.i.leaseRead[];
    fo:.wdb.i.forced[L; s];                           / (an override that has lapsed is dropped here, with its warning)
    rv:.wdb.i.rivalState s;
    held:$[count L; (L`instance)," holds the saver lease (generation ",string[L`gen],$[`state in key L; ", state ",L`state; ""],")"; ""];
    who:$[rv~`yes; "the saver on record, ",(s`instance)," (pid ",(s`pid),"), is alive on this host";
          (rv~`unknown) and (not fo) and not .wdb.i.leaseNames[L; s]; "the saver on record, ",(s`instance)," (pid ",(s`pid),"), cannot be examined from here and may be alive",
              $[count L; " (the saver lease on disk, generation ",string[L`gen],", is ",(L`instance),"'s and says nothing about it)"; ""];
          0=count L; "";
          (L`instance)~string .wdb.instance; "";
          $[`state in key L; (L`state)~"released"; 0b]; "";
          `dead~.wdb.i.leaseHolder L; "";
          fo; held," and .wdb.breakLease[] has not taken it over yet";
          held," and may be alive"];
    if[0=count who; :()];
    // the whole advice in the log; the signal is short, reason first (it is cut at about 250 characters)
    if[fo and not rv~`yes;
        .log.error[("Operator: .wdb.resetDay[%s] refused, nothing moved. This WDB (%s) is not the saver yet: %s. The override takes the lease at this WDB's next connect to the tickerplant (within TP_RECONNECT_MS, %d ms, when it is reachable; then WDB_LEASE_SETTLE_MS, %d ms), and until it has, that WDB may still be flushing into that staging. Call .wdb.resetDay[%s] again when .wdb.status[]`lease shows a generation here; or .wdb.resetDayUnfenced[%s], which moves the staging whoever the saver is";
            string d; string .wdb.instance; who; .wdb.reconnectMs; .wdb.leaseSettleMs; string d; string d)];
        '"resetDay: refused, nothing moved (lease not taken over yet: call again after the takeover; the override is .wdb.resetDayUnfenced): ",who];
    .log.error[("Operator: .wdb.resetDay[%s] refused, nothing moved. This WDB (%s) is not the saver: %s. The staging of that day is that WDB's. Call .wdb.resetDay[%s] on that WDB; or, if it is known to be dead, .wdb.breakLease[] on this process first, and .wdb.resetDay[%s] here once this WDB has taken the lease; or .wdb.resetDayUnfenced[%s], which moves the staging whoever the saver is";
        string d; string .wdb.instance; who; string d; string d; string d)];
    '"resetDay: refused, nothing moved (this WDB is not the saver; the override is .wdb.resetDayUnfenced): ",who
 };

// @desc Operator, after 'wdb-ahead (or non-contiguous staging): move the staging of `d` to
// <IDB_DIR>/quarantine/<d>.<stamp>, so the next recovery (a past day) or the next connect (the
// current day: the TP connection is dropped and re-made) replays the date's log from 0.
// Refused (a signal, nothing moved) when another WDB is or may be the saver
// (.wdb.i.resetCheck): call it on the saver. Returns the quarantine path, or ` when the date
// had no staging.
.wdb.resetDay:{[d] .wdb.i.resetCheck d; .wdb.i.resetDay d};

// @desc Operator override: .wdb.resetDay WITHOUT the saver check. It moves the staging of `d`
// whoever the saver is — under a live saver on shared storage that takes its flushed rows away
// in the middle of its work. For a root whose lease or .saver record is wrong and cannot be
// put right otherwise; never the first thing to try.
.wdb.resetDayUnfenced:{[d]
    .log.warn[("Operator: .wdb.resetDayUnfenced[%s] moves the staging of that day WITHOUT checking who the saver is (this WDB: %s, lease generation %s)";
        string d; string .wdb.instance; $[null .wdb.leaseGen; "none"; string .wdb.leaseGen])];
    .wdb.i.resetDay d
 };

.wdb.i.resetDay:{[d]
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

// @desc Who this is, for the claim: the TP hands out an epoch above `lastEpoch`, which is at or
// above every lease generation on disk, so the epoch of an accepted claim is a new generation
.wdb.i.who:{[] `procName`instance`host`pid`lastEpoch!(`$.ra.procName; .wdb.instance; .z.h; `long$.z.i; .wdb.epoch|.wdb.i.saverEpoch[]|.wdb.i.leaseTop[])};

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
// lease, the fence, migration (first connect), recovery of every unclosed past day, registration,
// replay of the current day from the watermark, go live. Nothing is recovered, merged or
// committed before the tickerplant has accepted the claim and the lease is taken. Returns `ok,
// or why not: `unreachable (no TP), `noext (the TP has no .u.wdb.claim / .u.wdb.reg), `refused
// ('saver: another WDB holds the role, the saver on record is alive on this host, or another
// WDB's lease may still be live), `nolease (no lease can be created under the HDB root, for a
// reason that is not another WDB: .wdb.i.leaseFail), `ahead ('wdb-ahead) or `failed. Every
// outcome but `ok leaves the process unconnected; the timer tries again.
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
    if[not 1b~@[.wdb.i.tpSync; "@[{all `claim`reg`standing in key .u.wdb}; ::; 0b]"; 0b];
        .log.error["The tickerplant has no .u.wdb.claim / .u.wdb.reg / .u.wdb.standing: it was started without intraday-writedown's tp-ext.q (or with an older one). Retrying"];
        :`noext];
    // 1. Exclusivity, before anything is recovered or merged. The record on disk first (a TP
    // that restarted has forgotten a saver that is still merging), then the claim: one holder
    // at a time, on whatever host.
    s:.wdb.i.readSaver[];
    rv:.wdb.i.rivalState s;
    if[rv~`yes;
        .log.warn[("The saver on record, %s (pid %s), is alive on this host: leaving the saver role and the recovery to it. Retrying"; s`instance; s`pid)];
        :`refused];
    // A saver on record here whose pid cannot be examined is not known to be dead. A lease on
    // disk that names THAT instance speaks for it, and the lease decides (below: it is watched,
    // found released, or the operator breaks it). No lease (a record written by a build that
    // kept none), or the lease of ANOTHER instance — released, stale, its holder dead — says
    // nothing about the saver on record, which may still be merging: nothing is claimed until
    // the operator, who can look, says so (.wdb.breakLease[], bound to this record).
    unk:0b; .wdb.refusedUnknown:0b;
    if[rv~`unknown;
        L0:.wdb.i.leaseRead[];
        watched:(not .wdb.i.leaseNames[L0; s]) and not .wdb.i.forced[L0; s];
        if[watched;
            // ... or until that record has shown no lease of its own for the busy limit, which a
            // live saver of this build cannot do (.wdb.i.rivalWatch)
            if[not .wdb.i.rivalWatch[s; L0]; :`refused];
            unk:1b];
        if[not watched; .wdb.i.rivalObs:`key`since!((); 0Np)]];
    if[not rv~`unknown; .wdb.i.rivalObs:`key`since!((); 0Np)];
    // The lease next, still before the claim: what the tickerplant says of itself decides
    // whether it can vouch for the lease on disk. While the holder may be alive nothing is
    // claimed (no epoch is used up, .saver is not rewritten, the disk is not touched).
    st:.wdb.i.tpSync (`.u.wdb.standing; ::);
    x:.wdb.i.leaseDecide st;
    .wdb.leaseWaiting:`wait~first x;
    if[.wdb.leaseWaiting; :`refused];
    // A registration the tickerplant is going to refuse with 'wdb-ahead is not worth a claim
    // either, unless a past day is due for recovery (which needs the role): the timer comes
    // back every TP_RECONNECT_MS, and each claim used to take a new epoch and rewrite .saver.
    // Nor when the operator's override is in force against the lease on disk (`forced): the
    // takeover is what .wdb.breakLease[] was called for, and it is what lets .wdb.resetDay
    // through on this process (.wdb.i.resetCheck: the lease must be this process's before
    // another WDB's staging is moved). That claim is made once: the takeover uses the override up.
    if[count e:.wdb.i.aheadOf st;
        if[(0=count .wdb.i.dueDays st`date) and not `forced~first x;
            if[not .wdb.i.aheadReg;
                .log.error["Registration refused: ",e," (found before the claim; the saver role is not taken while this lasts). Nothing is flushed until the staging is behind the log again: .wdb.resetDay[<date>] moves it aside and the day is rebuilt from its TP log"]];
            .wdb.i.aheadReg:1b;
            :`ahead]];
    // Can a lease be created here at all? Asked before the claim: a root without hard links, or
    // one that is read-only, used to read as "another WDB has that generation" after every
    // claim, an epoch every TP_RECONNECT_MS and never a saver.
    if[count e:.wdb.i.leaseCan[]; :.wdb.i.leaseFail e];
    .wdb.leaseError:"";
    r:@[{(`ok; .wdb.i.tpSync (`.u.wdb.claim; x))}; .wdb.i.who[]; {[e] (`err;e)}];
    if[`err~first r;
        e:last r;
        if[e like "saver*"; .log.warn["Claim refused, another WDB is the saver (nothing was recovered or merged here): ",e]; :`refused];
        'e];
    r:last r;
    .wdb.epoch:r`epoch; .wdb.held:1b;
    D:r`date;
    // The lease: read again (the holder may have rewritten it since), then a new generation —
    // the epoch just handed out — created with link(2). A refusal here drops the connection,
    // which gives the role back to the tickerplant. Its epoch stays raised, above the lease this
    // process did not take: `st` is what it said BEFORE the claim, and at the next attempt it
    // vouches only for a generation it handed to the instance that holds it (.wdb.i.vouches).
    x:.wdb.i.leaseDecide st;
    .wdb.leaseWaiting:`wait~first x;
    if[.wdb.leaseWaiting; :`refused];
    tk:.wdb.i.leaseTake r`epoch;
    if[10h=type tk; :.wdb.i.leaseFail tk];            / not a rival: the file cannot be created. The role goes back (the connection is dropped)
    if[not tk;
        .log.warn[("The saver lease of generation %d could not be taken (another WDB has it, or a higher one): leaving the saver role. Retrying"; r`epoch)];
        :`refused];
    took:(first x) in `vouched`stale`forced;
    if[took or unk;
        L:last x;
        $[took;
            .log.warn[("Saver lease taken over from %s (generation %d, %s): generation %d. Waiting %d ms before anything is touched, so a step that WDB had in flight is over and its next check stops it";
                L`instance; L`gen; string first x; r`epoch; .wdb.leaseSettleMs)];
            .log.warn[("Saver role taken while the saver on record, %s (pid %s), could not be examined (it showed no lease of its own for the busy limit): lease generation %d. Waiting %d ms before anything is touched, so a step that WDB had in flight, if it runs after all, is over and its next check stops it";
                s`instance; s`pid; r`epoch; .wdb.leaseSettleMs)]];
        .wdb.i.settle .wdb.leaseSettleMs;
        if[not `held~.part.lease.held[.wdb.hdb; `wdb; .wdb.leaseGen];
            .log.warn["The saver lease was taken by another WDB during the settle wait: leaving the saver role. Retrying"];
            .wdb.leaseGen:0N;
            :`refused]];
    .part.lease.prune[.wdb.hdb; `wdb; .wdb.leaseGen];
    .wdb.i.leaseForce:0b; .wdb.i.obs:`token`since`said!((); 0Np; 0Np);
    .wdb.i.rivalObs:`key`since!((); 0Np); .wdb.refusedUnknown:0b;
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
// @desc Every tick: rewrite the lease when a third of WDB_SAVER_TIMEOUT_MS has passed since it
// was last written (with or without a TP: .wdb.i.leaseKeep); reconnect while there is no TP;
// otherwise, when idle, send the mark that
// is due (one outstanding at a time; re-sent after two intervals without a cut), beat when
// nothing was sent for a third of WDB_SAVER_TIMEOUT_MS, and every .wdb.retrySec retry the unclosed past days. First of all, a flush whose load the IDB has not confirmed in time is
// reported without it (.wdb.i.idbExpire); and an IDB that missed something is told again once
// per WDB_SAVER_TIMEOUT_MS (.wdb.i.idbResync).
.wdb.i.tick:{[]
    now:.wdb.i.now[];
    .wdb.i.idbExpire now;
    // the lease is rewritten at a third of the limit whatever else was sent to the TP, and
    // whether or not there is one
    .wdb.i.leaseKeep now;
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
    `procName`instance`registered`held`lease`leaseWaiting`leaseError`refusedUnknown`epoch`state`date`watermark`rowsInMemory`markSent`lastFlush`noPersist`ahead`eodFailed`unclosed`hdbs!(
        .ra.procName; .wdb.instance; .wdb.registered; .wdb.held; .wdb.leaseGen; .wdb.leaseWaiting; .wdb.leaseError; .wdb.refusedUnknown; .wdb.epoch; .wdb.state; .wdb.date; .wdb.W; .wdb.i.rowsInMemory[];
        .wdb.markSent; .wdb.lastFlush; .wdb.noPersist; .wdb.ahead[]; .wdb.eodFailed; @[.wdb.unclosed; d; `date$()]; .wdb.hdbs)
 };

.wdb.i.incompleteDays:{[] ds:@[.part.closedDates; .wdb.hdb; `date$()]; sum not .part.complete[.wdb.hdb] each ds};
.metrics.collectors[`wdb]:{[]
    d:$[null .wdb.date; .z.D; .wdb.date];
    raze (
        .metrics.g[`wdb_registered;        "1 while registered with the TP as the saver."; .wdb.registered];
        .metrics.g[`wdb_epoch;             "Saver epoch of the current registration."; .wdb.epoch];
        .metrics.g[`wdb_lease_generation;  "Generation of the saver lease this process holds; 0 when it holds none."; 0^.wdb.leaseGen];
        .metrics.g[`wdb_lease_waiting;     "1 while another WDB's lease keeps this process from claiming the saver role."; .wdb.leaseWaiting];
        .metrics.g[`wdb_lease_error;       "1 while no saver lease can be created under the HDB root (no hard links, read-only, no permission): the saver role is refused."; 0<count .wdb.leaseError];
        .metrics.g[`wdb_refused_unknown;   "1 while the saver role is not claimed because the saver on record ran on this host, cannot be examined (no ps, another user's pid) and shows no lease of its own: there is no saver until .wdb.breakLease[] or the busy limit."; .wdb.refusedUnknown];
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
    // The saver lease needs hard links under the HDB root. Found here, before anything is
    // claimed, rather than as a WDB that is up and never the saver.
    if[count e:.wdb.i.leaseCan[];
        .ra.fatal["wdb.q does not start: no saver lease can be created, and without one this WDB would save nothing: ",e]];
    .wdb.epoch:.wdb.i.saverEpoch[];
    if[.wdb.noPersist; .log.warn["-noPersist: no TP log. The flush and the merge run; rows that arrive while this process is down are lost and cannot be rebuilt"]];
    .hooks.pc[`wdbTp]:{[h] if[h~.wdb.h; .log.warn["Lost connection to the TP"]; .wdb.i.onDisconnect[]]};
    .hooks.pc[`wdbIdb]:{[h] if[h~.wdb.idbH; .wdb.idbH:0Ni]};
    .wdb.i.zexit:@[value; `.z.exit; {{[x]}}];
    .z.exit:{[x] @[.wdb.i.leaseRelease; (::); {[e]}]; .wdb.i.zexit x};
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
