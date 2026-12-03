// components/query-scaling/src/tp-ext.q — tickerplant extension: one leader RDB per stack, by
// priority, with a fenced end of day
//
// The core TP keeps .u.RDB_CONNECTIONS (every RDB with its role, end-of-day priority, readiness
// and leader flag) and marks a closing RDB dead. With read replicas attached there is always
// another RDB holding today's data, so this extension makes the registry the single source of
// truth for who owns end of day and when a day may leave memory:
//
//   election      .u.qs.elect[] orders the eligible RDBs — alive, ready (tplog replay done,
//                 .u.rdbReady) and with a non-null priority — by (priority, shortlex procName:
//                 length then name so RDB < RDB_0 < RDB_9 < RDB_10, handle). The first is the
//                 leader. .u.qs.settle[] applies it after every registration, readiness
//                 announcement and close: the old leader is demoted BEFORE the new one is
//                 promoted (both asynchronously), a candidate preempts a sitting leader only
//                 when its priority is STRICTLY lower (equal priority never flaps), the new leader
//                 is handed the union of every HDB reload list the RDBs announced (.u.rdbHdbs)
//                 so its end of day reloads every HDB serving the root, an epoch counter and one
//                 log line record every change, and no eligible RDB at all is an error. The
//                 priorities are static configuration (role default or RDB_EOD_PRIORITY), so a
//                 TP restart re-derives the same leader once the RDBs have reconnected; nobody
//                 has to ask for the role, and a returning higher-priority RDB (the core -role
//                 leader) reclaims it.
//   registration  .u.regRDB is wrapped: a re-registration under a procName whose earlier handle
//                 is still marked alive supersedes it, and nobody is leader at registration —
//                 the flag follows readiness. The core RDB reads the flag the TP recorded back
//                 out of the handshake (core/src/rdb.q .rdb.connectTP), announces .u.rdbReady
//                 after its replay, and MAIN_FLAG is then set remotely by the promotion.
//   fenced EOD    .u.end is wrapped: every alive RDB gets (.u.endAs; date; isLeader) — the
//                 leader saves and confirms with (.u.eodAck; procName; date; ok); the others
//                 hold the day in memory (rdb.q .rdb.eodHold) until this TP relays
//                 (.u.eodConfirmed; date). Other subscribers (the RTE) keep the plain .u.end.
//                 A leader that reports a failed save is demoted and marked not ready (it stays
//                 out until it reconnects), and a leader that dies before confirming is handled
//                 by the close hook: in both cases the next eligible RDB is promoted and told
//                 (.u.endAs; date; 1b) so it saves the day from its held snapshot. A save that
//                 is merely slow is never reissued (two writers on one partition would corrupt
//                 it): after RDB_EOD_ACK_TIMEOUT_MS the wait is an error and the
//                 tp_eod_unconfirmed metric, and the followers keep holding. The operator then
//                 confirms by hand (.u.eodConfirmed[date] on the holders) or saves by hand
//                 (.u.endAs[date;1b] on one of them).
//
// Saver mode. When a component hands the end-of-day save to a standalone saver process
// (`.u.eodOwner` is `saver: intraday-writedown's tp-ext.q, whose WDB is the only saver), none of
// the above applies: no RDB is elected, promoted or demoted (MAIN_FLAG is never set remotely),
// `.u.regRDB` only records the row (still superseding a stale one of the same name), and `.u.end`
// delegates to the end of day that component installed. Either load order of the two extensions
// gives the same result: loaded after it, this file's `.u.end` hands over to it; loaded before
// it, its `.u.end` is the one in force. The leader metrics then report the saver
// (tp_leader_present) and zero (tp_eod_pending, tp_eod_unconfirmed: the tp_wdb_* metrics carry
// them). A core without `.u.eodOwner` reads as `rdb, the behaviour described above.
//
// Runs after the core's own close hook (which clears `alive`), so the dead leader is never a
// candidate. Every message to an RDB goes through .u.qs.rdbCall (async), the seam the unit
// suite stubs, and the calling handle through .u.qs.caller. Helpers and state live under
// .u.qs, NOT under the TP's own names .u.i .u.j .u.L .u.l .u.d .u.t .u.w (tick.q assigns those
// when it boots, which would wipe anything placed there).

