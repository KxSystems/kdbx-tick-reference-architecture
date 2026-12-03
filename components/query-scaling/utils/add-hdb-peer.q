// components/query-scaling/utils/add-hdb-peer.q — tell the saver about a new HDB peer
//
// Called by scale.sh after launching a new worker triplet so the new HDB_i joins the saver's
// end-of-day reload list without a restart: the leader RDB's (.rdb.addHdb in core/src/rdb.q,
// the default) or, with intraday-writedown attached, the WDB's (-fn .wdb.addHdb, on WDB_PORT).
// Idempotent.
//
// Usage: q components/query-scaling/utils/add-hdb-peer.q -leaderPort P [-leaderHost h] [-fn .rdb.addHdb] -hdbHost h -hdbPort P
//   -leaderPort / -leaderHost   the saver's address (the names predate the WDB)
//   -fn                         the function to call there with (hdbHost; hdbPort)
// Standalone: does not load core/utils/main.q.
args:.Q.opt .z.x;
leaderHost:$[`leaderHost in key args; first args`leaderHost; "localhost"];
leaderPort:first args`leaderPort;
fn:`$$[`fn in key args; first args`fn; ".rdb.addHdb"];
hdbHost:$[`hdbHost in key args; first args`hdbHost; "localhost"];
hdbPort:first args`hdbPort;
tlsMode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
tlsHost:$[0<count getenv`TLS_HOST; getenv`TLS_HOST; leaderHost];
target:`$$[tlsMode>0; ":tcps://",tlsHost,":",leaderPort; leaderHost~"localhost"; "::",leaderPort; ":",leaderHost,":",leaderPort];
h:@[hopen; target; {-2 "FAIL: cannot reach the saver: ",x; exit 1}];
r:@[h; (fn; hdbHost; hdbPort); {-2 "FAIL: ",x; exit 1}];
hclose h;
-1 "OK ",string r;
exit 0;
