// components/intraday-writedown/src/tp-ext.q — tickerplant extension: the saver registry, the
// cut relay and the end-of-day confirmation relay
//
// With this component attached the end-of-day save belongs to ONE standalone saver process, the
// WDB (src/wdb.q), not to an RDB: `.u.eodOwner` is `saver, so nobody is elected, promoted or
// told to save (query-scaling's tp-ext.q reads the flag), and every RDB is a query RDB
// (src/rdb-query.q) that holds only the rows the WDB has not flushed yet. The TP is the one
// process every one of them is connected to, and its publish stream is the one order they all
// share, so three things go through it:
//
//   claim         before it recovers or merges anything the WDB takes the saver role with one
//                 synchronous call, `.u.wdb.claim[who]`: at most one saver holds the role at a
//                 time, on whatever host it runs (a second is refused while the first is heard;
//                 a silent one is evicted), and each claim gets an epoch above every earlier
//                 one. The holder is not subscribed yet: it reports `recovering` in its beats
//                 while it closes the days it finds unclosed on disk, so a WDB that will be
//                 refused never touches the staging or the HDB.
//   registration  the holder then registers with `.u.wdb.reg[spec]` on the same connection (the
//                 epoch of its claim is kept): the subscription and the message index are
//                 taken in the same call, so the WDB replays the log for exactly `i` messages
//                 and live messages start at `i`. A saver whose staging is AHEAD of the
//                 tickerplant's log ('wdb-ahead: a truncated log) is refused: nothing may be
//                 skipped silently. (`.u.wdb.reg` without a claim applies the same exclusivity
//                 rule itself.)
//   cuts          the WDB asks for a cut (`.u.wdb.mark[epoch]`); the TP stamps it with the
//                 message index reached and sends it in-stream to every query RDB
//                 (`.rdb.cut[date;i]`) and then to the WDB (`.wdb.cut[date;i]`). Everybody has
//                 then received exactly the messages below `i`. When the WDB has committed them
//                 it reports `.u.wdb.flushed[epoch;date;i]` and the TP tells the RDBs to drop
//                 them (`.rdb.shedTo[date;i]`): a row is on the rdb tier or on the idb tier,
//                 never on neither.
//   end of day    `.u.end` is replaced: every RDB gets `(.u.endAs; d; 0b)` (it holds its
//                 un-flushed tail, never saves), the WDB gets `(.wdb.end; d; n)` with the day's
//                 message count, every other subscriber the plain `.u.end`. When the WDB has
//                 closed the day it acknowledges (`.u.wdb.eodAck`) and the TP relays
//                 `(.u.eodConfirmed; d)` so the RDBs release the hold.
//
// The exclusivity above is held in THIS process's memory: a tickerplant that restarts has
// forgotten the saver, its epoch and its state, and accepts the first claim it gets. The durable
// half is the saver lease the WDBs keep under the HDB root (wdb.q, core/utils/part.q): a WDB
// reads `.u.wdb.standing[]` before it claims, and when this process did not hand the lease
// another WDB holds to that WDB (it restarted since) it does not claim at all until that lease
// has gone unchanged for its holder's limit. "Handed it out" is not "the epoch
// here is at or above it": a claim takes an epoch above the caller's `lastEpoch`, which is at or
// above every lease on disk, so one accepted claim would raise the epoch past the lease of a
// saver this process never heard of — and a WDB whose claim was accepted but which then did not
// take the lease (its holder turned out to be alive) would find that lease vouched for at its
// next attempt. `.u.wdb.issued` records which instance each epoch went to; only a lease whose
// generation AND instance are on that record is one this process handed out.
//
// The TP keeps no durable state for any of it and re-issues nothing: the WDB finds unclosed
// days on disk and reports the dates it has closed at every registration; the TP relays the
// confirmation for each and hands the list to every RDB that connects later (`.u.subInfo`). A
// WDB that dies between the closure record and the ack, a TP restart while a day is pending and
// two missed days all end with the holds released. `.u.wdb.unacked` only feeds a metric and
// the overdue error.
//
// State lives under .u.wdb, NOT under the TP's own names .u.i .u.j .u.L .u.l .u.d .u.t .u.w
// (tick.q assigns those when it boots). Every send goes through .u.wdb.send (async, flushed),
// the caller's handle through .u.wdb.caller, the clock through .u.wdb.now and a handle close
// through .u.wdb.close: the seams tests/unit/wdb-tp-test.q stubs.
//
// Settings: WDB_SAVER_TIMEOUT_MS (30000) the silence after which an idle saver may be
// replaced; WDB_SAVER_BUSY_TIMEOUT_MS (1800000) the same while it reports merging or
// recovering; RDB_EOD_ACK_TIMEOUT_MS (300000) how long a closed day may stay unacknowledged
// before it is reported.
//
// Operator entry points: `.u.wdb.evict[]` (drop the registered saver), `.u.wdb.resolve[date]`
// (release the RDB holds of a day the saver cannot confirm, once it is accounted for).

