// Single client test - sends a sync query to GW and exits (ORACLE COPY of dual-mode/tests/client.q, unchanged)
// Usage: q tests/oracle/client.q -gwPort $GW_PORT -target rdb -query "select from energy" -clientId 0

args:.Q.opt .z.x;

gwPort:first args`gwPort;
target:`$first args`target;
query:first args`query;
clientId:first args`clientId;

// TLS prefix resolved from env (matches .tls.dial in dual-mode/utils/main.q)
tlsMode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
tlsHost:$[0<count getenv`TLS_HOST; getenv`TLS_HOST; "localhost"];
prefix:$[tlsMode>0; ":tcps://",tlsHost,":"; "::"];

// Connect to GW
h:@[hopen; `$prefix,gwPort; {-2 "Failed to connect to GW: ",x; exit 1}];

// Time the sync request
t0:.z.P;
res:@[h; (`.kxgw.query; target; query); {`error`msg!("Client error";x)}];
t1:.z.P;

elapsed:`long$(t1-t0) % 1000000;  // microseconds to milliseconds
rows:$[98=type res; count res; 0];

// Did the query actually fail? Either the trap above fired (IPC/signal), or the
// GW returned its `error`msg dict (QR down, queue full, no capable worker, …).
//
// This has to be reflected in the EXIT CODE: load-test.sh counts failures purely
// as `wait $pid; if [ $? -ne 0 ]`, and this script used to `exit 0`
// unconditionally. So with QR killed every client printed "0 rows" and the load
// test still reported "Failures: 0" plus a full throughput figure — TESTING.md
// §3.4 ("clients should see some timeouts/errors") and §1.3 ("verify no queries
// are lost") could not detect anything at all.
isErr:$[99h=type res; `error in key res; 0b];

-1 "client[",clientId,"] | ",string[elapsed],"ms | ",string[rows]," rows",
    $[isErr; " | ERROR: ",(-3!res`error)," ",-3!res`msg; ""];

hclose h;
exit $[isErr; 1; 0];