// @desc HDB reload lists announced by the RDBs, by process name (a dead leader's list is kept:
// it is usually the complete one)
.u.RDB_HDBS:([procName:`$()] hosts:(); ports:());

// @desc Called by every RDB after it connects (and after .rdb.addHdb): record its reload list
.u.rdbHdbs:{[pn;hosts;ports]
    `.u.RDB_HDBS upsert (`$$[10h=abs type pn; pn; string pn]; (),hosts; (),ports);
 };

// @desc Every (host;port) pair any RDB has announced, in first-seen order
.u.qs.allHdbPeers:{[] distinct raze {flip (x`hosts; x`ports)} each 0!.u.RDB_HDBS};

// @desc Asynchronous message to an RDB (flushed), the plain `.u.end` to the other subscribers,
// and the handle of the RDB being served — the seams a unit test stubs. The TP never blocks on
// an RDB.
.u.qs.rdbCall:{[h;msg] neg[h] msg; neg[h][]};
.u.qs.subCall:{[hs;msg] (neg hs)@\:msg};
.u.qs.caller:{[] .z.w};

// @desc Leadership epoch: bumped on every change of leader (metric tp_leader_epoch), and the
// procName of the last RDB promoted (`none before the first), for the change log line
.u.qs.epoch:0;
.u.qs.lastLeader:`none;

// @desc The end of day awaiting the leader's confirmation: `date (0Nd when none), `saver (the
// handle told to save), `started, `expired (the timeout was reported)
.u.qs.eod:`date`saver`started`expired!(0Nd; 0Ni; 0Np; 0b);

// @desc How long (ms) an end of day may wait for the leader's confirmation before the wait is
// reported (RDB_EOD_ACK_TIMEOUT_MS, default 300000). Nothing is reissued or dropped by it.
.u.qs.ackTimeoutMs:{v:"J"$getenv`RDB_EOD_ACK_TIMEOUT_MS; $[null v; 300000; 0|v]}[];

// @desc 1b when a standalone saver process owns the end-of-day save (see "Saver mode" in the
// header); read at every use, so the load order of the extensions does not matter.
.u.qs.saver:{[] `saver~@[value; `.u.eodOwner; `rdb]};

// @desc The core registration and end of day, kept (in saver mode .u.qs.endCore is the saver
// component's end of day when that extension loaded first)
.u.qs.regRDBCore:.u.regRDB;
.u.qs.endCore:.u.end;

// @desc Registration (see the header): a stale alive row under the same procName is superseded
// (marked dead, non-leader, not ready, so its eventual close triggers nothing); nobody is
// leader at registration, the flag follows readiness (.u.rdbReady -> .u.qs.settle).
.u.regRDB:{[pn;spec]
    pn:`$$[10h=abs type pn; pn; string pn];
    me:.u.qs.caller[];
    stale:exec handle from .u.RDB_CONNECTIONS where alive, procName=pn, not handle=me;
    if[count stale;
        .log.warn[("RDB [%s] re-registered on handle %d while handle(s) %s were still marked alive — superseding"; string pn; me; "," sv string stale)];
        update alive:0b, leader:0b, ready:0b from `.u.RDB_CONNECTIONS where handle in stale];
    s:.u.regSpec spec;
    if[s[`leader] and not .u.qs.saver[]; .log.info[("RDB [%s] asked to be leader (role %s, priority %s): the TP elects by priority once it is ready"; string pn; string s`role; .u.qs.prStr s`priority)]];
    .u.qs.regRDBCore[pn; `role`priority`leader!(s`role; s`priority; 0b)];
    .u.qs.settle[`register];
 };

