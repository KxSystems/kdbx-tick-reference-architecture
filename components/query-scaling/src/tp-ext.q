// components/query-scaling/src/tp-ext.q — tickerplant extension: one leader RDB per stack
//
// The core TP keeps .u.RDB_CONNECTIONS (every RDB with its leader flag) and marks a closing RDB
// dead. With read replicas attached there is always another RDB holding today's data, so this
// extension makes the registry the single source of truth for who owns end of day:
//
//   registration  .u.regRDB is wrapped: an RDB that asks to be leader while another alive RDB
//                 holds the role is registered as a follower. The core RDB reads the flag the
//                 TP recorded back out of the handshake (core/src/rdb.q .rdb.connectTP), so a
//                 restarted `-role leader` RDB rejoins as a follower — leadership moves only
//                 when the leader's connection is lost. A follower never becomes leader at
//                 registration (an intraday-writedown RDB that connects late must not find a
//                 replica holding its role); if no leader is alive, the next `-role leader`
//                 registration takes the role.
//   failover      when the leader's connection closes, the first alive follower is promoted by
//                 setting its MAIN_FLAG, and is handed the union of every HDB reload list the
//                 RDBs have announced (.u.rdbHdbs, sent by rdb.q after connect and after
//                 .rdb.addHdb), so its end of day reloads every HDB that serves the root — not
//                 only the one its own -hdbPort names.
//
// Runs after the core's own close hook (which clears `alive`), so the dead leader is never a
// candidate. Both calls to an RDB are sent through .u.qs.rdbCall, the seam the unit suite stubs.
// Helpers live under .u.qs, NOT .u.i: .u.i is the TP's message counter (tick.q reassigns it
// when it boots, which would wipe any definitions placed under it).

// @desc HDB reload lists announced by the RDBs, by process name (a dead leader's list is kept:
// it is usually the complete one)
.u.RDB_HDBS:([procName:`$()] hosts:(); ports:());

// @desc Called by every RDB after it connects (and after .rdb.addHdb): record its reload list
.u.rdbHdbs:{[pn;hosts;ports]
    `.u.RDB_HDBS upsert (`$$[10h=abs type pn; pn; string pn]; (),hosts; (),ports);
 };

// @desc Every (host;port) pair any RDB has announced, in first-seen order
.u.qs.allHdbPeers:{[] distinct raze {flip (x`hosts; x`ports)} each 0!.u.RDB_HDBS};

// @desc Synchronous call to an RDB, and the handle of the RDB being served — the seams a unit
// test stubs
.u.qs.rdbCall:{[h;msg] h msg};
.u.qs.caller:{[] .z.w};

// @desc The core registration, kept
.u.qs.regRDBCore:.u.regRDB;

// @desc Registration with one-leader enforcement (see the header). A re-registration under a
// procName whose earlier handle is still marked alive supersedes it: the stale row is marked
// dead and non-leader so its eventual close triggers no failover.
.u.regRDB:{[pn;leader]
    pn:`$$[10h=abs type pn; pn; string pn];
    me:.u.qs.caller[];
    stale:exec handle from .u.RDB_CONNECTIONS where alive, procName=pn, not handle=me;
    if[count stale;
        .log.warn[("RDB [%s] re-registered on handle %d while handle(s) %s were still marked alive — superseding"; string pn; me; "," sv string stale)];
        update alive:0b, leader:0b from `.u.RDB_CONNECTIONS where handle in stale];
    cur:exec procName from .u.RDB_CONNECTIONS where alive, leader, not handle=me;
    if[leader and count cur;
        .log.warn[("RDB [%s] asked to be leader but [%s] holds the role — registering it as a follower"; string pn; string first cur)];
        leader:0b];
    .u.qs.regRDBCore[pn;leader]
 };

// @desc Promote `h`: set MAIN_FLAG, then hand it every announced HDB peer (.rdb.addHdb is
// idempotent). Returns 1b on success.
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

// @desc Leader failover on connection close
.u.failoverRDB:{[h]
    if[not h in key .u.RDB_CONNECTIONS; :()];
    row:.u.RDB_CONNECTIONS h;
    if[not row`leader; :()];
    .log.warn[("Leader RDB [%s] disconnected — looking for a follower to promote"; string row`procName)];
    .u.RDB_CONNECTIONS[h;`leader]:0b;
    cands:exec handle from .u.RDB_CONNECTIONS where alive, not handle=h;
    if[0=count cands; .log.error["No alive RDB to promote — end-of-day has no owner until a -role leader RDB connects"]; :()];
    newH:first cands;
    if[.u.qs.promote newH;
        .u.RDB_CONNECTIONS[newH;`leader]:1b;
        .log.warn[("Promoted [%s] to leader RDB"; string .u.RDB_CONNECTIONS[newH;`procName])]];
 };
.hooks.pc[`rdbFailover]:.u.failoverRDB;
