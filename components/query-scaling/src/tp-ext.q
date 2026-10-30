// components/query-scaling/src/tp-ext.q — tickerplant extension: RDB leader failover
//
// The core TP already keeps .u.RDB_CONNECTIONS (every RDB with its declared leader flag) and
// marks a closing RDB dead. With read replicas attached there is always another RDB holding
// today's data, so when the leader's connection closes the TP promotes the first alive
// follower by flipping its MAIN_FLAG over IPC: it will own the end-of-day save.
//
// Runs after the core's own close hook (which clears `alive`), so the dead leader is never a
// candidate. A later restart of the original leader registers it as a leader again; two
// leaders write the same partition at EOD (last write wins) — see the component README.

.u.failoverRDB:{[h]
    if[not h in key .u.RDB_CONNECTIONS; :()];
    row:.u.RDB_CONNECTIONS h;
    if[not row`leader; :()];
    .log.warn[("Leader RDB [%s] disconnected — looking for a follower to promote"; string row`procName)];
    .u.RDB_CONNECTIONS[h;`leader]:0b;
    cands:exec handle from .u.RDB_CONNECTIONS where alive, not handle=h;
    if[0=count cands; .log.error["No alive RDB to promote — end-of-day has no owner until an RDB reconnects"]; :()];
    newH:first cands;
    r:@[{[h] h (set;`MAIN_FLAG;1b); 1b}; newH; {.log.error["Failed to promote follower: ",x]; 0b}];
    if[r;
        .u.RDB_CONNECTIONS[newH;`leader]:1b;
        .log.warn[("Promoted [%s] to leader RDB"; string .u.RDB_CONNECTIONS[newH;`procName])]];
 };
.hooks.pc[`rdbFailover]:.u.failoverRDB;