// @desc The core readiness mark, then the election
.u.qs.rdbReadyCore:.u.rdbReady;
.u.rdbReady:{[pn]
    .u.qs.rdbReadyCore[pn];
    me:.u.qs.caller[];
    if[me in key .u.RDB_CONNECTIONS; .u.RDB_CONNECTIONS[me;`ready]:1b];
    .log.info[("RDB [%s] is ready (replay done)"; string .u.RDB_CONNECTIONS[me;`procName])];
    .u.qs.settle[`ready];
 };

.u.qs.prStr:{[p] $[null p; "null"; string p]};

// @desc The election: the eligible RDBs (alive, ready, non-null priority) in leadership order
// — priority, then procName shortlex (length, then name), then handle. Pure: reads the
// registry only. The first handle is the leader; empty when nobody is eligible.
.u.qs.elect:{[]
    c:select handle, priority, nm:string each procName from .u.RDB_CONNECTIONS where alive, ready, not null priority;
    c:update len:count each nm from c;
    exec handle from `priority`len`nm`handle xasc c
 };

// @desc The alive leader's handle (0Ni when none)
.u.qs.leader:{[] exec first handle from .u.RDB_CONNECTIONS where alive, leader};

// @desc Promote `h`: set MAIN_FLAG, then hand it every announced HDB peer (.rdb.addHdb is
// idempotent). Returns 1b when the messages were sent.
.u.qs.promote:{[h]
    peers:.u.qs.allHdbPeers[];
    r:.[{[h;peers]
            .u.qs.rdbCall[h; ({[b] MAIN_FLAG::b; .log.warn["Promoted to leader RDB by the TP: this RDB owns end of day"]}; 1b)];
            {[h;hp] .u.qs.rdbCall[h; (`.rdb.addHdb; hp 0; hp 1)]}[h] each peers;
            1b};
        (h;peers);                                  / . not @: two arguments
        {.log.error["Failed to promote follower: ",x]; 0b}];
    if[r; .log.info[("Promoted RDB on handle %d reloads %d HDB peer(s) at EOD: %s"; h; count peers; ", " sv {x[0],":",x[1]} each peers)]];
    r
 };

// @desc Demote `h` (clear its MAIN_FLAG); a dead handle is simply skipped
.u.qs.demote:{[h]
    .u.RDB_CONNECTIONS[h;`leader]:0b;
    if[not .u.RDB_CONNECTIONS[h;`alive]; :()];
    @[.u.qs.rdbCall[h;]; ({[b] MAIN_FLAG::b; .log.warn["Demoted by the TP: another RDB owns end of day"]}; 0b); {.log.warn["Failed to demote the previous leader: ",x]}];
 };