// The end-of-day save belongs to the saver process, not to an RDB.
.u.eodOwner:`saver;

.u.wdb.h:0Ni;                                   / the registered saver's handle (null: none)
.u.wdb.epoch:0;                                 / the last epoch handed out
.u.wdb.issued:(`long$())!`symbol$();            / epochs THIS process handed out -> the instance each went to (the last .u.wdb.issuedMax)
.u.wdb.issuedMax:64;
.u.wdb.saver:()!();                             / `procName`instance`host`pid of the saver holding the role
.u.wdb.heard:0Np;                               / when the saver was last heard
.u.wdb.state:`none;                             / `none`idle`recovering`merging
.u.wdb.live:0b;                                 / 1b once the holder has registered (it is subscribed); 0b for a claim only
.u.wdb.flushedAt:0Np;                           / when the last flush was reported
.u.wdb.flushedTo:(0Nd;0N);                      / (date; index) the saver has committed up to
.u.wdb.pending:`long$();                        / cut indices issued, not yet confirmed
.u.wdb.unacked:(`date$())!`timestamp$();        / closed days awaiting the ack -> when they closed
.u.wdb.closed:`date$();                         / complete closed dates last reported by a saver
.u.wdb.readers:`int$();                         / query RDB handles
.u.wdb.n:0;                                     / messages published, counted here under -noPersist
.u.wdb.m:0;                                     / upd calls received (variant A, -noPersist)
.u.wdb.overdue:`date$();                        / unacked days already reported as overdue

.u.wdb.i.envJ:{[k;d] v:"J"$getenv k; $[null v; d; 0|v]};
.u.wdb.timeoutMs:.u.wdb.i.envJ[`WDB_SAVER_TIMEOUT_MS; 30000];
.u.wdb.busyTimeoutMs:.u.wdb.i.envJ[`WDB_SAVER_BUSY_TIMEOUT_MS; 1800000];
.u.wdb.ackTimeoutMs:.u.wdb.i.envJ[`RDB_EOD_ACK_TIMEOUT_MS; 300000];

// ── Seams ────────────────────────────────────────────────────────────────
.u.wdb.send:{[h;msg] neg[h] msg; neg[h][]};
.u.wdb.caller:{[] .z.w};
.u.wdb.now:{[] .z.p};
.u.wdb.close:{[h] hclose h};

// @desc A send that cannot stop the caller: one dead handle must not keep a cut, a shed or an
// end of day from the others. 1b when sent.
.u.wdb.i.trySend:{[h;msg]
    .[{[h;msg] .u.wdb.send[h;msg]; 1b}; (h;msg);
        {[h;msg;e] .log.error[("Saver relay: could not send %s to handle %d: %s"; string first msg; h; e)]; 0b}[h;msg]]
 };
.u.wdb.i.toReaders:{[msg] .u.wdb.i.trySend[;msg] each .u.wdb.readers;};
.u.wdb.i.aliveRdbs:{[] exec handle from .u.RDB_CONNECTIONS where alive};
.u.wdb.i.confirm:{[d] .u.wdb.i.trySend[;(`.u.eodConfirmed; d)] each .u.wdb.i.aliveRdbs[]; .u.wdb.unacked::.u.wdb.unacked _ d; .u.wdb.overdue::.u.wdb.overdue except d;};
.u.wdb.i.ms:{[t] `long$(.u.wdb.now[]-t)%1000000};

// ── The cut token ────────────────────────────────────────────────────────
// @desc 1b when the TP writes a log (.u.l is a handle).
.u.wdb.logging:{[] 0<@[value; `.u.l; 0]};

