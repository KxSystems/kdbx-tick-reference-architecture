// components/query-scaling/utils/add-hdb-peer.q — tell the leader RDB about a new HDB peer
//
// Called by scale.sh after launching a new worker triplet so the new HDB_i joins the leader's
// end-of-day reload list without a leader restart (.rdb.addHdb in core/src/rdb.q). Idempotent.
//
// Usage: q components/query-scaling/utils/add-hdb-peer.q -leaderPort P [-leaderHost h] -hdbHost h -hdbPort P
// Standalone: does not load core/utils/main.q.
args:.Q.opt .z.x;
leaderHost:$[`leaderHost in key args; first args`leaderHost; "localhost"];
leaderPort:first args`leaderPort;
hdbHost:$[`hdbHost in key args; first args`hdbHost; "localhost"];
hdbPort:first args`hdbPort;
tlsMode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
tlsHost:$[0<count getenv`TLS_HOST; getenv`TLS_HOST; leaderHost];
target:`$$[tlsMode>0; ":tcps://",tlsHost,":",leaderPort; leaderHost~"localhost"; "::",leaderPort; ":",leaderHost,":",leaderPort];
h:@[hopen; target; {-2 "FAIL: cannot reach leader RDB: ",x; exit 1}];
r:@[h; (`.rdb.addHdb; hdbHost; hdbPort); {-2 "FAIL: ",x; exit 1}];
hclose h;
-1 "OK ",string r;
exit 0;