// @desc Apply the election. Called after every registration, readiness announcement and
// close. The sitting leader keeps the role unless it is gone or the best candidate's priority
// is strictly lower. Every change bumps the epoch and logs old/new/epoch/reason. No eligible
// RDB with no leader is an ERROR when a sitting leader was just lost (reason close /
// saveFailed) and a WARN while the stack is coming up (reason register / ready: the RDBs have
// registered but none has finished its replay yet — expected on every scaled start). Then, if
// an end of day is still waiting for a saver who is gone, the new leader is told to save it.
.u.qs.settle:{[reason]
    if[.u.qs.saver[]; :()];                         / a saver process owns end of day: nobody is elected, promoted or demoted
    order:.u.qs.elect[];
    cur:.u.qs.leader[];
    if[0=count order;
        if[null cur;
            $[reason in `close`saveFailed;
                .log.error[("No eligible RDB to lead end of day (reason: %s) — nothing alive, ready and with a priority; the day is saved by nobody until one connects and replays"; string reason)];
                .log.warn[("No eligible RDB to lead end of day yet (reason: %s) — none is alive, ready and with a priority; a leader is elected when the first eligible RDB finishes its replay"; string reason)]]];
        :()];
    cand:first order;
    if[not null cur;
        if[cur=cand; :.u.qs.reissueEod[]];
        if[not .u.RDB_CONNECTIONS[cand;`priority] < .u.RDB_CONNECTIONS[cur;`priority]; :.u.qs.reissueEod[]];
        .u.qs.demote cur];
    if[not .u.qs.promote cand; :()];
    .u.RDB_CONNECTIONS[cand;`leader]:1b;
    .u.qs.epoch+:1;
    .log.warn[("Leader RDB: %s -> %s (priority %s) epoch %d reason %s"; string $[null cur; .u.qs.lastLeader; .u.RDB_CONNECTIONS[cur;`procName]];
        string .u.RDB_CONNECTIONS[cand;`procName]; .u.qs.prStr .u.RDB_CONNECTIONS[cand;`priority]; .u.qs.epoch; string reason)];
    .u.qs.lastLeader:.u.RDB_CONNECTIONS[cand;`procName];
    .u.qs.reissueEod[];
 };

// @desc Leader failover on connection close: the core hook has cleared `alive`; drop the flag
// and let the election pick the next leader. Kept under its historical name.
.u.failoverRDB:{[h]
    if[not h in key .u.RDB_CONNECTIONS; :()];
    row:.u.RDB_CONNECTIONS h;
    if[row`leader;
        .log.warn[("Leader RDB [%s] disconnected — electing the next leader"; string row`procName)];
        .u.RDB_CONNECTIONS[h;`leader]:0b];
    .u.qs.settle[`close];
 };
.hooks.pc[`rdbFailover]:.u.failoverRDB;

// ── Fenced end of day ─────────────────────────────────────────────────────

// @desc End of day: every alive RDB gets (.u.endAs; d; isLeader), every other subscriber the
// plain (.u.end; d). Records the date as awaiting the leader's confirmation. With no leader
// every RDB holds the day and the next RDB to become eligible is told to save it.
.u.end:{[d]
    if[.u.qs.saver[]; :.u.qs.endCore d];            / saver mode: the saver component's end of day (hold on every RDB, the saver closes the day)
    rdbs:exec handle from .u.RDB_CONNECTIONS where alive;
    ldr:.u.qs.leader[];
    subs:union/[.u.w[;;0]];
    / every send is trapped: a handle that died this instant must not stop the others, nor
    / .u.endofday (which rotates the log and advances the date right after this)
    {[d;h] @[.u.qs.subCall[enlist h;]; (`.u.end;d); {[h;e] .log.error[("End of day: could not send .u.end to subscriber handle %d: %s"; h; e)]}[h]]}[d] each subs except rdbs;
    {[d;ldr;h] @[.u.qs.rdbCall[h;]; (`.u.endAs; d; h=ldr); {[h;e] .log.error[("End of day: could not send .u.endAs to RDB handle %d: %s"; h; e)]}[h]]}[d;ldr] each rdbs;
    if[not null .u.qs.eod`date;
        .log.error[("End of day %s is still unconfirmed when end of day %s starts: both days are held on the followers; check the leader RDB"; string .u.qs.eod`date; string d)]];
    .u.qs.eod:`date`saver`started`expired!(d; ldr; .z.p; 0b);
    $[null ldr;
        .log.error[("End of day %s has no leader: every RDB holds the day; the next RDB to become eligible is told to save it"; string d)];
        .log.info[("End of day %s fenced: [%s] saves, %d other RDB(s) hold until it confirms"; string d; string .u.RDB_CONNECTIONS[ldr;`procName]; -1+count rdbs)]];
 };

// @desc The leader's confirmation (async from the RDB). ok=1b: relay (.u.eodConfirmed; d) to
// every other alive RDB and close the wait. ok=0b: the saver's save failed — it is demoted and
// marked not ready (it stays out until it reconnects), and the next leader is told to save the
// day from its held snapshot.
.u.eodAck:{[pn;d;ok]
    pn:`$$[10h=abs type pn; pn; string pn];
    me:.u.qs.caller[];
    if[ok;
        others:exec handle from .u.RDB_CONNECTIONS where alive, not handle=me;
        .u.qs.relayConfirm[d; others];
        if[d=.u.qs.eod`date; .u.qs.eod:`date`saver`started`expired!(0Nd; 0Ni; 0Np; 0b)];
        .log.info[("End of day %s confirmed by [%s]: %d other RDB(s) told to release the day"; string d; string pn; count others)];
        :()];
    .log.error[("End of day %s: [%s] reports a FAILED save — demoting it and electing the next leader to save the day from its held rows"; string d; string pn)];
    if[me in key .u.RDB_CONNECTIONS; .u.RDB_CONNECTIONS[me;`ready]:0b; .u.qs.demote me];
    if[d=.u.qs.eod`date; .u.qs.eod[`saver]:0Ni];
    .u.qs.settle[`saveFailed];
 };
.u.qs.relayConfirm:{[d;hs] {[d;h] @[.u.qs.rdbCall[h;]; (`.u.eodConfirmed; d); {.log.warn["Failed to relay the EOD confirmation: ",x]}]}[d] each hs};