// @desc The message index the publish stream has reached: the count of logged messages (.u.i)
// with a log; under -noPersist the TP never advances .u.i, so the count kept here.
.u.wdb.idx:{[] $[.u.wdb.logging[]; .u.i; .u.wdb.n]};

// @desc Count published messages under -noPersist, at the publish point. tick.q has two
// shapes: variant B (the default: no timer set at load) publishes inside .u.upd, so the count
// is one more after each core upd; variant A (timer pre-set) publishes from the timer, so upd
// calls are counted as received and the published count catches up after each timer publish.
// Installed only when the TP runs without a log (with one, .u.i is the count).
.u.wdb.i.count:{[variant]
    $[variant=`A;
        [.u.wdb.updCore:.u.upd; .u.upd:{[t;x] .u.wdb.updCore[t;x]; .u.wdb.m+:1;};
         .u.wdb.tickCore:.timer.funcs`tick; .timer.funcs[`tick]:{[] .u.wdb.tickCore[]; .u.wdb.n:.u.wdb.m;}];
        [.u.wdb.updCore:.u.upd; .u.upd:{[t;x] .u.wdb.updCore[t;x]; .u.wdb.n+:1; .u.wdb.m:.u.wdb.n;}]];
    variant
 };
// @desc Which shape tick.q took: A when its timer entry publishes.
.u.wdb.i.variant:{[] $[count ss[string .timer.funcs`tick; "pub"]; `A; `B]};
if[@[value; `NO_PERSIST; 0b] and `tick in key .timer.funcs; .u.wdb.i.count .u.wdb.i.variant[]];

// ── The saver ────────────────────────────────────────────────────────────
// @desc The TP's current date, for a saver deciding which days are past before it registers.
.u.wdb.date:{[] .u.d};

// @desc Where this tickerplant stands, for a saver BEFORE it claims: the last epoch handed out
// here (0 after a restart: this process then knows nothing of a saver that may still be merging,
// and cannot vouch for the lease that saver holds on disk — wdb.q, .wdb.i.leaseDecide), the
// date, the message index, whether a log is written (the 'wdb-ahead rule of .u.wdb.reg applies
// only with one), whether a saver holds the role, and `issued`: the epochs this process handed
// out since it started, each with the instance it went to — the only lease generations it can
// vouch for (a lease of generation g held by instance x is one it handed out when issued[g]=x).
// Read-only.
.u.wdb.standing:{[] `epoch`date`idx`logging`held`issued!(.u.wdb.epoch; .u.d; .u.wdb.idx[]; .u.wdb.logging[]; not null .u.wdb.h; .u.wdb.issued)};

// @desc Record that `epoch` was handed to `instance` (a claim, or a registration without one).
// The record is this process's memory only and holds the last .u.wdb.issuedMax epochs: one that
// has dropped off is not vouched for, which only makes a WDB watch that lease instead.
.u.wdb.i.issue:{[epoch;instance]
    .u.wdb.issued[epoch]:instance;
    if[.u.wdb.issuedMax<count .u.wdb.issued; .u.wdb.issued:(neg .u.wdb.issuedMax)#.u.wdb.issued];
 };

// @desc Forget the registered saver (its handle closed, or it was evicted). The epoch, the
// flush point and the unacked days are kept.
.u.wdb.i.drop:{[] .u.wdb.h:0Ni; .u.wdb.state:`none; .u.wdb.live:0b;};

// @desc Is the saver's silence past its limit? The limit is the busy one while it reports
// merging or recovering (it beats between tables and chunks), else the idle one.
.u.wdb.i.limitMs:{[] $[.u.wdb.state in `recovering`merging; .u.wdb.busyTimeoutMs; .u.wdb.timeoutMs]};
.u.wdb.i.silent:{[] (not null .u.wdb.h) and .u.wdb.i.ms[.u.wdb.heard]>.u.wdb.i.limitMs[]};

// @desc Is this message from the saver that holds the role, at the current epoch? Anything else
// (a replaced saver, a stale epoch) is ignored.
.u.wdb.i.fromSaver:{[epoch] (not null .u.wdb.h) and (.u.wdb.h=.u.wdb.caller[]) and epoch=.u.wdb.epoch};

// @desc The exclusivity rule of a claim and of a registration: another saver (another handle)
// that was heard within its limit refuses the caller ('saver); one silent past the limit is
// evicted. `who` carries the caller's `procName`instance.
.u.wdb.i.exclusive:{[me;who]
    if[(null .u.wdb.h) or .u.wdb.h=me; :()];
    ms:.u.wdb.i.ms .u.wdb.heard;
    if[not ms>.u.wdb.i.limitMs[];
        '"saver: ",string[.u.wdb.saver`procName]," (",string[.u.wdb.saver`instance],") is registered and was heard ",string[ms]," ms ago"];
    .log.error[("Saver %s (%s) on handle %d has been silent for %d ms (state %s, limit %d ms): evicting it for %s (%s)";
        string .u.wdb.saver`procName; string .u.wdb.saver`instance; .u.wdb.h; ms; string .u.wdb.state; .u.wdb.i.limitMs[]; string who`procName; string who`instance)];
    .u.wdb.i.evictHandle .u.wdb.h;
 };

// @desc Take the saver role WITHOUT subscribing. One synchronous call, made by a WDB before it
// recovers or merges anything: `who` is `procName`instance`host`pid`lastEpoch!(sym; sym; sym;
// long; long). The exclusivity rule is the registration's (one holder at a time, wherever it
// runs); the epoch is one above every earlier one; the holder is recorded as `recovering` (the
// busy silence limit applies while it beats) and is sent no cut and no end of day until it
// registers. Its handle closing releases the role.
// Returns `epoch`date!(epoch; .u.d).
.u.wdb.claim:{[who]
    me:.u.wdb.caller[];
    .u.wdb.i.exclusive[me; who];
    .u.wdb.epoch:1+max .u.wdb.epoch,0^who`lastEpoch;
    .u.wdb.i.issue[.u.wdb.epoch; who`instance];
    .u.wdb.h:me;
    .u.wdb.saver:`procName`instance`host`pid#who;
    .u.wdb.heard:.u.wdb.now[];
    .u.wdb.state:`recovering;
    .u.wdb.live:0b;
    .log.info[("Saver %s (%s, %s pid %d) holds the saver role on handle %d: epoch %d; it registers once the days it finds unclosed are closed";
        string who`procName; string who`instance; string who`host; who`pid; me; .u.wdb.epoch)];
    `epoch`date!(.u.wdb.epoch; .u.d)
 };

// @desc Register the calling saver. One synchronous call. `spec` is
// `procName`instance`host`pid`lastEpoch`tables`staged`closed!(sym; sym; sym; long; long;
// symbol list; date!long; date list), optionally with `deferShed (boolean): `staged` maps each
// staged, unclosed date to its watermark W (the highest message index committed), `closed` is
// its recent complete closed dates.
//   1. exclusivity: another saver that was heard within its limit refuses this one ('saver);
//      one silent past the limit is evicted. The holder of a claim passes (it is the caller).
//   2. with a log, a staged index beyond the log's count, or a staged date after the TP's, is
//      refused ('wdb-ahead); without one the counter is raised to W.
//   3. the epoch is one above every earlier one (the TP's and the saver's last); the holder of
//      a claim keeps the epoch of its claim.
//   4. the flush point becomes (date; W) and the readers are told to shed to W: a flush that
//      was committed but not reported before a crash is covered. With `deferShed` 1b the relay
//      is left to the saver: it reports `.u.wdb.flushed[epoch;date;W]` once the IDB has loaded
//      everything below W, so a reader never sheds a row the idb tier does not serve yet.
//   5. the confirmation is relayed for every closed date reported.
//   6. the caller is subscribed to its tables.
// Returns `epoch`date`i`L`schemas`noPersist!(epoch; .u.d; the message index; the log file or `;
// the .u.sub results; 1b without a log).
.u.wdb.reg:{[spec]
    me:.u.wdb.caller[];
    .u.wdb.i.exclusive[me; spec];
    held:(not null .u.wdb.h) and (.u.wdb.h=me) and not .u.wdb.live;         / the caller holds a claim it has not registered yet
    staged:$[count spec`staged; spec`staged; (`date$())!`long$()];
    W:0^staged .u.d;
    $[.u.wdb.logging[];
        [ahead:asc key[staged] where key[staged]>.u.d;
         if[count ahead; '"wdb-ahead: staged index ",string[staged first ahead]," of ",string[first ahead]," is beyond the tickerplant's ",string[.u.i]," (date ",string[.u.d],")"];
         if[W>.u.i; '"wdb-ahead: staged index ",string[W]," of ",string[.u.d]," is beyond the tickerplant's ",string[.u.i]," (date ",string[.u.d],")"]];
        [.u.wdb.n|:W; .u.wdb.m|:W]];
    .u.wdb.epoch:$[held; max .u.wdb.epoch,0^spec`lastEpoch; 1+max .u.wdb.epoch,0^spec`lastEpoch];
    .u.wdb.i.issue[.u.wdb.epoch; spec`instance];
    .u.wdb.h:me;
    .u.wdb.saver:`procName`instance`host`pid#spec;
    .u.wdb.heard:.u.wdb.now[];
    .u.wdb.state:`idle;
    .u.wdb.live:1b;
    .u.wdb.flushedTo:(.u.d; W);
    .u.wdb.flushedAt:.u.wdb.now[];
    .u.wdb.pending:`long$();
    if[(W>0) and not 1b~spec`deferShed; .u.wdb.i.toReaders (`.rdb.shedTo; .u.d; W)];
    .u.wdb.closed:asc distinct `date$(),spec`closed;
    .u.wdb.i.confirm each .u.wdb.closed;
    schemas:.u.sub[;`] each ((),spec`tables) inter .u.t;
    .log.info[("Saver %s (%s, %s pid %d) registered on handle %d: epoch %d, date %s, index %d, staged to %d, %d closed date(s) reported";
        string spec`procName; string spec`instance; string spec`host; spec`pid; me; .u.wdb.epoch; string .u.d; .u.wdb.idx[]; W; count .u.wdb.closed)];
    `epoch`date`i`L`schemas`noPersist!(.u.wdb.epoch; .u.d; .u.wdb.idx[]; $[.u.wdb.logging[]; .u.L; `]; schemas; not .u.wdb.logging[])
 };

// @desc Close a saver's handle and forget it: its subscriptions go with it (q does not run
// .z.pc for a handle this process closes itself).
.u.wdb.i.evictHandle:{[h]
    @[.u.wdb.close; h; {[e] .log.warn["Saver eviction: closing the handle failed: ",e]}];
    @[{[h] .u.del[;h] each .u.t}; h; {}];
    if[h~.u.wdb.h; .u.wdb.i.drop[]];
 };

// @desc Operator: drop the registered saver (a half-open handle, a saver stuck in a merge), so
// another may register at once.
.u.wdb.evict:{[]
    if[null .u.wdb.h; :`none];
    .log.warn[("Saver %s (%s) evicted by the operator"; string .u.wdb.saver`procName; string .u.wdb.saver`instance)];
    .u.wdb.i.evictHandle .u.wdb.h;
    `evicted
 };

// @desc The saver asks for a cut. The index the stream has reached goes, in-stream, to every
// query RDB first and then to the saver: each has received exactly the messages below it.
.u.wdb.mark:{[epoch]
    if[not .u.wdb.live and .u.wdb.i.fromSaver epoch; :()];
    .u.wdb.heard:.u.wdb.now[];
    i:.u.wdb.idx[];
    .u.wdb.pending:asc distinct .u.wdb.pending,i;
    .u.wdb.i.toReaders (`.rdb.cut; .u.d; i);
    .u.wdb.i.trySend[.u.wdb.h; (`.wdb.cut; .u.d; i)];
 };

// @desc The saver has committed every message below `i` of `date`: record the flush point, drop
// the cuts at or below it and tell the query RDBs to shed to it.
.u.wdb.flushed:{[epoch;date;i]
    if[not .u.wdb.live and .u.wdb.i.fromSaver epoch; :()];
    .u.wdb.heard:.u.wdb.now[];
    if[not date=.u.d; :()];
    .u.wdb.flushedTo:(date; i);
    .u.wdb.flushedAt:.u.wdb.now[];
    .u.wdb.pending:.u.wdb.pending where .u.wdb.pending>i;
    .u.wdb.i.toReaders (`.rdb.shedTo; date; i);
 };

// @desc The saver's heartbeat: it is alive and in `state` (`idle`recovering`merging).
.u.wdb.beat:{[epoch;state;date]
    if[not .u.wdb.i.fromSaver epoch; :()];
    .u.wdb.heard:.u.wdb.now[];
    .u.wdb.state:state;
 };

// @desc The saver's end-of-day acknowledgement. ok: the day is closed complete on disk — relay
// (.u.eodConfirmed; date) to every alive RDB (they release the hold) and remember the date as
// closed. Not ok (a partial day, a failed merge): an error with the saver's info; the date
// stays unacked and the holds stay (the cap, or .u.wdb.resolve, releases them).
.u.wdb.eodAck:{[epoch;date;ok;info]
    if[not .u.wdb.i.fromSaver epoch; :()];
    .u.wdb.heard:.u.wdb.now[];
    if[not ok;
        .log.error[("End of day %s: the saver reports the day is NOT closed complete: %s — the RDBs keep holding their tails; see .wdb.closeDay on the saver, or .u.wdb.resolve[%s] here once the day is accounted for";
            string date; $[10h=type info; info; .Q.s1 info]; string date)];
        :()];
    .u.wdb.closed:asc distinct .u.wdb.closed,date;
    .u.wdb.i.confirm date;
    .log.info[("End of day %s closed by the saver: %d RDB(s) told to release it"; string date; count .u.wdb.i.aliveRdbs[])];
 };

// @desc Operator: release the RDB holds of `date` and stop waiting for its ack (the day was
// repaired by hand, or the loss was accepted). Never called by the code.
.u.wdb.resolve:{[date]
    .u.wdb.i.confirm date;
    .log.warn[("End of day %s resolved by the operator: every RDB told to release it"; string date)];
 };

// ── The query RDBs ───────────────────────────────────────────────────────
// @desc Called inside every RDB's connect handshake (core/src/rdb.q, the handshake's sixth
// element), in the same synchronous call as its subscription: the caller becomes a reader (it
// gets cuts and sheds) and learns where the stream stands — the date, the message index, the
// flush point of that date (null when unknown: a restarted TP has forgotten it until the saver
// re-registers), the cuts still pending, the closed dates (holds to release) and whether a
// saver is registered.
.u.subInfo:{[pn;spec]
    .u.wdb.readers:distinct .u.wdb.readers,.u.wdb.caller[];
    `date`idx`flushed`pending`closed`saver!(.u.d; .u.wdb.idx[]; $[.u.d=first .u.wdb.flushedTo; last .u.wdb.flushedTo; 0N]; .u.wdb.pending; .u.wdb.closed; not null .u.wdb.h)
 };

// ── End of day ───────────────────────────────────────────────────────────
// @desc End of day in saver mode. Replaces the core .u.end (and is what query-scaling's
// .u.end delegates to). Every RDB is told (.u.endAs; d; 0b): with MAIN_FLAG 0b that is the hold
// (or, under -noPersist, the clear) — a plain .u.end would clear the tail the saver may not have
// flushed. The saver gets (.wdb.end; d; n) with the day's message count, in-stream after the
// day's last message — a saver that holds the role but has not registered yet (it is still
// recovering) is not on a day and is sent nothing: it finds the closed day on disk before it
// registers. Every other subscriber gets the plain (.u.end; d). Every send is trapped: one dead
// handle cannot stop .u.endofday, which rotates the log right after.
.u.end:{[d]
    n:.u.wdb.idx[];
    rdbs:.u.wdb.i.aliveRdbs[];
    .u.wdb.i.trySend[;(`.u.endAs; d; 0b)] each rdbs;
    if[.u.wdb.live and not null .u.wdb.h; .u.wdb.i.trySend[.u.wdb.h; (`.wdb.end; d; n)]];
    subs:(union/[.u.w[;;0]]) except rdbs,.u.wdb.h;
    .u.wdb.i.trySend[;(`.u.end; d)] each subs;
    .u.wdb.unacked[d]:.u.wdb.now[];
    .u.wdb.pending:`long$();
    .u.wdb.flushedTo:(d+1; 0);
    if[not .u.wdb.logging[]; .u.wdb.n:0; .u.wdb.m:0];
    $[null .u.wdb.h;
        .log.error[("End of day %s with NO saver registered: %d RDB(s) hold their un-flushed tails; the day is closed from its tickerplant log when the saver returns"; string d; count rdbs)];
        .log.info[("End of day %s: %d message(s); the saver %s closes it%s, %d RDB(s) hold their tails until it confirms"; string d; n; string .u.wdb.saver`procName; $[.u.wdb.live; ""; " from its tickerplant log (it is still recovering and has not registered)"]; count rdbs)]];
 };

// ── Housekeeping ─────────────────────────────────────────────────────────
// The saver's handle closing clears the registration; a reader's handle leaves the readers.
.hooks.pc[`uWdb]:{[h]
    if[h~.u.wdb.h;
        .log.warn[("Saver %s (%s) disconnected: no flush and no end-of-day close until one registers (epoch %d kept)"; string .u.wdb.saver`procName; string .u.wdb.saver`instance; .u.wdb.epoch)];
        .u.wdb.i.drop[]];
    .u.wdb.readers:.u.wdb.readers except h;
 };

// A closed day whose ack is overdue is an error once per date (never re-issued: the saver
// finds it on disk).
.u.wdb.i.overdueDays:{[] key[.u.wdb.unacked] where (.u.wdb.now[]-value .u.wdb.unacked)>1000000j*.u.wdb.ackTimeoutMs};
.timer.funcs[`uWdb]:{[]
    late:.u.wdb.i.overdueDays[] except .u.wdb.overdue;
    {.log.error[("End of day %s is unacknowledged after %d ms: the saver %s — the RDBs keep holding their tails; the day is closed from its tickerplant log when a saver recovers it";
        string x; .u.wdb.ackTimeoutMs; $[null .u.wdb.h; "is not registered"; "has not confirmed it (state ",string[.u.wdb.state],")"])]} each late;
    .u.wdb.overdue:.u.wdb.overdue,late;
 };

// They are the TP's because they must outlive the saver.
.metrics.collectors[`tpWdb]:{[]
    raze (
        .metrics.g[`tp_wdb_saver_present;      "1 if a saver (WDB) is registered.";not null .u.wdb.h];
        .metrics.g[`tp_wdb_epoch;              "Saver registrations since the first (the last epoch handed out).";.u.wdb.epoch];
        .metrics.g[`tp_wdb_saver_silent;       "1 if the registered saver has been silent past its limit (WDB_SAVER_TIMEOUT_MS, or the busy limit while merging or recovering).";.u.wdb.i.silent[]];
        .metrics.g[`tp_wdb_flush_age_seconds;  "Seconds since a saver last reported a flush (it keeps growing while no saver is registered); 0 while the saver reports merging or recovering, and before the first flush.";
            $[(.u.wdb.state in `recovering`merging) or null .u.wdb.flushedAt; 0f; (.u.wdb.i.ms .u.wdb.flushedAt)%1000]];
        .metrics.g[`tp_wdb_eod_unacked_days;   "Closed days the saver has not acknowledged yet.";count .u.wdb.unacked];
        .metrics.g[`tp_wdb_readers;            "Query RDBs registered for cuts and sheds.";count .u.wdb.readers]
    )
 };