// @desc If an end of day awaits a saver who is gone (dead, failed, or there was none), tell the
// current leader to save it from its held rows and make it the saver.
.u.qs.reissueEod:{[]
    d:.u.qs.eod`date;
    if[null d; :()];
    s:.u.qs.eod`saver;
    if[not null s; if[.u.RDB_CONNECTIONS[s;`alive]; :()]];
    ldr:.u.qs.leader[];
    if[null ldr; :()];
    .log.warn[("End of day %s: its saver is gone — telling the new leader [%s] to save it from its held rows"; string d; string .u.RDB_CONNECTIONS[ldr;`procName])];
    if[not @[{.u.qs.rdbCall[x; y]; 1b}[ldr;]; (`.u.endAs; d; 1b); {.log.error["End of day: could not re-issue the day to the new leader: ",x]; 0b}]; :()];
    .u.qs.eod[`saver]:ldr; .u.qs.eod[`started]:.z.p; .u.qs.eod[`expired]:0b;
 };

// @desc The operator's remedy for an end of day no RDB can confirm (the holders' rows were
// written by hand, or the loss was accepted): stop waiting for `d` and tell every alive RDB to
// release it. Never called by the code.
.u.qs.resolveEod:{[d]
    .u.qs.relayConfirm[d; exec handle from .u.RDB_CONNECTIONS where alive];
    if[d=.u.qs.eod`date; .u.qs.eod:`date`saver`started`expired!(0Nd; 0Ni; 0Np; 0b)];
    .log.warn[("End of day %s resolved by the operator: every RDB told to release it"; string d)];
 };

// @desc Housekeeping: an unconfirmed end of day past the timeout is reported once as an error
// (the metric stays up until it is confirmed); nothing is reissued or dropped.
.u.qs.ackOverdue:{[] (not null .u.qs.eod`date) and (.z.p - .u.qs.eod`started) > 1000000j*.u.qs.ackTimeoutMs};
.timer.funcs[`qsEodAck]:{[]
    if[.u.qs.ackOverdue[] and not .u.qs.eod`expired;
        .u.qs.eod[`expired]:1b;
        .log.error[("End of day %s unconfirmed after %d ms: the leader [%s] has not reported its save; the followers keep the day in memory — verify the partition, then .u.eodConfirmed[date] on the holders or .u.endAs[date;1b] on one of them";
            string .u.qs.eod`date; .u.qs.ackTimeoutMs; $[null s:.u.qs.eod`saver; "none"; string .u.RDB_CONNECTIONS[s;`procName]])]];
 };

.metrics.collectors[`tpLeader]:{[]
    raze (
        .metrics.g[`tp_leader_epoch;     "Leadership changes since the TP started (.u.qs.epoch).";.u.qs.epoch];
        .metrics.g[`tp_leader_present;   "1 if an alive RDB holds the leader flag; in saver mode, 1 if a saver is registered.";$[.u.qs.saver[]; not null @[value; `.u.wdb.h; 0Ni]; not null .u.qs.leader[]]];
        .metrics.g[`tp_eod_pending;      "1 while an end of day awaits the leader's confirmation; 0 in saver mode (see tp_wdb_eod_unacked_days).";$[.u.qs.saver[]; 0b; not null .u.qs.eod`date]];
        .metrics.g[`tp_eod_unconfirmed;  "1 if that wait has exceeded RDB_EOD_ACK_TIMEOUT_MS; 0 in saver mode.";$[.u.qs.saver[]; 0b; .u.qs.ackOverdue[]]]
    )
 };
